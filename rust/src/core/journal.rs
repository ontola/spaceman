//! What changed on disk since an earlier scan, from the file system's own
//! change history (FSEvents on macOS). A rescan then only reads folders
//! that changed, instead of checking the timestamp of every folder.
//!
//! The history is trusted only while it is complete: when the volume's
//! event store was reset, events were dropped or the history could not be
//! read, there is no answer and the scan checks every folder itself.

use std::path::{Path, PathBuf};

use serde::{Deserialize, Serialize};

/// A point in a volume's change history, taken when a scan starts.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Journal {
    pub event: u64,
    /// The event store of each volume the scan covers, by device. A new
    /// store (after a reset) has another id, and its history is gone.
    pub volumes: Vec<(u64, [u8; 16])>,
}

/// Folders that changed since a [`Journal`] point.
#[derive(Debug, Default, Clone)]
pub struct Changes {
    /// Folders whose own entries changed (added, removed, written to).
    pub changed: Vec<PathBuf>,
    /// Folders the history lost track of: everything below them has to be
    /// checked the slow way.
    pub rescan: Vec<PathBuf>,
}

/// How long a history point stays trusted. Older ones still work, but a
/// rescan that checks every folder now and then catches anything the
/// history might have missed.
pub const MAX_AGE_SECS: i64 = 7 * 24 * 3600;

#[cfg(target_os = "macos")]
pub use macos::{changes_since, now};

#[cfg(not(target_os = "macos"))]
pub fn now(_root_dev: u64) -> Option<Journal> {
    None
}

#[cfg(not(target_os = "macos"))]
pub fn changes_since(_root: &Path, _since: &Journal) -> Option<Changes> {
    None
}

/// The folder `event_path` names, as a path under `root`, or `None` when
/// it is elsewhere. FSEvents may name folders on the data volume by their
/// path below `/System/Volumes/Data`, which the scan sees at `/`.
#[cfg_attr(not(target_os = "macos"), allow(dead_code))]
fn under_root(root: &Path, event_path: &str) -> Option<PathBuf> {
    let trimmed = event_path.trim_end_matches('/');
    let path = Path::new(if trimmed.is_empty() { "/" } else { trimmed });
    let data = Path::new("/System/Volumes/Data");
    let path = match path.strip_prefix(data) {
        Ok(rest) if !root.starts_with(data) => Path::new("/").join(rest),
        _ => path.to_path_buf(),
    };
    path.starts_with(root).then_some(path)
}

#[cfg(target_os = "macos")]
mod macos {
    use std::ffi::{c_char, c_void, CStr};
    use std::path::Path;
    use std::sync::mpsc;
    use std::sync::Mutex;
    use std::time::Duration;

    use core_foundation::array::CFArray;
    use core_foundation::base::TCFType;
    use core_foundation::string::CFString;

    use super::{under_root, Changes, Journal};

    type FSEventStreamRef = *mut c_void;

    #[repr(C)]
    struct UuidBytes([u8; 16]);
    type CFUUIDRef = *const c_void;

    #[repr(C)]
    struct FSEventStreamContext {
        version: isize,
        info: *mut c_void,
        retain: *const c_void,
        release: *const c_void,
        copy_description: *const c_void,
    }

    type Callback = extern "C" fn(FSEventStreamRef, *mut c_void, usize, *mut c_void, *const u32, *const u64);

    #[link(name = "CoreServices", kind = "framework")]
    extern "C" {
        fn FSEventsGetCurrentEventId() -> u64;
        fn FSEventsCopyUUIDForDevice(dev: libc::dev_t) -> CFUUIDRef;
        fn FSEventStreamCreate(
            allocator: *const c_void,
            callback: Callback,
            context: *const FSEventStreamContext,
            paths: *const c_void,
            since_when: u64,
            latency: f64,
            flags: u32,
        ) -> FSEventStreamRef;
        fn FSEventStreamSetDispatchQueue(stream: FSEventStreamRef, queue: *mut c_void);
        fn FSEventStreamStart(stream: FSEventStreamRef) -> u8;
        fn FSEventStreamStop(stream: FSEventStreamRef);
        fn FSEventStreamInvalidate(stream: FSEventStreamRef);
        fn FSEventStreamRelease(stream: FSEventStreamRef);
    }

