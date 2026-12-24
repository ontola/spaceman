//! Parallel filesystem scanner.
//!
//! Walks a directory tree using rayon's work-stealing pool, measuring the
//! space each entry actually occupies on disk. Symlinks are never followed,
//! other filesystems (mount points) are skipped and hard-linked files are
//! only counted once.
//!
//! On macOS, folders are read with `getattrlistbulk`, which returns the
//! sizes of many entries per system call instead of one `lstat` per file.
//!
//! When a previous scan of the same root is available, directories whose
//! modification stamp has not changed reuse their cached file listing, so
//! a rescan only has to `stat` directories instead of every file. Files of
//! at least `min_file_size` are checked again, so big files that grow in
//! place (disk images, databases) show their new size. Smaller files that
//! change without touching their directory are only picked up by a full
//! scan.

use std::fs::{self, Metadata};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::Arc;
use std::time::UNIX_EPOCH;

use rayon::prelude::*;

use super::live::{self, LiveNode, LiveTree};

#[cfg(target_os = "macos")]
mod bulk;
use super::tree::{unix_now, HardLink, Node, NodeId, NodeKind, Tree};

#[derive(Debug, Clone)]
pub struct ScanOptions {
    /// Files smaller than this are folded into one aggregate entry per directory.
    pub min_file_size: u64,
    /// Stay on the filesystem of the root directory.
    pub same_filesystem: bool,
    /// Directories not to enter, e.g. privacy-protected folders that would
    /// make macOS show a permission prompt.
    pub skip: Vec<PathBuf>,
    /// Keep a live view of the top folders in [`ScanProgress::live`].
    pub live: bool,
}

impl Default for ScanOptions {
    fn default() -> Self {
        Self { min_file_size: 1024 * 1024, same_filesystem: true, skip: Vec::new(), live: false }
    }
}

/// Live counters, readable from another thread while a scan runs.
#[derive(Debug, Default)]
pub struct ScanProgress {
    pub files: AtomicU64,
    pub dirs: AtomicU64,
    pub bytes: AtomicU64,
    pub errors: AtomicU64,
    /// Folders that could not be listed, up to [`MAX_UNREADABLE`].
    pub unreadable: std::sync::Mutex<Vec<PathBuf>>,
    pub cancel: AtomicBool,
    /// The scan so far, when [`ScanOptions::live`] is set.
    pub live: LiveTree,
}

/// How many unreadable folders a scan remembers by path.
pub const MAX_UNREADABLE: usize = 200;

#[derive(Debug, thiserror::Error)]
pub enum ScanError {
    #[error("cannot read {0}: {1}")]
    Root(PathBuf, std::io::Error),
    #[error("{0} is not a directory")]
    NotADirectory(PathBuf),
}

struct Ctx<'a> {
    opts: &'a ScanOptions,
    progress: &'a ScanProgress,
    root_dev: u64,
    previous: Option<&'a Tree>,
    recent: Option<&'a Tree>,
    /// Directories whose skipped children differ from the previous scan;
    /// their cached listing is incomplete or too big, so read them again.
    skip_changed: Vec<PathBuf>,
}

/// Intermediate owned tree, built in parallel and flattened afterwards.
struct DirTree {
    reuse_recent: bool,
    name: Box<str>,
    modified: i64,
    stamp: u64,
    size: u64,
    file_count: u64,
    files: Vec<(Box<str>, u64, i64)>,
    small_size: u64,
    small_count: u64,
    /// Hard-linked files, not yet counted in `size`: which of a file's
    /// names counts is decided once the whole tree is known.
    links: Vec<Link>,
    dirs: Vec<DirTree>,
}

/// A hard-linked file: name, device, inode, size and modification time.
type Link = (Box<str>, u64, u64, u64, i64);

/// What a scan needs to know about a folder.
#[derive(Debug, Clone, Copy)]
struct DirInfo {
    modified: i64,
    stamp: u64,
    size: u64,
    dev: u64,
}

impl DirInfo {
    fn of(meta: &Metadata) -> Self {
        Self { modified: mtime(meta), stamp: stamp(meta), size: disk_size(meta), dev: device(meta) }
    }
}

/// One entry of a folder listing.
enum Entry {
    Dir(PathBuf, Box<str>, DirInfo),
    File(FileEntry),
}

struct FileEntry {
    name: Box<str>,
    size: u64,
    modified: i64,
    /// Device and inode, when the file has more than one name.
    link: Option<(u64, u64)>,
}

impl FileEntry {
    fn of(name: Box<str>, meta: &Metadata) -> Self {
        Self { name, size: disk_size(meta), modified: mtime(meta), link: hard_link(meta) }
    }
}

/// Folders to leave out when scanning `root`, beyond the user's choices.
/// On macOS the user's data lives on a second volume that shows up both in
/// its usual places (`/Users`, `/Applications`, ...) and again under
/// `/System/Volumes/Data`, as the very same folders. A scan of `/` would
/// count it twice, so it skips `/System/Volumes`.
pub fn default_skips(root: &Path) -> Vec<PathBuf> {
    if cfg!(target_os = "macos") && root == Path::new("/") {
        vec![PathBuf::from("/System/Volumes")]
    } else {
        Vec::new()
    }
}

