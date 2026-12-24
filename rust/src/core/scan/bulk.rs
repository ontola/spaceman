//! Folder listings on macOS with `getattrlistbulk(2)`: the kernel returns
//! the name, type, size and dates of many entries per call, where reading
//! a folder otherwise takes one `lstat` per file.
//!
//! Folders themselves are still asked with `lstat`, so mount points and
//! firmlinks are told apart exactly as by the portable scanner.

use std::ffi::{c_void, CString, OsStr};
use std::io;
use std::os::unix::ffi::OsStrExt;
use std::path::Path;
use std::sync::atomic::Ordering;

use super::{cancelled, Ctx, DirInfo, Entry, FileEntry};

/// Not in the libc crate: a per-entry error, so that one unreadable entry
/// does not end the listing.
const ATTR_CMN_ERROR: u32 = 0x2000_0000;

const COMMON: u32 = libc::ATTR_CMN_RETURNED_ATTRS
    | libc::ATTR_CMN_NAME
    | libc::ATTR_CMN_DEVID
    | libc::ATTR_CMN_OBJTYPE
    | libc::ATTR_CMN_MODTIME
    | libc::ATTR_CMN_FILEID
    | ATTR_CMN_ERROR;
const FILE: u32 = libc::ATTR_FILE_LINKCOUNT | libc::ATTR_FILE_ALLOCSIZE;

// From <sys/vnode.h>.
const VDIR: u32 = 2;
const VLNK: u32 = 5;

struct Fd(libc::c_int);

impl Drop for Fd {
    fn drop(&mut self) {
        unsafe { libc::close(self.0) };
    }
}

/// The entries of the folder at `path`, links left out.
pub(super) fn list(path: &Path, ctx: &Ctx) -> io::Result<Vec<Entry>> {
    let c = CString::new(path.as_os_str().as_bytes())?;
    let fd = unsafe { libc::open(c.as_ptr(), libc::O_RDONLY | libc::O_DIRECTORY | libc::O_NOFOLLOW | libc::O_CLOEXEC) };
    if fd < 0 {
        return Err(io::Error::last_os_error());
    }
    let fd = Fd(fd);
    let mut attrs: libc::attrlist = unsafe { std::mem::zeroed() };
    attrs.bitmapcount = libc::ATTR_BIT_MAP_COUNT;
    attrs.commonattr = COMMON;
    attrs.fileattr = FILE;
    let mut buf = vec![0u8; 64 * 1024];
    let mut out = Vec::new();
    while !cancelled(ctx) {
        let n = unsafe {
            libc::getattrlistbulk(
                fd.0,
                &mut attrs as *mut libc::attrlist as *mut c_void,
                buf.as_mut_ptr() as *mut c_void,
                buf.len(),
                0,
            )
        };
        if n < 0 {
            let e = io::Error::last_os_error();
            if e.kind() == io::ErrorKind::Interrupted {
                continue;
            }
            return Err(e);
        }
        if n == 0 {
            break;
        }
        let mut at = 0;
        for _ in 0..n {
            let Some(len) = buf.get(at..at + 4).map(|b| u32::from_ne_bytes(b.try_into().unwrap()) as usize) else {
                break;
            };
            if len < 4 || at + len > buf.len() {
                break;
            }
            match parse(&buf[at..at + len]) {
                Some(raw) => push(path, raw, ctx, &mut out),
                None => {
                    ctx.progress.errors.fetch_add(1, Ordering::Relaxed);
                }
            }
            at += len;
        }
    }
    Ok(out)
}

/// One entry as the kernel returned it.
struct Raw<'a> {
    name: &'a [u8],
    dev: u64,
    kind: u32,
    modified: i64,
    ino: u64,
    links: Option<u32>,
    alloc: Option<u64>,
}

/// Reads one entry; None when it is malformed or carries an error.
fn parse(entry: &[u8]) -> Option<Raw<'_>> {
    let mut r = Reader { buf: entry, at: 4 };
    // The attributes actually returned, in the order of attribute_set_t.
    let common = r.u32()?;
    let _vol = r.u32()?;
    let _dir = r.u32()?;
    let file = r.u32()?;
    let _fork = r.u32()?;
    // The rest come in the order of their bits.
    let mut name: &[u8] = &[];
    if common & libc::ATTR_CMN_NAME != 0 {
        let base = r.at;
        let offset = r.i32()?;
        let len = r.u32()? as usize;
        let start = usize::try_from(base as i64 + offset as i64).ok()?;
        // The length counts the closing NUL.
        name = entry.get(start..start + len.checked_sub(1)?)?;
    }
    let dev = if common & libc::ATTR_CMN_DEVID != 0 { r.i32()? as u64 } else { 0 };
    let kind = if common & libc::ATTR_CMN_OBJTYPE != 0 { r.u32()? } else { 0 };
    let mut modified = 0;
    if common & libc::ATTR_CMN_MODTIME != 0 {
        modified = r.i64()?;
        let _nanos = r.i64()?;
    }
    let ino = if common & libc::ATTR_CMN_FILEID != 0 { r.u64()? } else { 0 };
    if common & ATTR_CMN_ERROR != 0 && r.u32()? != 0 {
        return None;
    }
    let links = if file & libc::ATTR_FILE_LINKCOUNT != 0 { Some(r.u32()?) } else { None };
    let alloc = if file & libc::ATTR_FILE_ALLOCSIZE != 0 { Some(r.i64()?.max(0) as u64) } else { None };
    if name.is_empty() || common & libc::ATTR_CMN_OBJTYPE == 0 {
        return None;
    }
    Some(Raw { name, dev, kind, modified, ino, links, alloc })
}

