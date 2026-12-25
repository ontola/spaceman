//! Cleanup suggestions: rules that recognise space which can safely be
//! reclaimed (caches, build output, trash) or is worth a second look
//! (very large files).

use std::path::{Path, PathBuf};

use super::protect::{ProtectList, Protection};
use super::tree::{unix_now, NodeId, NodeKind, Tree};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Category {
    Cache,
    BuildOutput,
    Trash,
    Logs,
    Downloads,
    Backups,
    LargeOldFile,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Safety {
    /// Regenerated automatically when needed; removing it loses nothing.
    Safe,
    /// Probably not needed, but the user should take a look first.
    Review,
}

#[derive(Debug, Clone)]
pub struct Suggestion {
    pub node: NodeId,
    pub path: PathBuf,
    pub size: u64,
    pub title: String,
    pub reason: String,
    pub category: Category,
    pub safety: Safety,
    pub removal: Removal,
}

/// Well-known folders (caches, trash) smaller than this are not worth
/// the user's attention.
const MIN_SIZE: u64 = 50 * 1024 * 1024;
/// Project build output is everywhere; only bigger chunks are listed.
const MIN_BUILD_OUTPUT: u64 = 100 * 1024 * 1024;
/// Single files at least this big are worth a look, whatever they are.
const LARGE_FILE: u64 = 1024 * 1024 * 1024;

/// How a suggested directory is cleaned up.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Removal {
    /// The directory itself goes to the trash.
    Whole,
    /// The directory stays (apps or the OS expect it), its contents go.
    Contents,
    /// The directory is the trash: its contents are deleted for good.
    EmptyTrash,
}

/// A directory at a fixed location relative to the home directory.
struct HomeRule {
    rel: &'static str,
    removal: Removal,
    title: &'static str,
    reason: &'static str,
    category: Category,
    safety: Safety,
}

/// A directory recognised by its name, wherever it lives. Only matched when
/// `marker` (a sibling file, if any) exists, so we do not flag a random
/// folder that happens to be called "build".
struct NameRule {
    name: &'static str,
    marker: Option<&'static str>,
    title: &'static str,
    reason: &'static str,
    category: Category,
    safety: Safety,
}

use Category::*;
use Removal::*;
use Safety::*;

#[cfg(target_os = "macos")]
const HOME_RULES: &[HomeRule] = &[
    HomeRule { rel: ".Trash", removal: EmptyTrash, title: "Trash", reason: "Files in the Trash still take up space until it is emptied.", category: Trash, safety: Review },
    HomeRule { rel: "Library/Developer/Xcode/DerivedData", removal: Contents, title: "Xcode DerivedData", reason: "Xcode build intermediates. Xcode rebuilds them when needed.", category: BuildOutput, safety: Safe },
    HomeRule { rel: "Library/Developer/Xcode/iOS DeviceSupport", removal: Contents, title: "iOS device support files", reason: "Debug symbols for connected devices. Downloaded again when you connect a device.", category: Cache, safety: Safe },
    HomeRule { rel: "Library/Developer/Xcode/Archives", removal: Contents, title: "Xcode archives", reason: "Old app archives. Keep the ones you may need to symbolicate crash reports.", category: BuildOutput, safety: Review },
    HomeRule { rel: "Library/Developer/CoreSimulator/Caches", removal: Contents, title: "Simulator caches", reason: "Caches for the iOS Simulator, recreated automatically.", category: Cache, safety: Safe },
    HomeRule { rel: "Library/Caches", removal: Contents, title: "App caches", reason: "Apps store temporary data here and recreate it when needed.", category: Cache, safety: Safe },
    HomeRule { rel: "Library/Logs", removal: Contents, title: "Logs", reason: "Old log files from apps and the system.", category: Logs, safety: Safe },
    HomeRule { rel: "Library/Application Support/MobileSync/Backup", removal: Whole, title: "iPhone and iPad backups", reason: "Local device backups. Remove old ones if you back up to iCloud.", category: Backups, safety: Review },
    HomeRule { rel: "Library/Containers/com.docker.docker/Data", removal: Whole, title: "Docker data", reason: "Docker images and volumes. Prefer `docker system prune` to clean up.", category: Cache, safety: Review },
];

