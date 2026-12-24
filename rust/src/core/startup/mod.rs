//! Programs that start by themselves when the user logs in: what they are,
//! who made them, what they cost right now, and switching them on or off.
//!
//! Switching never deletes anything. Each platform keeps its own "off"
//! marker next to the entry (Windows: StartupApproved, like Task Manager;
//! macOS: launchd's disabled list; Linux: `Hidden=true`), so turning an item
//! back on restores it exactly.

use std::collections::HashMap;
use std::path::Path;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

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
    /// Share of the whole machine's CPU they use now, 0 to 100.
    pub cpu_percent: f64,
    /// CPU time they used since they started, in milliseconds.
    pub cpu_ms: u64,
    /// Bytes they read and wrote since they started. On Windows this
    /// includes network and device I/O.
    pub io_bytes: u64,
    /// When the first of them started, in Unix seconds.
    pub started_at: Option<i64>,
}

/// What startup items used in the first minutes after a login.
pub struct LoginImpact {
    /// When the session started, in Unix seconds.
    pub login_at: i64,
    /// How long after the login this was measured, in seconds.
    pub window_secs: u32,
    pub items: Vec<ItemImpact>,
}

pub struct ItemImpact {
    pub id: String,
    pub cpu_ms: u64,
    pub io_bytes: u64,
    /// Seconds between the login and its first process.
    pub started_after_secs: u32,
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
            let cost = f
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
                running: cost.running,
                memory_bytes: cost.memory,
                cpu_percent: cost.cpu_percent,
                cpu_ms: cost.cpu_ms,
                io_bytes: cost.io_bytes,
                started_at: (cost.started_at > 0).then_some(cost.started_at as i64),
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

/// When the current session started, in Unix seconds.
pub fn login_at() -> i64 {
    Usage::now().login_at() as i64
}

/// What each enabled item used since the login, counting only processes
/// that started in the first minutes of the session. Meant to run a
/// couple of minutes after login, when that equals its startup cost.
pub fn login_impact() -> LoginImpact {
    let usage = Usage::now();
    let login = usage.login_at();
    let now = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(login);
    let window = now.saturating_sub(login);
    let items = platform::list()
        .into_iter()
        .filter(|f| f.enabled && f.trigger == StartupTrigger::Login)
        .filter_map(|f| {
            let program = f.program.as_deref()?;
            // Processes started later (opened by hand) are not startup cost.
            let cost = usage.of_started(program, |p| {
                p.started_at + 5 >= login && p.started_at <= login + window.max(120)
            });
            (cost.running > 0).then(|| ItemImpact {
                id: f.id(),
                cpu_ms: cost.cpu_ms,
                io_bytes: cost.io_bytes,
                started_after_secs: cost.started_at.saturating_sub(login) as u32,
            })
        })
        .collect();
    LoginImpact {
        login_at: login as i64,
        window_secs: window.min(u32::MAX as u64) as u32,
        items,
    }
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

/// One running process, as far as startup items care.
#[derive(Clone, Copy, Default)]
struct Proc {
    parent: Option<u32>,
    memory: u64,
    cpu_percent: f64,
    cpu_ms: u64,
    io_bytes: u64,
    started_at: u64,
}

/// What one item's processes, helpers included, use.
#[derive(Clone, Copy, Default, Debug, PartialEq)]
struct Cost {
    pub running: u32,
    pub memory: u64,
    pub cpu_percent: f64,
    pub cpu_ms: u64,
    pub io_bytes: u64,
    /// Earliest process start, in Unix seconds; 0 when nothing runs.
    pub started_at: u64,
}

impl Cost {
    fn add(&mut self, p: &Proc) {
        self.running += 1;
        self.memory += p.memory;
        self.cpu_percent += p.cpu_percent;
        self.cpu_ms += p.cpu_ms;
        self.io_bytes += p.io_bytes;
        if self.started_at == 0 || (p.started_at > 0 && p.started_at < self.started_at) {
            self.started_at = p.started_at;
        }
    }
}

/// Running processes, to say what an item costs now. Helpers that an
/// item's program started (a launcher's web views) count with it.
struct Usage {
    procs: HashMap<u32, Proc>,
    children: HashMap<u32, Vec<u32>>,
    by_path: HashMap<String, Vec<u32>>,
    by_name: HashMap<String, Vec<u32>>,
    names: HashMap<u32, String>,
}

impl Usage {
    /// Two readings a moment apart, for CPU use right now.
    fn now() -> Self {
        let mut system = System::new();
        let kind = ProcessRefreshKind::nothing()
            .with_memory()
            .with_cpu()
            .with_disk_usage()
            .with_exe(UpdateKind::OnlyIfNotSet);
        system.refresh_processes_specifics(ProcessesToUpdate::All, true, kind);
        std::thread::sleep(sysinfo::MINIMUM_CPU_UPDATE_INTERVAL.max(Duration::from_millis(250)));
        system.refresh_processes_specifics(ProcessesToUpdate::All, true, kind);
        let cpus = std::thread::available_parallelism()
            .map(|n| n.get() as f64)
            .unwrap_or(1.0);
        let mut usage = Usage {
            procs: HashMap::new(),
            children: HashMap::new(),
            by_path: HashMap::new(),
            by_name: HashMap::new(),
            names: HashMap::new(),
        };
        for (pid, process) in system.processes() {
            // Threads show up as processes on Linux; count each once.
            if process.thread_kind().is_some() {
                continue;
            }
            let pid = pid.as_u32();
            let disk = process.disk_usage();
            let name = process.name().to_string_lossy().to_lowercase();
            usage.add(
                pid,
                Proc {
                    parent: process.parent().map(|p| p.as_u32()),
                    memory: process.memory(),
                    cpu_percent: f64::from(process.cpu_usage()) / cpus,
                    cpu_ms: process.accumulated_cpu_time(),
                    io_bytes: disk.total_read_bytes + disk.total_written_bytes,
                    started_at: process.start_time(),
                },
                process.exe().map(|e| e.to_string_lossy().to_string()),
                name,
            );
        }
        usage
    }

    fn add(&mut self, pid: u32, proc: Proc, exe: Option<String>, name: String) {
        if let Some(parent) = proc.parent {
            self.children.entry(parent).or_default().push(pid);
        }
        match exe {
            Some(exe) => self.by_path.entry(normalize(&exe)).or_default().push(pid),
            // Windows hides the path of elevated processes from others.
            None => self.by_name.entry(name.clone()).or_default().push(pid),
        }
        self.names.insert(pid, name);
        self.procs.insert(pid, proc);
    }

    /// The processes of [program] and everything they started.
    fn tree(&self, program: &str) -> Vec<u32> {
        let roots = self.by_path.get(&normalize(program)).cloned().or_else(|| {
            let name = Path::new(program)
                .file_name()
                .map(|n| n.to_string_lossy().to_lowercase())
                .unwrap_or_default();
            self.by_name.get(&name).cloned()
        });
        let mut seen = std::collections::HashSet::new();
        let mut stack = roots.unwrap_or_default();
        let mut out = Vec::new();
        while let Some(pid) = stack.pop() {
            if !seen.insert(pid) {
                continue;
            }
            out.push(pid);
            if let Some(kids) = self.children.get(&pid) {
                stack.extend(kids.iter().copied().filter(|k| !self.is_shell(*k)));
            }
        }
        out
    }

    /// Children that are whole other apps, such as what a launcher opens
    /// on request, would still be helpers; but shells and terminals the
    /// user opened from one are not the app's cost.
    fn is_shell(&self, pid: u32) -> bool {
        let name = self.names.get(&pid).map(String::as_str).unwrap_or_default();
        matches!(
            name.trim_end_matches(".exe"),
            "cmd" | "powershell" | "pwsh" | "bash" | "zsh" | "sh" | "fish" | "nu" | "conhost"
        )
    }

    fn of(&self, program: &str) -> Cost {
        self.of_started(program, |_| true)
    }

    /// Only processes for which [keep] says yes, with their helpers.
    fn of_started(&self, program: &str, keep: impl Fn(&Proc) -> bool) -> Cost {
        let mut cost = Cost::default();
        for pid in self.tree(program) {
            if let Some(p) = self.procs.get(&pid).filter(|p| keep(p)) {
                cost.add(p);
            }
        }
        cost
    }

    /// When the user's session began: its desktop shell's start, else boot.
    fn login_at(&self) -> u64 {
        let shells: &[&str] = if cfg!(windows) {
            &["sihost.exe", "explorer.exe"]
        } else if cfg!(target_os = "macos") {
            &["dock", "finder"]
        } else {
            &["gnome-shell", "plasmashell", "xfce4-session", "cinnamon"]
        };
        for shell in shells {
            let earliest = self
                .names
                .iter()
                .filter(|(_, n)| n.as_str() == *shell)
                .filter_map(|(pid, _)| self.procs.get(pid).map(|p| p.started_at))
                .filter(|&t| t > 0)
                .min();
            if let Some(t) = earliest {
                return t;
            }
        }
        System::boot_time()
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

    fn proc(parent: Option<u32>, cpu_ms: u64, started_at: u64) -> Proc {
        Proc {
            parent,
            memory: 10,
            cpu_percent: 1.0,
            cpu_ms,
            io_bytes: 100,
            started_at,
        }
    }

    #[test]
    fn helpers_count_with_their_launcher() {
        let mut u = Usage {
            procs: HashMap::new(),
            children: HashMap::new(),
            by_path: HashMap::new(),
            by_name: HashMap::new(),
            names: HashMap::new(),
        };
        u.add(1, proc(None, 1000, 100), Some("/opt/steam/steam".into()), "steam".into());
        u.add(2, proc(Some(1), 500, 101), Some("/opt/steam/webhelper".into()), "webhelper".into());
        u.add(3, proc(Some(2), 250, 400), Some("/opt/steam/webhelper".into()), "webhelper".into());
        u.add(4, proc(Some(1), 9999, 102), Some("/bin/bash".into()), "bash".into());
        u.add(5, proc(None, 7, 100), None, "hidden.exe".into());
        let all = u.of("/opt/steam/steam");
        assert_eq!(all.running, 3);
        assert_eq!(all.cpu_ms, 1750);
        assert_eq!(all.memory, 30);
        assert_eq!(all.started_at, 100);
        // Started at login only: the later helper is left out.
        let at_login = u.of_started("/opt/steam/steam", |p| p.started_at < 200);
        assert_eq!(at_login.cpu_ms, 1500);
        // A process without a visible path is found by its name.
        assert_eq!(u.of("/somewhere/hidden.exe").cpu_ms, 7);
        assert_eq!(u.of("/opt/other").running, 0);
    }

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