fn push(path: &Path, raw: Raw, ctx: &Ctx, out: &mut Vec<Entry>) {
    let os = OsStr::from_bytes(raw.name);
    let name: Box<str> = os.to_string_lossy().into();
    match raw.kind {
        VLNK => {}
        VDIR => {
            let p = path.join(os);
            match p.symlink_metadata() {
                Ok(meta) if meta.is_dir() => out.push(Entry::Dir(p, name, DirInfo::of(&meta))),
                Ok(_) => {}
                Err(_) => {
                    ctx.progress.errors.fetch_add(1, Ordering::Relaxed);
                }
            }
        }
        _ => match (raw.alloc, raw.links) {
            (Some(size), Some(links)) => out.push(Entry::File(FileEntry {
                name,
                size,
                modified: raw.modified,
                link: (links > 1).then_some((raw.dev, raw.ino)),
            })),
            // The file system left out a size: ask the file itself.
            _ => match path.join(os).symlink_metadata() {
                Ok(meta) => out.push(Entry::File(FileEntry::of(name, &meta))),
                Err(_) => {
                    ctx.progress.errors.fetch_add(1, Ordering::Relaxed);
                }
            },
        },
    }
}

struct Reader<'a> {
    buf: &'a [u8],
    at: usize,
}

impl Reader<'_> {
    fn take<const N: usize>(&mut self) -> Option<[u8; N]> {
        let b = self.buf.get(self.at..self.at + N)?.try_into().ok()?;
        self.at += N;
        Some(b)
    }
    fn u32(&mut self) -> Option<u32> {
        self.take().map(u32::from_ne_bytes)
    }
    fn i32(&mut self) -> Option<i32> {
        self.take().map(i32::from_ne_bytes)
    }
    fn i64(&mut self) -> Option<i64> {
        self.take().map(i64::from_ne_bytes)
    }
    fn u64(&mut self) -> Option<u64> {
        self.take().map(u64::from_ne_bytes)
    }
}

#[cfg(test)]
mod tests {
    use super::super::{list_std, ScanOptions, ScanProgress};
    use super::*;
    use std::collections::BTreeMap;

    type Seen = BTreeMap<String, (bool, u64, i64, Option<(u64, u64)>)>;

    fn entries(list: Vec<Entry>) -> Seen {
        list.into_iter()
            .map(|e| match e {
                Entry::Dir(_, name, info) => (name.into(), (true, info.size, info.modified, None)),
                Entry::File(f) => (f.name.into(), (false, f.size, f.modified, f.link)),
            })
            .collect()
    }

    /// Bulk reads must see exactly what one `lstat` per entry sees: sizes
    /// (compressed system files included), dates and hard links.
    #[test]
    fn bulk_listing_matches_lstat() {
        let tmp = tempfile::tempdir().unwrap();
        let root = tmp.path();
        std::fs::create_dir(root.join("sub")).unwrap();
        std::fs::write(root.join("big"), vec![1u8; 3 * 1024 * 1024]).unwrap();
        std::fs::write(root.join("small"), b"hi").unwrap();
        std::fs::hard_link(root.join("small"), root.join("small-again")).unwrap();
        std::os::unix::fs::symlink(root.join("sub"), root.join("link")).unwrap();
        let opts = ScanOptions::default();
        let progress = ScanProgress::default();
        let ctx = Ctx { opts: &opts, progress: &progress, root_dev: 0, previous: None, recent: None, skip_changed: Vec::new(), plan: None };
        let mut compared = 0;
        for dir in [root, Path::new("/usr/bin"), Path::new("/usr/lib"), Path::new("/System/Library/CoreServices")] {
            let Ok(expected) = list_std(dir, &ctx) else { continue };
            let expected = entries(expected);
            let got = entries(list(dir, &ctx).unwrap());
            assert_eq!(got, expected, "{}", dir.display());
            compared += got.len();
        }
        let tmp = entries(list(root, &ctx).unwrap());
        assert_eq!(tmp.keys().collect::<Vec<_>>(), ["big", "small", "small-again", "sub"]);
        assert!(tmp["small"].3.is_some() && tmp["small"].3 == tmp["small-again"].3);
        assert!(compared > 100);
    }
}