#[cfg(target_os = "windows")]
const HOME_RULES: &[HomeRule] = &[
    HomeRule { rel: "AppData/Local/Temp", removal: Contents, title: "Temporary files", reason: "Temporary files left behind by apps and installers.", category: Cache, safety: Safe },
    HomeRule { rel: "AppData/Local/Microsoft/Windows/INetCache", removal: Contents, title: "Internet cache", reason: "Cached web content, downloaded again when needed.", category: Cache, safety: Safe },
    HomeRule { rel: "AppData/Local/Microsoft/Windows/WER", removal: Contents, title: "Error reports", reason: "Crash and error reports Windows keeps after sending them.", category: Logs, safety: Safe },
    HomeRule { rel: "AppData/Local/CrashDumps", removal: Contents, title: "Crash dumps", reason: "Memory dumps from crashed apps.", category: Logs, safety: Safe },
    HomeRule { rel: "AppData/Local/D3DSCache", removal: Contents, title: "DirectX shader cache", reason: "Compiled graphics shaders, rebuilt by games and apps when needed.", category: Cache, safety: Safe },
    HomeRule { rel: "AppData/Local/NVIDIA/DXCache", removal: Contents, title: "NVIDIA shader cache", reason: "Compiled graphics shaders, rebuilt when needed.", category: Cache, safety: Safe },
    HomeRule { rel: "AppData/Local/NVIDIA/GLCache", removal: Contents, title: "NVIDIA OpenGL cache", reason: "Compiled graphics shaders, rebuilt when needed.", category: Cache, safety: Safe },
    HomeRule { rel: "AppData/Local/Google/Chrome/User Data/Default/Cache", removal: Contents, title: "Chrome cache", reason: "Cached web content, downloaded again when needed.", category: Cache, safety: Safe },
    HomeRule { rel: "AppData/Local/Microsoft/Edge/User Data/Default/Cache", removal: Contents, title: "Edge cache", reason: "Cached web content, downloaded again when needed.", category: Cache, safety: Safe },
    HomeRule { rel: "AppData/Local/npm-cache/_cacache", removal: Whole, title: "npm cache", reason: "Downloaded npm packages, fetched again when needed.", category: Cache, safety: Safe },
    HomeRule { rel: "AppData/Local/pip/cache", removal: Whole, title: "pip cache", reason: "Downloaded Python packages, fetched again when needed.", category: Cache, safety: Safe },
    HomeRule { rel: "AppData/Local/Yarn/Cache", removal: Whole, title: "Yarn cache", reason: "Downloaded npm packages, fetched again when needed.", category: Cache, safety: Safe },
    HomeRule { rel: "AppData/Local/pnpm/store", removal: Whole, title: "pnpm store", reason: "Downloaded npm packages, fetched again when needed.", category: Cache, safety: Safe },
    HomeRule { rel: "AppData/Local/go-build", removal: Whole, title: "Go build cache", reason: "Compiled Go packages. Prefer `go clean -cache`.", category: BuildOutput, safety: Safe },
    HomeRule { rel: "AppData/Local/Pub/Cache", removal: Whole, title: "Dart pub cache", reason: "Downloaded Dart and Flutter packages, fetched again when needed.", category: Cache, safety: Safe },
    HomeRule { rel: "AppData/Roaming/Apple Computer/MobileSync/Backup", removal: Whole, title: "iPhone and iPad backups", reason: "Local device backups made by iTunes. Remove old ones if you back up to iCloud.", category: Backups, safety: Review },
    HomeRule { rel: "Apple/MobileSync/Backup", removal: Whole, title: "iPhone and iPad backups", reason: "Local device backups made by Apple Devices. Remove old ones if you back up to iCloud.", category: Backups, safety: Review },
    HomeRule { rel: "AppData/Local/Docker", removal: Whole, title: "Docker data", reason: "Docker images and volumes. Prefer `docker system prune` to clean up.", category: Cache, safety: Review },
];

// On Android "home" is shared storage (/storage/emulated/0).
#[cfg(target_os = "android")]
const HOME_RULES: &[HomeRule] = &[
    HomeRule { rel: "DCIM/.thumbnails", removal: Contents, title: "Photo thumbnails", reason: "Small previews of your photos. The gallery recreates them when needed.", category: Cache, safety: Safe },
    HomeRule { rel: "Pictures/.thumbnails", removal: Contents, title: "Picture thumbnails", reason: "Small previews of your pictures. Recreated when needed.", category: Cache, safety: Safe },
    HomeRule { rel: "Android/media/com.whatsapp/WhatsApp/Media/.Statuses", removal: Contents, title: "WhatsApp statuses", reason: "Statuses you viewed, kept for a day.", category: Cache, safety: Safe },
];