    #[link(name = "CoreFoundation", kind = "framework")]
    extern "C" {
        fn CFUUIDGetUUIDBytes(uuid: CFUUIDRef) -> UuidBytes;
        fn CFRelease(cf: *const c_void);
    }

    extern "C" {
        fn dispatch_queue_create(label: *const c_char, attr: *const c_void) -> *mut c_void;
        fn dispatch_release(object: *mut c_void);
        fn dispatch_sync_f(queue: *mut c_void, context: *mut c_void, work: extern "C" fn(*mut c_void));
    }

    extern "C" fn nothing(_: *mut c_void) {}

    const MUST_SCAN_SUB_DIRS: u32 = 0x1;
    const EVENT_IDS_WRAPPED: u32 = 0x8;
    const HISTORY_DONE: u32 = 0x10;
    const ROOT_CHANGED: u32 = 0x20;

    /// How long reading the history may take before the scan stops
    /// waiting for it.
    const TIMEOUT: Duration = Duration::from_secs(10);

    /// Changes from just before the rescan can still be on their way into
    /// the history. After replaying it, the rescan writes a file of its own
    /// and waits this long, at most, for its event: FSEvents delivers in
    /// order, so every earlier change has arrived by then. Without it the
    /// history is not trusted.
    const CATCH_UP: Duration = Duration::from_secs(2);

    /// The event store of `dev`, or `None` when it keeps no history (some
    /// external and network volumes).
    fn store(dev: u64) -> Option<[u8; 16]> {
        let uuid = unsafe { FSEventsCopyUUIDForDevice(dev as libc::dev_t) };
        if uuid.is_null() {
            return None;
        }
        let UuidBytes(bytes) = unsafe { CFUUIDGetUUIDBytes(uuid) };
        unsafe { CFRelease(uuid) };
        Some(bytes)
    }

    /// The current point in the history of the volume `root_dev`, and of
    /// the data volume, where the user's files live even when they show up
    /// on the system volume. `None` when one of them keeps no history.
    pub fn now(root_dev: u64) -> Option<Journal> {
        use std::os::unix::fs::MetadataExt;
        // Taken before the stores: an event in between is replayed once
        // more, never missed.
        let event = unsafe { FSEventsGetCurrentEventId() };
        let mut devices = vec![root_dev];
        if let Ok(m) = std::fs::metadata("/System/Volumes/Data") {
            if m.dev() != root_dev {
                devices.push(m.dev());
            }
        }
        let volumes = devices.iter().map(|&d| Some((d, store(d)?))).collect::<Option<Vec<_>>>()?;
        Some(Journal { event, volumes })
    }

    struct Collect {
        /// The root as FSEvents names it (links resolved).
        real: std::path::PathBuf,
        /// The root as the scan names it.
        root: std::path::PathBuf,
        changes: Changes,
        broken: bool,
        done: Option<mpsc::Sender<()>>,
        /// A folder of our own, and a signal for its first event.
        barrier: std::path::PathBuf,
        caught_up: Option<mpsc::Sender<()>>,
    }

    impl Collect {
        /// `path` (below `real`) as a path below `root`.
        fn rebase(&self, path: std::path::PathBuf) -> std::path::PathBuf {
            match path.strip_prefix(&self.real) {
                Ok(rel) if !rel.as_os_str().is_empty() => self.root.join(rel),
                _ => self.root.clone(),
            }
        }
    }