pub fn scan(root: &Path, opts: &ScanOptions, progress: &ScanProgress) -> Result<Tree, ScanError> {
    scan_with_cache(root, opts, progress, None)
}

/// Like [`scan`], but reuses unchanged directories from `previous`.
pub fn scan_with_cache(
    root: &Path,
    opts: &ScanOptions,
    progress: &ScanProgress,
    previous: Option<&Tree>,
) -> Result<Tree, ScanError> {
    scan_with_recent(root, opts, progress, previous, None)
}

/// A completed folder can supply one branch when scanning its containing drive.
pub fn scan_with_recent(
    root: &Path,
    opts: &ScanOptions,
    progress: &ScanProgress,
    previous: Option<&Tree>,
    recent: Option<&Tree>,
) -> Result<Tree, ScanError> {
    let meta = fs::symlink_metadata(root).map_err(|e| ScanError::Root(root.to_path_buf(), e))?;
    if !meta.is_dir() {
        return Err(ScanError::NotADirectory(root.to_path_buf()));
    }
    let ctx = Ctx {
        opts,
        progress,
        root_dev: device(&meta),
        recent,
        previous: previous.filter(|p| p.root_path == root && p.root().is_some()),
        skip_changed: previous
            .map(|p| {
                p.skipped
                    .iter()
                    .filter(|d| !opts.skip.contains(d))
                    .chain(opts.skip.iter().filter(|d| !p.skipped.contains(d)))
                    .filter_map(|d| d.parent().map(Path::to_path_buf))
                    .collect()
            })
            .unwrap_or_default(),
    };
    let cached = ctx.previous.map(|_| Tree::ROOT);
    let at = Place { depth: 0, live: None };
    let dir = walk(root, String::new().into_boxed_str(), DirInfo::of(&meta), cached, &at, &ctx);
    let mut tree = Tree {
        root_path: root.to_path_buf(),
        scanned_at: unix_now(),
        skipped: opts.skip.clone(),
        partial: progress.cancel.load(Ordering::Relaxed),
        unreadable: {
            let mut u = progress.unreadable.lock().unwrap().clone();
            u.sort();
            u
        },
        nodes: Vec::new(),
        links: Vec::new(),
    };
    flatten(dir, None, &mut tree, recent);
    count_links(&mut tree, opts.min_file_size, progress);
    Ok(tree)
}

/// Where a directory sits: its depth, and the live node its sizes count
/// towards (its own or the nearest ancestor's).
struct Place<'a> {
    depth: usize,
    live: Option<&'a Arc<LiveNode>>,
}

fn walk(path: &Path, name: Box<str>, info: DirInfo, cached: Option<NodeId>, at: &Place, ctx: &Ctx) -> DirTree {
    let own_live = (ctx.opts.live && at.depth <= live::DEPTH).then(|| ctx.progress.live.add(at.live, name.clone()));
    let live = own_live.as_ref().or(at.live);
    let mut out = DirTree {
        reuse_recent: false,
        name,
        modified: info.modified,
        stamp: info.stamp,
        size: info.size,
        file_count: 0,
        files: Vec::new(),
        small_size: 0,
        small_count: 0,
        links: Vec::new(),
        dirs: Vec::new(),
    };
    ctx.progress.dirs.fetch_add(1, Ordering::Relaxed);
    if cancelled(ctx) {
        // Not read: make sure the next scan reads it instead of trusting
        // this empty listing.
        out.stamp = 0;
        return out;
    }
    let out = walk_inner(path, out, cached, live, at.depth, ctx);
    if let Some(n) = own_live {
        n.done.store(true, Ordering::Relaxed);
    }
    out
}

fn walk_inner(
    path: &Path,
    mut out: DirTree,
    cached: Option<NodeId>,
    live: Option<&Arc<LiveNode>>,
    depth: usize,
    ctx: &Ctx,
) -> DirTree {
    if let Some(tree) = ctx.recent.filter(|t| {
        // A hard link outside this folder may already count one of its
        // files on the wider scan, so a folder with hard links is read.
        t.root_path == path && t.unreadable.is_empty() && t.links.is_empty() && reusable(t, ctx.opts, out.stamp)
            && !t.nodes.iter().any(|n| n.kind == NodeKind::Dir && n.stamp == 0)
    }) {
        let node = tree.root().unwrap();
        out.size = node.size;
        out.file_count = node.file_count;
        out.reuse_recent = true;
        ctx.progress.bytes.fetch_add(node.size, Ordering::Relaxed);
        ctx.progress.files.fetch_add(node.file_count, Ordering::Relaxed);
        if let Some(l) = live {
            l.own_bytes.fetch_add(out.size, Ordering::Relaxed);
            l.own_files.fetch_add(out.file_count, Ordering::Relaxed);
        }
        return out;
    }
    let subdirs = match (ctx.previous, cached) {
        (Some(prev), Some(id))
            if out.stamp != 0
                && prev.nodes[id as usize].stamp == out.stamp
                && !ctx.skip_changed.iter().any(|d| d == path) =>
        {
            reuse_listing(path, prev, id, &mut out, ctx)
        }
        _ => read_listing(path, &mut out, cached, ctx),
    };

    if let Some(l) = live {
        l.own_bytes.fetch_add(out.size, Ordering::Relaxed);
        l.own_files.fetch_add(out.file_count, Ordering::Relaxed);
    }
    let at = Place { depth: depth + 1, live };
    out.dirs = subdirs
        .into_par_iter()
        .map(|(p, n, info, c)| walk(&p, n, info, c, &at, ctx))
        .collect();
    for d in &out.dirs {
        out.size += d.size;
        out.file_count += d.file_count;
    }
    out
}

