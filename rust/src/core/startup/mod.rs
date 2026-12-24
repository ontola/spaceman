//! Programs that start by themselves when the user logs in: what they are,
//! who made them, what they cost right now, and switching them on or off.
//!
//! Switching never deletes anything. Each platform keeps its own "off"
//! marker next to the entry (Windows: StartupApproved, like Task Manager;
//! macOS: launchd's disabled list; Linux: `Hidden=true`), so turning an item
//! back on restores it exactly.

use std::collections::HashMap;
use std::path::Path;

use sysinfo::{ProcessRefreshKind, ProcessesToUpdate, System, UpdateKind};

#[cfg(target_os = "linux")]
mod linux;
#[cfg(target_os = "macos")]
mod macos;
#[cfg(windows)]
mod windows;

#[cfg(target_os = "linux")]
use linux as platform;
#[cfg(target_os = "macos")]
use macos as platform;
#[cfg(windows)]
use windows as platform;

/// Where an item is registered.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum StartupKind {
    /// Windows: a Run key in the registry.
    Registry,
    /// Windows: a shortcut or program in a Startup folder.
    StartupFolder,
    /// macOS: a launchd agent, started in the user's session.
    LaunchAgent,
    /// macOS: a launchd daemon, started by the system for everyone.
    LaunchDaemon,
    /// Linux: an XDG autostart entry.
    Autostart,
}

/// Whose login starts it, which also says who may change it.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum StartupScope {
    CurrentUser,
    AllUsers,
    /// Started by the system itself, before anyone logs in.
    System,
}

/// When the system starts it.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum StartupTrigger {
    /// At login (or boot), every time.
    Login,
    /// On a schedule, such as every hour.
    Periodic,
    /// Only when something asks for it.
    OnDemand,
}

/// Facts worth a second look. None of these say an item is harmful.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum StartupFlag {
    /// The program it would start is not there any more.
    MissingProgram,
    /// The program lives in a temporary or downloads folder, where
    /// installed software normally does not.
    UnusualLocation,
}

pub struct StartupItem {
    /// Stable for the same entry between listings; pass it back to switch.
    pub id: String,
    pub name: String,
    /// The full command as registered.
    pub command: String,
    /// The program the command starts, when it could be found.
    pub program: Option<String>,
    /// The registry key or file where it is registered.
    pub location: String,
    pub kind: StartupKind,
    pub scope: StartupScope,
    pub trigger: StartupTrigger,
    /// Company or app that made the program, when it says so.
    pub publisher: Option<String>,
    pub enabled: bool,
    /// Whether SpaceMan can switch it.
    pub can_toggle: bool,
    /// Switching it asks for an administrator password or confirmation.
    pub needs_admin: bool,
    pub flags: Vec<StartupFlag>,
    /// How many processes of its program run now.
    pub running: u32,
    /// Memory those processes use now, in bytes.
    pub memory_bytes: u64,
}

/// What a platform module found, before the shared facts are added.
pub(crate) struct Found {
    pub key: String,
    pub name: String,
    pub command: String,
    pub program: Option<String>,
    pub location: String,
    pub kind: StartupKind,
    pub scope: StartupScope,
    pub trigger: StartupTrigger,
    pub publisher: Option<String>,
    pub enabled: bool,
    pub can_toggle: bool,
    pub needs_admin: bool,
}

impl Found {
    fn id(&self) -> String {
        format!("{:?}:{:?}:{}", self.kind, self.scope, self.key)
    }
}

#[cfg(not(any(target_os = "linux", target_os = "macos", windows)))]
mod platform {
    pub(crate) fn list() -> Vec<super::Found> {
        Vec::new()
    }
    pub(crate) fn set_enabled(_: &super::Found, _: bool) -> anyhow::Result<()> {
        anyhow::bail!("Startup items can not be changed on this system")
    }
}

/// Everything that starts by itself, with what it uses right now.
pub fn list() -> Vec<StartupItem> {
    let found = platform::list();
    let usage = Usage::now();
    let mut items: Vec<StartupItem> = found
        .into_iter()
        .map(|f| {
            let (running, memory_bytes) = f
                .program
                .as_deref()
                .map(|p| usage.of(p))
                .unwrap_or_default();
            let flags = flags(f.program.as_deref());
            StartupItem {
                id: f.id(),
                name: f.name,
                command: f.command,
                program: f.program,
                location: f.location,
                kind: f.kind,
                scope: f.scope,
                trigger: f.trigger,
                publisher: f.publisher,
                enabled: f.enabled,
                can_toggle: f.can_toggle,
                needs_admin: f.needs_admin,
                flags,
                running,
                memory_bytes,
            }
        })
        .collect();
    items.sort_by(|a, b| {
        b.memory_bytes
            .cmp(&a.memory_bytes)
            .then_with(|| a.name.to_lowercase().cmp(&b.name.to_lowercase()))
    });
    items
}