    extern "C" fn callback(
        _stream: FSEventStreamRef,
        info: *mut c_void,
        count: usize,
        paths: *mut c_void,
        flags: *const u32,
        _ids: *const u64,
    ) {
        let collect = unsafe { &*(info as *const Mutex<Collect>) };
        let mut c = collect.lock().unwrap();
        let paths = unsafe { std::slice::from_raw_parts(paths as *const *const c_char, count) };
        let flags = unsafe { std::slice::from_raw_parts(flags, count) };
        for (&p, &f) in paths.iter().zip(flags) {
            let path = unsafe { CStr::from_ptr(p) }.to_string_lossy();
            if Path::new(path.trim_end_matches('/')) == c.barrier {
                if let Some(tx) = c.caught_up.take() {
                    let _ = tx.send(());
                }
                continue;
            }
            if f & HISTORY_DONE != 0 {
                if let Some(done) = c.done.take() {
                    let _ = done.send(());
                }
                continue;
            }
            if f & (EVENT_IDS_WRAPPED | ROOT_CHANGED) != 0 {
                c.broken = true;
                continue;
            }
            let real = c.real.clone();
            match under_root(&real, &path) {
                Some(dir) if f & MUST_SCAN_SUB_DIRS != 0 => {
                    let dir = c.rebase(dir);
                    c.changes.rescan.push(dir)
                }
                Some(dir) => {
                    let dir = c.rebase(dir);
                    c.changes.changed.push(dir)
                }
                // A folder above the root lost track: so did the root.
                None if f & MUST_SCAN_SUB_DIRS != 0 && real.starts_with(path.trim_end_matches('/')) => {
                    let root = c.root.clone();
                    c.changes.rescan.push(root)
                }
                None => {}
            }
        }
    }

    /// An empty folder of our own in the temporary folder, removed on drop.
    struct Barrier(std::path::PathBuf);

    impl Barrier {
        fn new() -> Option<Self> {
            use std::sync::atomic::{AtomicU64, Ordering};
            static SEQ: AtomicU64 = AtomicU64::new(0);
            let base = std::env::temp_dir().canonicalize().ok()?;
            let n = SEQ.fetch_add(1, Ordering::Relaxed);
            let nanos = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).ok()?.as_nanos();
            let dir = base.join(format!("spaceman-journal-{}-{n}-{nanos}", std::process::id()));
            std::fs::create_dir(&dir).ok()?;
            Some(Self(dir))
        }