/// A subdirectory still to visit: its path, name, metadata and the node
/// for it in the previous scan, if any.
type Subdir = (PathBuf, Box<str>, DirInfo, Option<NodeId>);

fn cancelled(ctx: &Ctx) -> bool {
    ctx.progress.cancel.load(Ordering::Relaxed)
}

/// Lists a directory from disk, recording its files in `out` and returning
/// the subdirectories to descend into. `cached` is its node in the
/// previous scan, if any.
fn read_listing(path: &Path, out: &mut DirTree, cached: Option<NodeId>, ctx: &Ctx) -> Vec<Subdir> {
    let entries = match list(path, ctx) {
        Ok(e) => e,
        Err(_) => {
            ctx.progress.errors.fetch_add(1, Ordering::Relaxed);
            let mut unreadable = ctx.progress.unreadable.lock().unwrap();
            if unreadable.len() < MAX_UNREADABLE {
                unreadable.push(path.to_path_buf());
            }
            // No stamp: never reuse this empty listing, so the next scan
            // tries (and reports) it again.
            out.stamp = 0;
            return Vec::new();
        }
    };
    // Cached children by name, so changed directories can still reuse
    // their unchanged subdirectories.
    let cached_dirs = ctx.previous.zip(cached).map(|(prev, id)| cached_subdirs(prev, id));

    let mut subdirs = Vec::new();
    for entry in entries {
        match entry {
            Entry::Dir(p, name, info) => {
                if ctx.opts.same_filesystem && info.dev != ctx.root_dev {
                    continue;
                }
                if !ctx.opts.skip.is_empty() && ctx.opts.skip.contains(&p) {
                    continue;
                }
                let cached = cached_dirs.as_ref().and_then(|m| m.get(&*name).copied());
                subdirs.push((p, name, info, cached));
            }
            Entry::File(f) => add_entry(out, f, ctx),
        }
    }
    if cancelled(ctx) {
        out.stamp = 0;
    }
    subdirs
}

/// The entries of a folder, links left out.
#[cfg(target_os = "macos")]
fn list(path: &Path, ctx: &Ctx) -> std::io::Result<Vec<Entry>> {
    match bulk::list(path, ctx) {
        // Not every file system supports bulk reads (some network shares).
        Err(e) if e.raw_os_error() == Some(libc::ENOTSUP) || e.raw_os_error() == Some(libc::EINVAL) => {
            list_std(path, ctx)
        }
        r => r,
    }
}

#[cfg(not(target_os = "macos"))]
fn list(path: &Path, ctx: &Ctx) -> std::io::Result<Vec<Entry>> {
    list_std(path, ctx)
}

/// [`list`] with one `lstat` per entry (on Windows, straight from the
/// directory listing).
fn list_std(path: &Path, ctx: &Ctx) -> std::io::Result<Vec<Entry>> {
    let mut out = Vec::new();
    for entry in fs::read_dir(path)?.flatten() {
        if cancelled(ctx) {
            break;
        }
        // Never follows links. On Windows this comes straight from the
        // directory listing, so files don't have to be opened one by one.
        let Ok(meta) = entry.metadata() else {
            ctx.progress.errors.fetch_add(1, Ordering::Relaxed);
            continue;
        };
        let name: Box<str> = entry.file_name().to_string_lossy().into();
        let ft = meta.file_type();
        if ft.is_dir() {
            // NTFS updates a folder's timestamps in its parent's listing
            // lazily, and rescans trust them. Ask the folder itself.
            #[cfg(windows)]
            let Ok(meta) = entry.path().symlink_metadata() else {
                ctx.progress.errors.fetch_add(1, Ordering::Relaxed);
                continue;
            };
            out.push(Entry::Dir(entry.path(), name, DirInfo::of(&meta)));
        } else if !ft.is_symlink() {
            out.push(Entry::File(FileEntry::of(name, &meta)));
        }
    }
    Ok(out)
}

/// Records a file found in a listing: counted now, or, when it has more
/// than one name, once the whole tree is known.
fn add_entry(out: &mut DirTree, f: FileEntry, ctx: &Ctx) {
    match f.link {
        Some((dev, ino)) => out.links.push((f.name, dev, ino, f.size, f.modified)),
        None => add_file(out, f.name, f.size, f.modified, ctx),
    }
}