#[cfg(not(any(target_os = "macos", target_os = "windows", target_os = "android")))]
const HOME_RULES: &[HomeRule] = &[
    HomeRule { rel: ".local/share/Trash/files", removal: EmptyTrash, title: "Trash", reason: "Files in the Trash still take up space until it is emptied.", category: Trash, safety: Review },
    HomeRule { rel: ".local/share/Steam/steamapps/shadercache", removal: Contents, title: "Steam shader cache", reason: "Compiled graphics shaders, rebuilt by games when needed.", category: Cache, safety: Safe },
    HomeRule { rel: ".local/share/containers/storage", removal: Whole, title: "Podman data", reason: "Container images and volumes. Prefer `podman system prune` to clean up.", category: Cache, safety: Review },
    HomeRule { rel: ".local/share/flatpak/repo", removal: Whole, title: "Flatpak repository", reason: "Per-user Flatpak downloads. Prefer `flatpak uninstall --unused` to clean up.", category: Cache, safety: Review },
];

/// Cross-platform developer and package manager caches.
const COMMON_HOME_RULES: &[HomeRule] = &[
    HomeRule { rel: ".ollama/models", removal: Contents, title: "Ollama models", reason: "Local AI models. Download them again with `ollama pull`, which can take a long time.", category: Cache, safety: Review },
    HomeRule { rel: ".lmstudio/models", removal: Contents, title: "LM Studio models", reason: "Local AI models. Download them again in LM Studio, which can take a long time.", category: Cache, safety: Review },
    HomeRule { rel: ".pnpm-store", removal: Whole, title: "pnpm store", reason: "Downloaded npm packages, fetched again when needed.", category: Cache, safety: Safe },
    HomeRule { rel: "Library/pnpm/store", removal: Whole, title: "pnpm store", reason: "Downloaded npm packages, fetched again when needed.", category: Cache, safety: Safe },
    HomeRule { rel: ".yarn/berry/cache", removal: Whole, title: "Yarn cache", reason: "Downloaded npm packages, fetched again when needed.", category: Cache, safety: Safe },
    HomeRule { rel: ".bun/install/cache", removal: Whole, title: "Bun cache", reason: "Downloaded packages, fetched again when needed.", category: Cache, safety: Safe },
    HomeRule { rel: "go/pkg/mod", removal: Whole, title: "Go module cache", reason: "Downloaded Go modules, fetched again when needed. Prefer `go clean -modcache`.", category: Cache, safety: Safe },
    HomeRule { rel: ".nuget/packages", removal: Whole, title: "NuGet cache", reason: "Downloaded .NET packages, fetched again when needed.", category: Cache, safety: Safe },
    HomeRule { rel: ".npm/_cacache", removal: Whole, title: "npm cache", reason: "Downloaded npm packages, fetched again when needed.", category: Cache, safety: Safe },
    HomeRule { rel: ".gradle/caches", removal: Whole, title: "Gradle cache", reason: "Downloaded dependencies and build caches for Gradle.", category: Cache, safety: Safe },
    HomeRule { rel: ".cargo/registry/cache", removal: Whole, title: "Cargo download cache", reason: "Downloaded Rust crates, fetched again when needed.", category: Cache, safety: Safe },
    HomeRule { rel: ".pub-cache", removal: Whole, title: "Dart pub cache", reason: "Downloaded Dart and Flutter packages, fetched again when needed.", category: Cache, safety: Safe },
    HomeRule { rel: ".m2/repository", removal: Whole, title: "Maven repository", reason: "Downloaded Java dependencies, fetched again when needed.", category: Cache, safety: Safe },
    HomeRule { rel: "Downloads", removal: Contents, title: "Downloads", reason: "Installers and files you downloaded. Often no longer needed.", category: Downloads, safety: Review },
];