        /// Writes a file in it, for an event that comes after all earlier ones.
        fn touch(&self) -> bool {
            std::fs::write(self.0.join("mark"), b"").is_ok()
        }
    }

    impl Drop for Barrier {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.0);
        }
    }

    /// The folders below `root` that changed since `since`, or `None` when
    /// the history can not say for sure.
    pub fn changes_since(root: &Path, since: &Journal) -> Option<Changes> {
        if since.volumes.iter().any(|&(dev, id)| store(dev) != Some(id)) {
            return None;
        }
        let (tx, rx) = mpsc::channel();
        let (caught_tx, caught_rx) = mpsc::channel();
        // FSEvents names folders with links resolved (/private/var, ...).
        let real = root.canonicalize().unwrap_or_else(|_| root.to_path_buf());
        let barrier = Barrier::new()?;
        // Boxed so its address stays put; freed only after the stream is.
        let collect = Box::new(Mutex::new(Collect {
            real: real.clone(),
            root: root.to_path_buf(),
            changes: Changes::default(),
            broken: false,
            done: Some(tx),
            barrier: barrier.0.clone(),
            caught_up: Some(caught_tx),
        }));
        let context = FSEventStreamContext {
            version: 0,
            info: &*collect as *const Mutex<Collect> as *mut c_void,
            retain: std::ptr::null(),
            release: std::ptr::null(),
            copy_description: std::ptr::null(),
        };
        let watch = CFArray::from_CFTypes(&[
            CFString::new(&real.to_string_lossy()),
            CFString::new(&barrier.0.to_string_lossy()),
        ]);
        let finished = unsafe {
            let stream = FSEventStreamCreate(
                std::ptr::null(),
                callback,
                &context,
                watch.as_concrete_TypeRef() as *const c_void,
                since.event,
                0.0,
                0,
            );
            if stream.is_null() {
                return None;
            }
            let queue = dispatch_queue_create(c"spaceman.journal".as_ptr(), std::ptr::null());
            FSEventStreamSetDispatchQueue(stream, queue);
            let started = FSEventStreamStart(stream) != 0;
            let finished = started
                && rx.recv_timeout(TIMEOUT).is_ok()
                && barrier.touch()
                && caught_rx.recv_timeout(CATCH_UP).is_ok();
            if started {
                FSEventStreamStop(stream);
            }
            FSEventStreamInvalidate(stream);
            // A callback can still be running on the queue after the stream
            // is stopped and invalidated. The queue is serial, so this waits
            // for it to finish before `collect` is freed below.
            dispatch_sync_f(queue, std::ptr::null_mut(), nothing);
            FSEventStreamRelease(stream);
            dispatch_release(queue);
            finished
        };
        let c = (*collect).into_inner().unwrap();
        (finished && !c.broken).then_some(c.changes)
    }

    #[cfg(test)]
    mod tests {
        use super::*;
        use std::os::unix::fs::MetadataExt;

        /// A change made right before asking still shows up, every time.
        #[test]
        fn history_includes_changes_made_just_before() {
            let base = std::env::var_os("HOME").map(std::path::PathBuf::from).unwrap();
            let tmp = tempfile::tempdir_in(&base).unwrap();
            let root = tmp.path().canonicalize().unwrap();
            let dev = std::fs::metadata(&root).unwrap().dev();
            for i in 0..5 {
                let dir = root.join(format!("d{i}"));
                std::fs::create_dir(&dir).unwrap();
                std::fs::write(dir.join("f"), b"x").unwrap();
                std::thread::sleep(Duration::from_secs(1));
                let Some(point) = now(dev) else {
                    eprintln!("no event history on this volume, nothing to test");
                    return;
                };
                std::fs::remove_file(dir.join("f")).unwrap();
                let changes = changes_since(&root, &point).expect("history");
                let all: Vec<_> = changes.changed.iter().chain(&changes.rescan).collect();
                assert!(all.iter().any(|p| p.ends_with(format!("d{i}"))), "round {i}: {changes:?}");
            }
        }

        /// The history names a folder written to after the point was taken,
        /// and not one that was left alone.
        #[test]
        fn history_names_changed_folders() {
            // A folder in the home directory: /var/folders may keep no history.
            let base = std::env::var_os("HOME").map(std::path::PathBuf::from).unwrap();
            let tmp = tempfile::tempdir_in(&base).unwrap();
            let root = tmp.path().canonicalize().unwrap();
            std::fs::create_dir_all(root.join("same")).unwrap();
            std::fs::create_dir_all(root.join("busy")).unwrap();
            let dev = std::fs::metadata(&root).unwrap().dev();
            // Let the setup reach the history before taking the point.
            std::thread::sleep(Duration::from_secs(2));
            let Some(point) = now(dev) else {
                eprintln!("no event history on this volume, nothing to test");
                return;
            };
            std::fs::write(root.join("busy/file"), b"x").unwrap();
            std::thread::sleep(Duration::from_secs(2));
            let changes = changes_since(&root, &point).expect("history");
            let all: Vec<_> = changes.changed.iter().chain(&changes.rescan).collect();
            assert!(all.iter().any(|p| p.ends_with("busy")), "{changes:?}");
            assert!(!all.iter().any(|p| p.ends_with("same")), "{changes:?}");
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn event_paths_map_to_the_scan_root() {
        let root = Path::new("/Users/me");
        assert_eq!(under_root(root, "/Users/me/a/"), Some(PathBuf::from("/Users/me/a")));
        assert_eq!(under_root(root, "/Users/me/"), Some(PathBuf::from("/Users/me")));
        assert_eq!(under_root(root, "/Users/other/"), None);
        assert_eq!(under_root(root, "/System/Volumes/Data/Users/me/b/"), Some(PathBuf::from("/Users/me/b")));
        assert_eq!(under_root(Path::new("/"), "/"), Some(PathBuf::from("/")));
        assert_eq!(under_root(Path::new("/"), "/System/Volumes/Data/x"), Some(PathBuf::from("/x")));
    }
}