/// Takes the file listing of an unchanged directory from the cache. Its
/// subdirectories are still visited, since their contents may have changed,
/// and big files are checked again, since they may have grown in place.
fn reuse_listing(path: &Path, prev: &Tree, id: NodeId, out: &mut DirTree, ctx: &Ctx) -> Vec<Subdir> {
    let links = prev.links_of(id);
    // Hard links that the previous scan counted here, as a file node or in
    // the small files. They are counted afresh below, like the others.
    let mut counted: std::collections::HashMap<&str, u64> =
        links.iter().filter(|l| l.counted).map(|l| (&*l.name, l.size)).collect();
    let mut small: Option<(u64, u64)> = None;
    let mut subdirs = Vec::new();
    for &c in &prev.nodes[id as usize].children {
        if cancelled(ctx) {
            out.stamp = 0;
            break;
        }
        let n = &prev.nodes[c as usize];
        if n.removed {
            continue;
        }
        match n.kind {
            NodeKind::File => {
                if counted.remove(&*n.name).is_some() {
                    continue;
                }
                recheck_file(path, n.name.clone(), n.size, n.modified, out, ctx);
            }
            NodeKind::Aggregate => small = Some((n.size, n.file_count)),
            NodeKind::Dir => {
                let p = path.join(&*n.name);
                // Removed after the last scan (e.g. moved to trash by us).
                let Ok(meta) = p.symlink_metadata() else { continue };
                if meta.is_dir() {
                    subdirs.push((p, n.name.clone(), DirInfo::of(&meta), Some(c)));
                }
            }
        }
    }
    if let Some((size, files)) = small {
        // Counted hard links without a node of their own were small files.
        let size = size.saturating_sub(counted.values().sum());
        let files = files.saturating_sub(counted.len() as u64);
        ctx.progress.files.fetch_add(files, Ordering::Relaxed);
        ctx.progress.bytes.fetch_add(size, Ordering::Relaxed);
        out.size += size;
        out.file_count += files;
        out.small_size += size;
        out.small_count += files;
    }
    for l in links {
        if l.size >= ctx.opts.min_file_size {
            recheck_file(path, l.name.clone(), l.size, l.modified, out, ctx);
        } else {
            out.links.push((l.name.clone(), l.dev, l.ino, l.size, l.modified));
        }
    }
    subdirs
}

/// Adds a file of a reused listing. A big one is looked at again: files
/// such as disk images and databases grow without touching their folder.
fn recheck_file(path: &Path, name: Box<str>, size: u64, modified: i64, out: &mut DirTree, ctx: &Ctx) {
    if size < ctx.opts.min_file_size {
        return add_file(out, name, size, modified, ctx);
    }
    match path.join(&*name).symlink_metadata() {
        Ok(meta) if meta.is_file() => add_entry(out, FileEntry::of(name, &meta), ctx),
        // Replaced by a folder or link, or gone: the folder's own stamp
        // normally catches that, so trust the listing no further.
        Ok(_) | Err(_) => out.stamp = 0,
    }
}

fn add_file(out: &mut DirTree, name: Box<str>, size: u64, modified: i64, ctx: &Ctx) {
    ctx.progress.files.fetch_add(1, Ordering::Relaxed);
    ctx.progress.bytes.fetch_add(size, Ordering::Relaxed);
    out.size += size;
    out.file_count += 1;
    if size >= ctx.opts.min_file_size {
        out.files.push((name, size, modified));
    } else {
        out.small_size += size;
        out.small_count += 1;
    }
}

fn cached_subdirs(prev: &Tree, id: NodeId) -> std::collections::HashMap<&str, NodeId> {
    prev.nodes[id as usize]
        .children
        .iter()
        .filter(|c| prev.nodes[**c as usize].kind == NodeKind::Dir && !prev.nodes[**c as usize].removed)
        .map(|c| (&*prev.nodes[*c as usize].name, *c))
        .collect()
}

/// Only short-lived, complete snapshots with the same access policy are
/// eligible. A change to the directory itself always forces a refresh.
fn reusable(tree: &Tree, opts: &ScanOptions, current: u64) -> bool {
    let path = &tree.root_path;
    !tree.partial
        && (0..60).contains(&unix_now().saturating_sub(tree.scanned_at))
        && current != 0
        && tree.root().is_some_and(|n| n.stamp == current)
        && tree.skipped.iter().filter(|p| p.starts_with(path))
            .eq(opts.skip.iter().filter(|p| p.starts_with(path)))
}

pub fn can_reuse(tree: &Tree, opts: &ScanOptions) -> bool {
    tree.root_path.symlink_metadata().is_ok_and(|m| m.is_dir() && reusable(tree, opts, stamp(&m)))
}

/// Appends `dir` and everything below it to `tree`; returns its id.
fn flatten(dir: DirTree, parent: Option<NodeId>, tree: &mut Tree, recent: Option<&Tree>) -> NodeId {
    if dir.reuse_recent {
        let id = tree.append_branch(recent.unwrap(), Tree::ROOT, parent, None);
        tree.nodes[id as usize].name = dir.name;
        return id;
    }
    let id = tree.nodes.len() as NodeId;
    tree.nodes.push(Node {
        name: dir.name,
        parent,
        kind: NodeKind::Dir,
        size: dir.size,
        file_count: dir.file_count,
        modified: dir.modified,
        stamp: dir.stamp,
        // Filled in below, once the children have their ids.
        children: Vec::new(),
        removed: false,
    });
    for (name, dev, ino, size, modified) in dir.links {
        tree.links.push(HardLink { dir: id, name, dev, ino, size, modified, counted: false });
    }
    let mut children = Vec::with_capacity(dir.dirs.len() + dir.files.len() + 1);
    for (name, size, modified) in dir.files {
        children.push(tree.nodes.len() as NodeId);
        tree.nodes.push(Node {
            name,
            parent: Some(id),
            kind: NodeKind::File,
            size,
            file_count: 1,
            modified,
            stamp: 0,
            children: Vec::new(),
            removed: false,
        });
    }
    if dir.small_count > 0 {
        children.push(tree.nodes.len() as NodeId);
        tree.nodes.push(Node {
            name: small_files_name(dir.small_count),
            parent: Some(id),
            kind: NodeKind::Aggregate,
            size: dir.small_size,
            file_count: dir.small_count,
            modified: 0,
            stamp: 0,
            children: Vec::new(),
            removed: false,
        });
    }
    for sub in dir.dirs {
        children.push(flatten(sub, Some(id), tree, recent));
    }
    tree.nodes[id as usize].children = children;
    id
}