const NAME_RULES: &[NameRule] = &[
    NameRule { name: "node_modules", marker: Some("package.json"), title: "node_modules", reason: "JavaScript dependencies. Restore with `npm install`.", category: BuildOutput, safety: Safe },
    NameRule { name: "target", marker: Some("Cargo.toml"), title: "Rust build output", reason: "Compiled Rust artifacts. Rebuilt by `cargo build`.", category: BuildOutput, safety: Safe },
    NameRule { name: "build", marker: Some("pubspec.yaml"), title: "Flutter build output", reason: "Compiled Flutter artifacts. Rebuilt by `flutter build`.", category: BuildOutput, safety: Safe },
    NameRule { name: ".dart_tool", marker: Some("pubspec.yaml"), title: "Dart tool cache", reason: "Generated by the Dart tooling, recreated by `flutter pub get`.", category: BuildOutput, safety: Safe },
    NameRule { name: "Pods", marker: Some("Podfile"), title: "CocoaPods", reason: "iOS dependencies. Restore with `pod install`.", category: BuildOutput, safety: Safe },
    NameRule { name: ".next", marker: Some("package.json"), title: "Next.js build output", reason: "Rebuilt by `next build`.", category: BuildOutput, safety: Safe },
    NameRule { name: ".gradle", marker: Some("settings.gradle"), title: "Gradle project cache", reason: "Recreated on the next Gradle build.", category: BuildOutput, safety: Safe },
    NameRule { name: ".venv", marker: None, title: "Python virtualenv", reason: "Python environment. Recreate it from requirements if you still use the project.", category: BuildOutput, safety: Review },
    NameRule { name: "__pycache__", marker: None, title: "Python bytecode cache", reason: "Recreated automatically by Python.", category: BuildOutput, safety: Safe },
];

pub fn suggest(tree: &Tree, home: Option<&Path>, protect: &ProtectList) -> Vec<Suggestion> {
    let now = unix_now();
    let mut out = Vec::new();
    let mut stack = vec![Tree::ROOT];
    while let Some(id) = stack.pop() {
        let Some(node) = tree.get(id) else { continue };
        if node.size < MIN_SIZE.min(LARGE_FILE) || node.kind == NodeKind::Aggregate {
            continue;
        }
        let path = tree.path(id);
        let protection = protect.check(&path);
        if protection == Protection::Protected {
            continue;
        }

        let large = |reason: String| Suggestion {
            node: id,
            size: node.size,
            title: node.name.to_string(),
            reason,
            category: LargeOldFile,
            safety: Review,
            removal: Whole,
            path: path.clone(),
        };
        let days = if node.modified > 0 { (now - node.modified) / 86400 } else { -1 };

        if node.kind == NodeKind::File {
            if node.size >= LARGE_FILE && removable(&path, Whole) {
                out.push(large(large_file_reason(days)));
            }
            continue;
        }

        match bundle_kind(&node.name) {
            // Apps and libraries are managed as a whole: a big file inside
            // one is not something to remove by hand.
            Some(Bundle::Opaque) => continue,
            // A virtual machine or disk image looks like a folder but is one
            // thing to keep or remove.
            Some(Bundle::Document) => {
                if node.size >= LARGE_FILE && protection == Protection::None && removable(&path, Whole) {
                    out.push(large(large_file_reason(days)));
                }
                continue;
            }
            None => {}
        }

        // A directory containing something protected can't be suggested as a
        // whole, but its other children still can.
        if protection == Protection::None {
            if let Some(s) = match_dir(id, &path, &node.name, node.size, home) {
                let min = if s.category == BuildOutput { MIN_BUILD_OUTPUT } else { MIN_SIZE };
                if s.size >= min && removable(&path, s.removal) {
                    out.push(s);
                }
                // Never look inside a match: no nested duplicates.
                continue;
            }
        }
        stack.extend(node.children.iter().copied());
    }
    out.sort_by_key(|s| std::cmp::Reverse(s.size));
    out
}

/// How removing `path` should be done: some well-known folders must be
/// emptied rather than removed themselves.
pub fn removal_for(path: &Path, home: Option<&Path>) -> Removal {
    if let Some(home) = home {
        if KEEP_DIRS.iter().any(|d| path == home.join(d)) {
            return Contents;
        }
    }
    home_rule(path, home).map_or(Whole, |r| r.removal)
}

/// Folders in the home directory that tools expect to exist, while their
/// contents are suggested one by one.
const KEEP_DIRS: &[&str] = &[".cache"];