/// Switches one item on or off. Takes effect at the next login; what runs
/// now keeps running.
pub fn set_enabled(id: &str, enabled: bool) -> anyhow::Result<()> {
    let found = platform::list()
        .into_iter()
        .find(|f| f.id() == id)
        .ok_or_else(|| anyhow::anyhow!("This startup item is gone. Refresh the list."))?;
    if !found.can_toggle {
        anyhow::bail!("SpaceMan can not switch this item");
    }
    if found.enabled == enabled {
        return Ok(());
    }
    platform::set_enabled(&found, enabled)
}

fn flags(program: Option<&str>) -> Vec<StartupFlag> {
    let Some(program) = program else {
        return Vec::new();
    };
    let mut flags = Vec::new();
    let path = Path::new(program);
    if path.is_absolute() && !path.exists() {
        flags.push(StartupFlag::MissingProgram);
    }
    if unusual_location(program) {
        flags.push(StartupFlag::UnusualLocation);
    }
    flags
}

/// Temporary and download folders: installers put programs elsewhere.
pub(crate) fn unusual_location(program: &str) -> bool {
    let p = program.replace('\\', "/").to_lowercase();
    let folders = [
        "/temp/",
        "/tmp/",
        "/appdata/local/temp/",
        "/downloads/",
        "/private/var/folders/",
        "/var/folders/",
        "/var/tmp/",
        "/$recycle.bin/",
        "/.trash/",
    ];
    folders.iter().any(|f| p.contains(f)) || p.starts_with("tmp/")
}

/// Running processes by program, to say what an item costs now.
struct Usage {
    by_path: HashMap<String, (u32, u64)>,
    by_name: HashMap<String, (u32, u64)>,
}

impl Usage {
    fn now() -> Self {
        let mut system = System::new();
        system.refresh_processes_specifics(
            ProcessesToUpdate::All,
            true,
            ProcessRefreshKind::nothing()
                .with_memory()
                .with_exe(UpdateKind::OnlyIfNotSet),
        );
        let mut by_path: HashMap<String, (u32, u64)> = HashMap::new();
        let mut by_name: HashMap<String, (u32, u64)> = HashMap::new();
        for process in system.processes().values() {
            // Threads show up as processes on Linux; count each once.
            if process.thread_kind().is_some() {
                continue;
            }
            let memory = process.memory();
            match process.exe() {
                Some(exe) => {
                    let e = by_path.entry(normalize(&exe.to_string_lossy())).or_default();
                    e.0 += 1;
                    e.1 += memory;
                }
                // Windows hides the path of elevated processes from others.
                None => {
                    let e = by_name
                        .entry(process.name().to_string_lossy().to_lowercase())
                        .or_default();
                    e.0 += 1;
                    e.1 += memory;
                }
            }
        }
        Usage { by_path, by_name }
    }

    fn of(&self, program: &str) -> (u32, u64) {
        if let Some(&u) = self.by_path.get(&normalize(program)) {
            return u;
        }
        let name = Path::new(program)
            .file_name()
            .map(|n| n.to_string_lossy().to_lowercase())
            .unwrap_or_default();
        self.by_name.get(&name).copied().unwrap_or_default()
    }
}

fn normalize(path: &str) -> String {
    if cfg!(any(windows, target_os = "macos")) {
        // Both usually have case-insensitive file systems.
        path.to_lowercase()
    } else {
        path.to_string()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn unusual_locations() {
        assert!(unusual_location(r"C:\Users\a\AppData\Local\Temp\x.exe"));
        assert!(unusual_location("/Users/a/Downloads/tool"));
        assert!(unusual_location("/private/var/folders/xy/T/helper"));
        assert!(!unusual_location(r"C:\Program Files\App\app.exe"));
        assert!(!unusual_location("/Applications/App.app/Contents/MacOS/App"));
    }

    #[test]
    fn missing_program_is_flagged() {
        let dir = tempfile::tempdir().unwrap();
        let there = dir.path().join("there");
        std::fs::write(&there, "").unwrap();
        let gone = dir.path().join("gone");
        // (The temp folder itself also counts as an unusual location.)
        assert!(!flags(Some(&there.to_string_lossy())).contains(&StartupFlag::MissingProgram));
        assert!(flags(Some(&gone.to_string_lossy())).contains(&StartupFlag::MissingProgram));
        // A bare name is looked up on PATH by the system; don't guess.
        assert!(flags(Some("helper")).is_empty());
    }
}