fn small_files_name(count: u64) -> Box<str> {
    format!("{count} smaller files").into()
}

/// Counts each hard-linked file once, for the first of its names in node
/// order. `flatten` gives folders their ids in a fixed order, so every
/// scan of the same tree picks the same name, whatever order the threads
/// read the folders in.
fn count_links(tree: &mut Tree, min_file_size: u64, progress: &ScanProgress) {
    let mut seen = std::collections::HashSet::new();
    for i in 0..tree.links.len() {
        let l = &tree.links[i];
        if !seen.insert((l.dev, l.ino)) {
            continue;
        }
        let (dir, size, modified, name) = (l.dir, l.size, l.modified, l.name.clone());
        tree.links[i].counted = true;
        progress.files.fetch_add(1, Ordering::Relaxed);
        progress.bytes.fetch_add(size, Ordering::Relaxed);
        let mut cur = Some(dir);
        while let Some(c) = cur {
            let n = &mut tree.nodes[c as usize];
            n.size += size;
            n.file_count += 1;
            cur = n.parent;
        }
        let small = tree.nodes[dir as usize]
            .children
            .iter()
            .copied()
            .find(|c| tree.nodes[*c as usize].kind == NodeKind::Aggregate);
        let new_node = |name, kind, size, modified| Node {
            name,
            parent: Some(dir),
            kind,
            size,
            file_count: 1,
            modified,
            stamp: 0,
            children: Vec::new(),
            removed: false,
        };
        match small {
            _ if size >= min_file_size => {
                let id = tree.nodes.len() as NodeId;
                tree.nodes.push(new_node(name, NodeKind::File, size, modified));
                tree.nodes[dir as usize].children.push(id);
            }
            Some(s) => {
                let n = &mut tree.nodes[s as usize];
                n.size += size;
                n.file_count += 1;
                n.name = small_files_name(n.file_count);
            }
            None => {
                let id = tree.nodes.len() as NodeId;
                tree.nodes.push(new_node(small_files_name(1), NodeKind::Aggregate, size, 0));
                tree.nodes[dir as usize].children.push(id);
            }
        }
    }
}

fn since_epoch(meta: &Metadata) -> Option<std::time::Duration> {
    meta.modified().ok()?.duration_since(UNIX_EPOCH).ok()
}

/// Modification time in seconds, 0 when unknown.
fn mtime(meta: &Metadata) -> i64 {
    since_epoch(meta).map_or(0, |d| d.as_secs() as i64)
}

/// Modification time in nanoseconds, 0 when unknown.
fn stamp(meta: &Metadata) -> u64 {
    since_epoch(meta).map_or(0, |d| d.as_nanos() as u64)
}

#[cfg(unix)]
fn disk_size(meta: &Metadata) -> u64 {
    use std::os::unix::fs::MetadataExt;
    // st_blocks is always in 512-byte units. This reflects sparse and
    // compressed files correctly, unlike the apparent length.
    meta.blocks() * 512
}

#[cfg(windows)]
fn disk_size(meta: &Metadata) -> u64 {
    use std::os::windows::fs::MetadataExt;
    const OFFLINE: u32 = 0x1000;
    const RECALL_ON_OPEN: u32 = 0x4_0000;
    const RECALL_ON_DATA_ACCESS: u32 = 0x40_0000;
    // Cloud files (OneDrive, Dropbox, ...) that are not downloaded take
    // no space on this disk.
    if meta.file_attributes() & (OFFLINE | RECALL_ON_OPEN | RECALL_ON_DATA_ACCESS) != 0 {
        return 0;
    }
    // Whole 4 KiB clusters, like "Size on disk" in Explorer.
    meta.len().next_multiple_of(4096)
}

#[cfg(not(any(unix, windows)))]
fn disk_size(meta: &Metadata) -> u64 {
    meta.len()
}

#[cfg(unix)]
fn device(meta: &Metadata) -> u64 {
    use std::os::unix::fs::MetadataExt;
    meta.dev()
}

/// Windows mounts other volumes on folders as reparse points, which the
/// scan skips like links, so everything it enters is on one volume.
#[cfg(not(unix))]
fn device(_meta: &Metadata) -> u64 {
    0
}