/// Folders in `~/.cache` that hold downloaded AI models: tens of gigabytes
/// that take long to fetch again, so never listed as a plain cache.
const MODEL_CACHES: &[(&str, &str)] = &[
    ("huggingface", "Hugging Face models"),
    ("torch", "PyTorch models"),
    ("lm-studio", "LM Studio models"),
    ("whisper", "Whisper models"),
];

/// Where Xcode keeps one folder per simulator device.
const SIMULATOR_DEVICES: &str = "Library/Developer/CoreSimulator/Devices";

enum Bundle {
    /// Never look inside: apps, frameworks, photo and music libraries.
    Opaque,
    /// One large thing: a virtual machine or disk image.
    Document,
}

fn bundle_kind(name: &str) -> Option<Bundle> {
    let ext = Path::new(name).extension()?.to_str()?.to_ascii_lowercase();
    match ext.as_str() {
        "app" | "framework" | "bundle" | "plugin" | "kext" | "appex" | "photoslibrary" | "musiclibrary"
        | "tvlibrary" | "photolibrary" | "aplibrary" => Some(Bundle::Opaque),
        "utm" | "pvm" | "vmwarevm" | "sparsebundle" => Some(Bundle::Document),
        _ => None,
    }
}

/// False for things the user can't or shouldn't remove: files owned by the
/// system, or the swap and hibernation files Windows keeps on each drive.
fn removable(path: &Path, removal: Removal) -> bool {
    #[cfg(windows)]
    {
        use std::path::Component;
        let name = path.file_name().and_then(|n| n.to_str()).unwrap_or("");
        if ["pagefile.sys", "hiberfil.sys", "swapfile.sys"].iter().any(|f| name.eq_ignore_ascii_case(f)) {
            return false;
        }
        let top = path.components().find_map(|c| match c {
            Component::Normal(n) => n.to_str(),
            _ => None,
        });
        if let Some(top) = top {
            if ["Windows", "Program Files", "Program Files (x86)", "ProgramData"].iter().any(|d| top.eq_ignore_ascii_case(d)) {
                return false;
            }
        }
    }
    // Removing an item changes its folder; emptying a folder changes it.
    let dir = match removal {
        Whole => path.parent(),
        Contents | EmptyTrash => Some(path),
    };
    dir.is_none_or(writable)
}

#[cfg(any(target_os = "macos", target_os = "linux"))]
fn writable(dir: &Path) -> bool {
    use std::os::unix::ffi::OsStrExt;
    let Ok(c) = std::ffi::CString::new(dir.as_os_str().as_bytes()) else { return false };
    // SAFETY: `c` is a valid NUL-terminated string for the call's duration.
    if unsafe { libc::access(c.as_ptr(), libc::W_OK) } == 0 {
        return true;
    }
    // Only a clear "not allowed" counts: a folder that is gone by now is
    // handled when deleting.
    let err = std::io::Error::last_os_error().raw_os_error();
    !matches!(err, Some(libc::EACCES | libc::EPERM | libc::EROFS))
}

#[cfg(not(any(target_os = "macos", target_os = "linux")))]
fn writable(_dir: &Path) -> bool {
    true
}

/// The name of the simulator device stored at `dir`, like
/// "iPhone 16 (iOS 18.2)", when Xcode's description of it can be read.
#[cfg(target_os = "macos")]
fn simulator_name(dir: &Path) -> Option<String> {
    let value = plist::Value::from_file(dir.join("device.plist")).ok()?;
    let dict = value.as_dictionary()?;
    let name = dict.get("name")?.as_string()?;
    let runtime = dict.get("runtime").and_then(|r| r.as_string()).and_then(|r| {
        let (os, version) = r.rsplit('.').next()?.split_once('-')?;
        Some(format!("{os} {}", version.replace('-', ".")))
    });
    Some(match runtime {
        Some(r) => format!("{name} ({r})"),
        None => name.to_string(),
    })
}

#[cfg(not(target_os = "macos"))]
fn simulator_name(_dir: &Path) -> Option<String> {
    None
}

/// The rule for a well-known folder at exactly `path`, if any.
fn home_rule(path: &Path, home: Option<&Path>) -> Option<&'static HomeRule> {
    let rel = path.strip_prefix(home?).ok()?;
    HOME_RULES.iter().chain(COMMON_HOME_RULES).find(|r| rel == Path::new(r.rel))
}