/// Device and inode of a file with more than one name. Windows has no
/// cheap inode, so hard links are counted per name there.
#[cfg(unix)]
fn hard_link(meta: &Metadata) -> Option<(u64, u64)> {
    use std::os::unix::fs::MetadataExt;
    (meta.nlink() > 1).then(|| (meta.dev(), meta.ino()))
}

#[cfg(not(unix))]
fn hard_link(_meta: &Metadata) -> Option<(u64, u64)> {
    None
}

#[cfg(test)]
mod tests {
    use super::*;

    fn write(path: &Path, bytes: usize) {
        fs::create_dir_all(path.parent().unwrap()).unwrap();
        fs::write(path, vec![1u8; bytes]).unwrap();
    }

    #[test]
    fn drive_walk_reuses_recent_folder_and_reads_its_siblings() {
        let tmp = tempfile::tempdir().unwrap();
        let root = tmp.path();
        let folder = root.join("folder");
        write(&folder.join("deep/file"), 2 * 1024 * 1024);
        write(&root.join("other/file"), 10);
        let opts = ScanOptions::default();
        let recent = scan(&folder, &opts, &ScanProgress::default()).unwrap();
        let progress = ScanProgress::default();
        let drive = scan_with_recent(root, &opts, &progress, None, Some(&recent)).unwrap();
        // Only root, folder and other were visited. No walk of deep.
        assert_eq!(progress.dirs.load(Ordering::Relaxed), 3);
        assert_eq!(progress.files.load(Ordering::Relaxed), 2);
        assert_eq!(drive.root().unwrap().file_count, 2);
        let file = drive.find(&folder.join("deep/file")).unwrap();
        assert_eq!(drive.path(file), folder.join("deep/file"));
        assert_eq!(drive.ancestors(file).len(), 4);
        assert_eq!(drive.root().unwrap().size, scan(root, &opts, &ScanProgress::default()).unwrap().root().unwrap().size);
    }

    #[test]
    fn reuse_requires_fresh_complete_matching_scan() {
        let tmp = tempfile::tempdir().unwrap();
        let root = tmp.path();
        write(&root.join("private/item"), 10);
        let opts = ScanOptions::default();
        let mut tree = scan(root, &opts, &ScanProgress::default()).unwrap();
        assert!(can_reuse(&tree, &opts));
        let limited = ScanOptions { skip: vec![root.join("private")], ..Default::default() };
        assert!(!can_reuse(&tree, &limited));
        tree.partial = true;
        assert!(!can_reuse(&tree, &opts));
        tree.partial = false;
        tree.scanned_at -= 60;
        assert!(!can_reuse(&tree, &opts));
        tree.scanned_at = unix_now();
        tree.nodes[0].stamp = 0;
        assert!(!can_reuse(&tree, &opts));
    }

    #[test]
    fn scans_sizes_and_structure() {
        let tmp = tempfile::tempdir().unwrap();
        let root = tmp.path();
        write(&root.join("a/big.bin"), 2 * 1024 * 1024);
        write(&root.join("a/small.txt"), 10);
        write(&root.join("b/c/tiny.txt"), 10);

        let progress = ScanProgress::default();
        let tree = scan(root, &ScanOptions::default(), &progress).unwrap();
        let r = tree.root().unwrap();
        assert_eq!(r.file_count, 3);
        assert!(r.size >= 2 * 1024 * 1024);

        let a = tree.find(&root.join("a")).unwrap();
        let big = tree.find(&root.join("a/big.bin")).unwrap();
        assert_eq!(tree.get(big).unwrap().kind, NodeKind::File);
        // small.txt is folded into an aggregate entry.
        assert!(tree.find(&root.join("a/small.txt")).is_none());
        let kinds: Vec<_> = tree.get(a).unwrap().children.iter().map(|c| tree.nodes[*c as usize].kind).collect();
        assert!(kinds.contains(&NodeKind::Aggregate));
        assert_eq!(tree.path(big), root.join("a/big.bin"));
        assert_eq!(progress.files.load(Ordering::Relaxed), 3);
    }

    #[test]
    fn remove_updates_ancestors() {
        let tmp = tempfile::tempdir().unwrap();
        let root = tmp.path();
        write(&root.join("x/y/big.bin"), 2 * 1024 * 1024);
        let mut tree = scan(root, &ScanOptions::default(), &ScanProgress::default()).unwrap();
        let before = tree.root().unwrap().size;
        let y = tree.find(&root.join("x/y")).unwrap();
        let y_size = tree.get(y).unwrap().size;
        tree.remove(y);
        assert_eq!(tree.root().unwrap().size, before - y_size);
        assert!(tree.find(&root.join("x/y")).is_none());
    }

    #[cfg(unix)]
    #[test]
    fn symlinks_are_not_followed() {
        let tmp = tempfile::tempdir().unwrap();
        let root = tmp.path();
        write(&root.join("real/big.bin"), 2 * 1024 * 1024);
        std::os::unix::fs::symlink(root.join("real"), root.join("link")).unwrap();
        let tree = scan(root, &ScanOptions::default(), &ScanProgress::default()).unwrap();
        assert_eq!(tree.root().unwrap().file_count, 1);
        assert!(tree.find(&root.join("link")).is_none());
    }

    #[test]
    fn root_must_be_a_readable_directory() {
        let tmp = tempfile::tempdir().unwrap();
        let file = tmp.path().join("f");
        write(&file, 1);
        let p = ScanProgress::default();
        assert!(matches!(scan(&file, &ScanOptions::default(), &p), Err(ScanError::NotADirectory(_))));
        let missing = tmp.path().join("missing");
        let err = scan(&missing, &ScanOptions::default(), &p).unwrap_err();
        assert!(matches!(err, ScanError::Root(..)));
        assert!(err.to_string().starts_with("cannot read "));
    }

    #[test]
    fn skipped_folders_are_left_out_and_remembered() {
        let tmp = tempfile::tempdir().unwrap();
        let root = tmp.path();
        write(&root.join("private/x"), 10);
        write(&root.join("public/y"), 10);
        let opts = ScanOptions { skip: vec![root.join("private")], ..Default::default() };
        let tree = scan(root, &opts, &ScanProgress::default()).unwrap();
        assert!(tree.find(&root.join("private")).is_none());
        assert!(tree.find(&root.join("public")).is_some());
        assert_eq!(tree.skipped, vec![root.join("private")]);
        assert_eq!(tree.root().unwrap().file_count, 1);
    }

    #[test]
    fn min_file_size_decides_what_is_listed() {
        let tmp = tempfile::tempdir().unwrap();
        let root = tmp.path();
        write(&root.join("a.txt"), 10);
        write(&root.join("b.txt"), 10);
        let opts = ScanOptions { min_file_size: 0, ..Default::default() };
        let tree = scan(root, &opts, &ScanProgress::default()).unwrap();
        assert!(tree.find(&root.join("a.txt")).is_some());
        let kids = tree.sorted_children(Tree::ROOT);
        assert!(kids.iter().all(|c| tree.nodes[*c as usize].kind == NodeKind::File));

        // With the default, both go into one bucket named after the count.
        let tree = scan(root, &ScanOptions::default(), &ScanProgress::default()).unwrap();
        let kids = tree.sorted_children(Tree::ROOT);
        assert_eq!(kids.len(), 1);
        let bucket = tree.get(kids[0]).unwrap();
        assert_eq!(bucket.kind, NodeKind::Aggregate);
        assert_eq!(&*bucket.name, "2 smaller files");
        assert_eq!(bucket.file_count, 2);
    }

    #[test]
    fn rescan_notices_removed_files_and_folders() {
        let tmp = tempfile::tempdir().unwrap();
        let root = tmp.path();
        write(&root.join("a/big.bin"), 2 * 1024 * 1024);
        write(&root.join("b/big.bin"), 2 * 1024 * 1024);
        let first = scan(root, &ScanOptions::default(), &ScanProgress::default()).unwrap();
        fs::remove_file(root.join("a/big.bin")).unwrap();
        fs::remove_dir_all(root.join("b")).unwrap();
        let again = scan_with_cache(root, &ScanOptions::default(), &ScanProgress::default(), Some(&first)).unwrap();
        assert!(again.find(&root.join("a/big.bin")).is_none());
        assert!(again.find(&root.join("b")).is_none());
        assert_eq!(again.root().unwrap().file_count, 0);
    }

    #[test]
    fn a_cache_of_another_root_is_ignored() {
        let tmp = tempfile::tempdir().unwrap();
        write(&tmp.path().join("one/x/big.bin"), 2 * 1024 * 1024);
        write(&tmp.path().join("two/y"), 10);
        let one = scan(&tmp.path().join("one"), &ScanOptions::default(), &ScanProgress::default()).unwrap();
        let two_root = tmp.path().join("two");
        let two = scan_with_cache(&two_root, &ScanOptions::default(), &ScanProgress::default(), Some(&one)).unwrap();
        assert_eq!(two.root().unwrap().file_count, 1);
        assert!(two.find(&two_root.join("x")).is_none());
    }

    #[test]
    fn live_view_follows_the_scan() {
        let tmp = tempfile::tempdir().unwrap();
        let root = tmp.path();
        write(&root.join("a/b/c/d/deep.bin"), 2 * 1024 * 1024);
        let progress = ScanProgress::default();
        let opts = ScanOptions { live: true, ..Default::default() };
        let tree = scan(root, &opts, &progress).unwrap();
        let (live, pending) = progress.live.snapshot(root).unwrap();
        assert_eq!(live.root().unwrap().size, tree.root().unwrap().size);
        // Folders up to live::DEPTH get a node; deeper ones count towards it.
        assert!(live.find(&root.join("a/b/c")).is_some());
        assert!(live.find(&root.join("a/b/c/d")).is_none());
        assert!(pending.iter().all(|p| !p));
    }

    #[cfg(unix)]
    #[test]
    fn hard_links_are_counted_once() {
        let tmp = tempfile::tempdir().unwrap();
        let root = tmp.path();
        write(&root.join("a/big.bin"), 2 * 1024 * 1024);
        fs::create_dir_all(root.join("b")).unwrap();
        fs::hard_link(root.join("a/big.bin"), root.join("b/same.bin")).unwrap();
        let tree = scan(root, &ScanOptions::default(), &ScanProgress::default()).unwrap();
        assert_eq!(tree.root().unwrap().file_count, 1);
        let opts = ScanOptions::default();
        let folder = scan(&root.join("a"), &opts, &ScanProgress::default()).unwrap();
        let wider = scan_with_recent(root, &opts, &ScanProgress::default(), None, Some(&folder)).unwrap();
        assert_eq!(wider.root().unwrap().file_count, 1);
    }