/// Why a very large file is suggested, given how many days ago it last
/// changed (negative when unknown).
fn large_file_reason(days: i64) -> String {
    match days {
        d if d < 0 => "Very large file.".to_string(),
        0 => "Very large file, changed today.".to_string(),
        1 => "Very large file, last changed yesterday.".to_string(),
        d => format!("Very large file, last changed {d} days ago."),
    }
}

fn match_dir(id: NodeId, path: &Path, name: &str, size: u64, home: Option<&Path>) -> Option<Suggestion> {
    let make = |title: &str, reason: &str, category, safety, removal| Suggestion {
        node: id,
        path: path.to_path_buf(),
        size,
        title: title.to_string(),
        reason: reason.to_string(),
        category,
        safety,
        removal,
    };
    if let Some(r) = home_rule(path, home) {
        return Some(make(r.title, r.reason, r.category, r.safety, r.removal));
    }
    if let (Some(home), Some(parent)) = (home, path.parent()) {
        if parent == home.join(".cache") {
            if let Some((_, title)) = MODEL_CACHES.iter().find(|(n, _)| *n == name) {
                let reason = "Downloaded AI models. Fetched again when needed, which can take a long time.";
                return Some(make(title, reason, Cache, Review, Whole));
            }
            let reason = "Command line tools keep downloads and caches here. They fetch them again when needed.";
            return Some(make("Tool caches", reason, Cache, Safe, Whole));
        }
        if parent == home.join(SIMULATOR_DEVICES) && path.join("device.plist").exists() {
            let title = simulator_name(path).map_or("Simulator device".to_string(), |n| format!("Simulator: {n}"));
            let reason = "A simulator device with its apps and their data. Xcode no longer lists it once removed.";
            return Some(make(&title, reason, Cache, Review, Whole));
        }
    }
    for r in NAME_RULES {
        if r.name != name {
            continue;
        }
        let ok = match (r.marker, path.parent()) {
            (None, _) => true,
            (Some(m), Some(parent)) => parent.join(m).exists(),
            (Some(_), None) => false,
        };
        if ok {
            return Some(make(r.title, r.reason, r.category, r.safety, Whole));
        }
    }
    None
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::core::scan::{scan, ScanOptions, ScanProgress};
    use std::fs;

    fn write(path: &Path, bytes: usize) {
        fs::create_dir_all(path.parent().unwrap()).unwrap();
        fs::write(path, vec![1u8; bytes]).unwrap();
    }

    #[test]
    fn well_known_folders_are_emptied_not_removed() {
        let home = Path::new("/home/u");
        assert_eq!(removal_for(&home.join("Downloads"), Some(home)), Contents);
        assert_eq!(removal_for(&home.join("Downloads/x.zip"), Some(home)), Whole);
        assert_eq!(removal_for(&home.join(".npm/_cacache"), Some(home)), Whole);
        assert_eq!(removal_for(Path::new("/elsewhere/Downloads"), Some(home)), Whole);
    }

    #[cfg(windows)]
    #[test]
    fn windows_rules_match_backslash_paths() {
        let home = Path::new(r"C:\Users\u");
        assert_eq!(removal_for(Path::new(r"C:\Users\u\AppData\Local\Temp"), Some(home)), Contents);
        assert_eq!(removal_for(Path::new(r"C:\Users\u\AppData\Local\Temp\x.tmp"), Some(home)), Whole);
        assert_eq!(removal_for(Path::new(r"C:\Users\u\Downloads"), Some(home)), Contents);
    }

    #[test]
    fn finds_build_output_and_respects_protection() {
        let tmp = tempfile::tempdir().unwrap();
        let home = tmp.path();
        write(&home.join("code/app/package.json"), 10);
        write(&home.join("code/app/node_modules/x/big.bin"), 101 * 1024 * 1024);
        write(&home.join("code/lib/Cargo.toml"), 10);
        write(&home.join("code/lib/target/debug/big.bin"), 101 * 1024 * 1024);
        // Named "target" but not a Rust project: must not be flagged.
        write(&home.join("code/other/target/big.bin"), 101 * 1024 * 1024);
        write(&home.join(".npm/_cacache/big.bin"), 51 * 1024 * 1024);

        let tree = scan(home, &ScanOptions::default(), &ScanProgress::default()).unwrap();
        let mut protect = ProtectList::default();
        let found = suggest(&tree, Some(home), &protect);
        let paths: Vec<_> = found.iter().map(|s| s.path.clone()).collect();
        assert!(paths.contains(&home.join("code/app/node_modules")));
        assert!(paths.contains(&home.join("code/lib/target")));
        assert!(paths.contains(&home.join(".npm/_cacache")));
        assert!(!paths.contains(&home.join("code/other/target")));
        // Nested matches are not reported separately.
        assert!(!paths.iter().any(|p| p.starts_with(home.join("code/app/node_modules/x"))));

        protect.add(home.join("code/lib")).unwrap();
        let found = suggest(&tree, Some(home), &protect);
        assert!(!found.iter().any(|s| s.path.starts_with(home.join("code/lib"))));

        // Protecting something inside a cache stops the cache as a whole from
        // being suggested.
        protect.add(home.join(".npm/_cacache/big.bin")).unwrap();
        let found = suggest(&tree, Some(home), &protect);
        assert!(!found.iter().any(|s| s.path == home.join(".npm/_cacache")));
    }

    #[test]
    fn tool_caches_are_listed_apart_from_ai_models() {
        let tmp = tempfile::tempdir().unwrap();
        let home = tmp.path();
        write(&home.join(".cache/pip/x.bin"), 60 * 1024 * 1024);
        write(&home.join(".cache/huggingface/hub/model.bin"), 60 * 1024 * 1024);
        let tree = scan(home, &ScanOptions::default(), &ScanProgress::default()).unwrap();
        let found = suggest(&tree, Some(home), &ProtectList::default());
        let pip = found.iter().find(|s| s.path == home.join(".cache/pip")).unwrap();
        assert_eq!((pip.title.as_str(), pip.safety, pip.removal), ("Tool caches", Safe, Whole));
        let hf = found.iter().find(|s| s.path == home.join(".cache/huggingface")).unwrap();
        assert_eq!((hf.title.as_str(), hf.safety), ("Hugging Face models", Review));
        assert!(!found.iter().any(|s| s.path == home.join(".cache")));
        assert_eq!(removal_for(&home.join(".cache"), Some(home)), Contents);
    }

    #[test]
    fn simulator_devices_are_listed_one_by_one() {
        let tmp = tempfile::tempdir().unwrap();
        let home = tmp.path();
        let devices = home.join(SIMULATOR_DEVICES);
        write(&devices.join("AAAA/device.plist"), 10);
        write(&devices.join("AAAA/data/big.bin"), 60 * 1024 * 1024);
        write(&devices.join("device_set.plist"), 10);
        let tree = scan(home, &ScanOptions::default(), &ScanProgress::default()).unwrap();
        let found = suggest(&tree, Some(home), &ProtectList::default());
        assert_eq!(found.len(), 1);
        assert_eq!(found[0].path, devices.join("AAAA"));
        assert_eq!((found[0].safety, found[0].removal), (Review, Whole));
    }

    #[test]
    fn large_files_in_bundles() {
        use crate::core::tree::Node;
        let node = |name: &str, parent, kind, size, children: Vec<NodeId>| Node {
            name: Box::from(name),
            parent,
            kind,
            size,
            file_count: 1,
            modified: 0,
            stamp: 0,
            children,
            removed: false,
        };
        let tree = Tree {
            root_path: "/home/u".into(),
            nodes: vec![
                node("", None, NodeKind::Dir, 4 * LARGE_FILE, vec![1, 3]),
                node("Xcode.app", Some(0), NodeKind::Dir, 2 * LARGE_FILE, vec![2]),
                node("huge.dat", Some(1), NodeKind::File, 2 * LARGE_FILE, vec![]),
                node("Linux.utm", Some(0), NodeKind::Dir, 2 * LARGE_FILE, vec![4]),
                node("disk.img", Some(3), NodeKind::File, 2 * LARGE_FILE, vec![]),
            ],
            ..Default::default()
        };
        let found = suggest(&tree, None, &ProtectList::default());
        let paths: Vec<_> = found.iter().map(|s| s.path.clone()).collect();
        // Nothing from inside the app; the virtual machine as a whole.
        assert_eq!(paths, vec![PathBuf::from("/home/u/Linux.utm")]);
        assert_eq!(found[0].category, LargeOldFile);
    }

    #[test]
    fn large_file_reasons_say_how_old() {
        assert_eq!(large_file_reason(-1), "Very large file.");
        assert_eq!(large_file_reason(0), "Very large file, changed today.");
        assert_eq!(large_file_reason(1), "Very large file, last changed yesterday.");
        assert_eq!(large_file_reason(30), "Very large file, last changed 30 days ago.");
    }

    #[test]
    fn without_home_only_names_match() {
        assert_eq!(removal_for(Path::new("/home/u/Downloads"), None), Whole);
        let tmp = tempfile::tempdir().unwrap();
        write(&tmp.path().join("p/__pycache__/x.pyc"), 101 * 1024 * 1024);
        write(&tmp.path().join(".npm/_cacache/big.bin"), 51 * 1024 * 1024);
        let tree = scan(tmp.path(), &ScanOptions::default(), &ScanProgress::default()).unwrap();
        let found = suggest(&tree, None, &ProtectList::default());
        let paths: Vec<_> = found.iter().map(|s| s.path.clone()).collect();
        assert_eq!(paths, vec![tmp.path().join("p/__pycache__")]);
    }

    #[test]
    fn small_matches_are_left_out() {
        let tmp = tempfile::tempdir().unwrap();
        let home = tmp.path();
        // Build output needs 100 MB, caches 50 MB.
        write(&home.join("app/package.json"), 10);
        write(&home.join("app/node_modules/x.bin"), 60 * 1024 * 1024);
        write(&home.join(".pub-cache/x.bin"), 40 * 1024 * 1024);
        let tree = scan(home, &ScanOptions::default(), &ScanProgress::default()).unwrap();
        assert!(suggest(&tree, Some(home), &ProtectList::default()).is_empty());
    }

    #[test]
    fn suggestions_are_largest_first_with_their_details() {
        let tmp = tempfile::tempdir().unwrap();
        let home = tmp.path();
        write(&home.join(".gradle/caches/x.bin"), 60 * 1024 * 1024);
        write(&home.join("Downloads/a.dmg"), 80 * 1024 * 1024);
        write(&home.join("venv-project/.venv/lib.bin"), 120 * 1024 * 1024);
        let tree = scan(home, &ScanOptions::default(), &ScanProgress::default()).unwrap();
        let found = suggest(&tree, Some(home), &ProtectList::default());
        let titles: Vec<_> = found.iter().map(|s| s.title.as_str()).collect();
        assert_eq!(titles, ["Python virtualenv", "Downloads", "Gradle cache"]);
        assert!(found.windows(2).all(|w| w[0].size >= w[1].size));

        let downloads = &found[1];
        assert_eq!((downloads.category, downloads.safety, downloads.removal), (Downloads, Review, Contents));
        assert_eq!(tree.path(downloads.node), home.join("Downloads"));
        let gradle = &found[2];
        assert_eq!((gradle.category, gradle.safety, gradle.removal), (Cache, Safe, Whole));
    }

    #[test]
    fn very_large_files_are_suggested_unless_protected() {
        // Built by hand: writing a real gigabyte would make the test slow.
        use crate::core::tree::{unix_now, Node};
        let node = |name: &str, parent, kind, size, modified, children: Vec<NodeId>| Node {
            name: Box::from(name),
            parent,
            kind,
            size,
            file_count: 1,
            modified,
            stamp: 0,
            children,
            removed: false,
        };
        let tree = Tree {
            root_path: "/home/u".into(),
            nodes: vec![
                node("", None, NodeKind::Dir, 2 * LARGE_FILE, 0, vec![1, 2]),
                node("film.mkv", Some(0), NodeKind::File, LARGE_FILE, unix_now() - 3 * 86400, vec![]),
                node("old.iso", Some(0), NodeKind::File, LARGE_FILE - 1, 0, vec![]),
            ],
            ..Default::default()
        };
        let mut protect = ProtectList::default();
        let found = suggest(&tree, None, &protect);
        assert_eq!(found.len(), 1);
        assert_eq!(found[0].path, Path::new("/home/u/film.mkv"));
        assert_eq!((found[0].category, found[0].safety, found[0].removal), (LargeOldFile, Review, Whole));
        assert_eq!(found[0].reason, "Very large file, last changed 3 days ago.");

        protect.add("/home/u/film.mkv".into()).unwrap();
        assert!(suggest(&tree, None, &protect).is_empty());
    }
}