    #[cfg(unix)]
    #[test]
    fn rescans_reuse_folders_with_hard_links() {
        let tmp = tempfile::tempdir().unwrap();
        let root = tmp.path();
        write(&root.join("store/big"), 2 * 1024 * 1024);
        write(&root.join("store/small"), 10);
        for pkg in ["a", "b", "c"] {
            fs::create_dir_all(root.join(pkg)).unwrap();
            fs::hard_link(root.join("store/big"), root.join(pkg).join("big")).unwrap();
            fs::hard_link(root.join("store/small"), root.join(pkg).join("small")).unwrap();
        }
        let opts = ScanOptions::default();
        let first = scan(root, &opts, &ScanProgress::default()).unwrap();
        assert_eq!(first.root().unwrap().file_count, 2);
        assert!(first.nodes.iter().all(|n| n.kind != NodeKind::Dir || n.stamp != 0));
        // The same name counts every time, whatever order threads take.
        let counted = |t: &Tree| -> Vec<PathBuf> {
            t.links.iter().filter(|l| l.counted).map(|l| t.path(l.dir).join(&*l.name)).collect()
        };
        for _ in 0..5 {
            assert_eq!(counted(&scan(root, &opts, &ScanProgress::default()).unwrap()), counted(&first));
        }
        let again = scan_with_cache(root, &opts, &ScanProgress::default(), Some(&first)).unwrap();
        assert_eq!(again.root().unwrap().file_count, 2);
        assert_eq!(again.root().unwrap().size, first.root().unwrap().size);
        assert_eq!(again.nodes.len(), first.nodes.len());
        assert_eq!(counted(&again), counted(&first));
        let sub = first.subtree(&root.join("a")).unwrap();
        assert_eq!(sub.links.len(), 2);
        assert!(sub.links.iter().all(|l| sub.path(l.dir) == root.join("a")));

        // Removing the counted name elsewhere moves the count to another.
        let winner = counted(&first).into_iter().find(|p| p.ends_with("big")).unwrap();
        let winner_dir = winner.parent().unwrap().to_path_buf();
        fs::remove_file(&winner).unwrap();
        let after = scan_with_cache(root, &opts, &ScanProgress::default(), Some(&again)).unwrap();
        assert_eq!(after.root().unwrap().file_count, 2);
        assert_eq!(after.root().unwrap().size, scan(root, &opts, &ScanProgress::default()).unwrap().root().unwrap().size);
        assert!(after.find(&winner).is_none());
        assert!(counted(&after).iter().any(|p| p.ends_with("big") && !p.starts_with(&winner_dir)));
    }

    #[test]
    fn rescans_see_big_files_grow_in_place() {
        let tmp = tempfile::tempdir().unwrap();
        let root = tmp.path();
        write(&root.join("vm/disk.img"), 2 * 1024 * 1024);
        let opts = ScanOptions::default();
        let first = scan(root, &opts, &ScanProgress::default()).unwrap();
        let before = first.root().unwrap().size;
        // Growing a file leaves its folder's stamp alone.
        let stamp_before = fs::metadata(root.join("vm")).unwrap().modified().unwrap();
        let mut f = fs::OpenOptions::new().append(true).open(root.join("vm/disk.img")).unwrap();
        std::io::Write::write_all(&mut f, &vec![1u8; 4 * 1024 * 1024]).unwrap();
        f.sync_all().unwrap();
        assert_eq!(fs::metadata(root.join("vm")).unwrap().modified().unwrap(), stamp_before);
        let again = scan_with_cache(root, &opts, &ScanProgress::default(), Some(&first)).unwrap();
        assert!(again.root().unwrap().size >= before + 4 * 1024 * 1024);
        let img = again.find(&root.join("vm/disk.img")).unwrap();
        assert!(again.nodes[img as usize].size >= 6 * 1024 * 1024);
    }

    #[cfg(unix)]
    #[test]
    fn unreadable_folders_are_reported() {
        use std::os::unix::fs::PermissionsExt;
        let tmp = tempfile::tempdir().unwrap();
        let root = tmp.path();
        let locked = root.join("locked");
        write(&locked.join("x"), 10);
        fs::set_permissions(&locked, fs::Permissions::from_mode(0o000)).unwrap();
        // Root can read anything, so there is nothing to test then.
        let readable = fs::read_dir(&locked).is_ok();
        let progress = ScanProgress::default();
        let tree = scan(root, &ScanOptions::default(), &progress);
        fs::set_permissions(&locked, fs::Permissions::from_mode(0o755)).unwrap();
        if readable {
            return;
        }
        let tree = tree.unwrap();
        assert_eq!(tree.unreadable, vec![locked.clone()]);
        assert_eq!(progress.errors.load(Ordering::Relaxed), 1);
        // Never trusted from the cache: the next scan tries again.
        let id = tree.find(&locked).unwrap();
        assert_eq!(tree.nodes[id as usize].stamp, 0);
    }
}
