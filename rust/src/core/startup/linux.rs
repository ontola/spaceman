//! XDG autostart: `.desktop` files in ~/.config/autostart (this user) and
//! /etc/xdg/autostart (everyone). A user file with the same name overrides
//! the system one, which is also how a system entry is switched off.

use std::fs;
use std::path::{Path, PathBuf};

use super::{Found, StartupKind, StartupScope, StartupTrigger};

fn user_dir() -> Option<PathBuf> {
    std::env::var_os("XDG_CONFIG_HOME")
        .map(PathBuf::from)
        .filter(|p| p.is_absolute())
        .or_else(|| std::env::var_os("HOME").map(|h| PathBuf::from(h).join(".config")))
        .map(|c| c.join("autostart"))
}

fn system_dirs() -> Vec<PathBuf> {
    let dirs = std::env::var("XDG_CONFIG_DIRS").unwrap_or_default();
    let mut out: Vec<PathBuf> = dirs
        .split(':')
        .filter(|d| d.starts_with('/'))
        .map(|d| Path::new(d).join("autostart"))
        .collect();
    if out.is_empty() {
        out.push(PathBuf::from("/etc/xdg/autostart"));
    }
    out
}

pub(crate) fn list() -> Vec<Found> {
    list_in(user_dir().as_deref(), &system_dirs())
}

pub(crate) fn list_in(user: Option<&Path>, system: &[PathBuf]) -> Vec<Found> {
    let mut found = Vec::new();
    let mut seen = std::collections::HashSet::new();
    let mut dirs: Vec<(&Path, StartupScope)> = Vec::new();
    if let Some(u) = user {
        dirs.push((u, StartupScope::CurrentUser));
    }
    for s in system {
        dirs.push((s, StartupScope::AllUsers));
    }
    for (dir, scope) in dirs {
        let Ok(entries) = fs::read_dir(dir) else {
            continue;
        };
        let mut paths: Vec<PathBuf> = entries
            .flatten()
            .map(|e| e.path())
            .filter(|p| p.extension().is_some_and(|e| e == "desktop"))
            .collect();
        paths.sort();
        for path in paths {
            let file = path.file_name().unwrap().to_string_lossy().to_string();
            // The first directory wins: the user's copy overrides.
            if !seen.insert(file.clone()) {
                continue;
            }
            let Ok(text) = fs::read_to_string(&path) else {
                continue;
            };
            let entry = Entry::parse(&text);
            let exec = entry.get("Exec").unwrap_or_default().to_string();
            // An override that only hides a system entry: show the system
            // one, switched off.
            let (scope, location) = if scope == StartupScope::CurrentUser
                && exec.is_empty()
                && system.iter().any(|s| s.join(&file).exists())
            {
                let system_path = system.iter().map(|s| s.join(&file)).find(|p| p.exists());
                let sys_text = system_path
                    .as_ref()
                    .and_then(|p| fs::read_to_string(p).ok())
                    .unwrap_or_default();
                let sys = Entry::parse(&sys_text);
                found.push(found_from(
                    &sys,
                    &file,
                    StartupScope::AllUsers,
                    system_path.unwrap(),
                    entry.enabled(),
                ));
                continue;
            } else {
                (scope, path.clone())
            };
            let enabled = entry.enabled();
            found.push(found_from(&entry, &file, scope, location, enabled));
        }
    }
    found
}

fn found_from(
    entry: &Entry,
    file: &str,
    scope: StartupScope,
    location: PathBuf,
    enabled: bool,
) -> Found {
    let exec = entry.get("Exec").unwrap_or_default().to_string();
    let name = entry
        .get("Name")
        .map(str::to_string)
        .unwrap_or_else(|| file.trim_end_matches(".desktop").to_string());
    Found {
        key: file.to_string(),
        name,
        program: program(&exec),
        command: exec,
        location: location.to_string_lossy().to_string(),
        kind: StartupKind::Autostart,
        scope,
        trigger: StartupTrigger::Login,
        publisher: None,
        enabled,
        can_toggle: true,
        needs_admin: false,
    }
}

/// The program an Exec line starts, found on PATH when it is a bare name.
fn program(exec: &str) -> Option<String> {
    let first = if let Some(rest) = exec.strip_prefix('"') {
        rest.split('"').next()?
    } else {
        exec.split_whitespace().next()?
    };
    // `env FOO=1 prog` and `sh -c` hide the real program; keep what we see.
    if first.is_empty() {
        return None;
    }
    if first.starts_with('/') {
        return Some(first.to_string());
    }
    let path = std::env::var_os("PATH")?;
    std::env::split_paths(&path)
        .map(|d| d.join(first))
        .find(|p| p.is_file())
        .map(|p| p.to_string_lossy().to_string())
        .or_else(|| Some(first.to_string()))
}

struct Entry {
    keys: Vec<(String, String)>,
}

impl Entry {
    fn parse(text: &str) -> Self {
        let mut keys = Vec::new();
        let mut in_entry = false;
        for line in text.lines() {
            let line = line.trim();
            if line.starts_with('[') {
                in_entry = line == "[Desktop Entry]";
                continue;
            }
            if !in_entry {
                continue;
            }
            if let Some((k, v)) = line.split_once('=') {
                keys.push((k.trim().to_string(), v.trim().to_string()));
            }
        }
        Entry { keys }
    }

    fn get(&self, key: &str) -> Option<&str> {
        self.keys
            .iter()
            .find(|(k, _)| k == key)
            .map(|(_, v)| v.as_str())
    }

    fn enabled(&self) -> bool {
        self.get("Hidden") != Some("true")
            && self.get("X-GNOME-Autostart-enabled") != Some("false")
    }
}

pub(crate) fn set_enabled(found: &Found, enabled: bool) -> anyhow::Result<()> {
    let user = user_dir().ok_or_else(|| anyhow::anyhow!("No home folder"))?;
    set_enabled_in(&user, found, enabled)
}

pub(crate) fn set_enabled_in(user: &Path, found: &Found, enabled: bool) -> anyhow::Result<()> {
    let source = Path::new(&found.location);
    let target = user.join(&found.key);
    // A system entry gets a copy in the user's folder, which then wins.
    // A user file that only hides a system entry is rebuilt from it.
    let own = fs::read_to_string(&target)
        .ok()
        .filter(|t| Entry::parse(t).get("Exec").is_some());
    let text = match own {
        Some(t) => t,
        None => fs::read_to_string(source)?,
    };
    let value = if enabled { "false" } else { "true" };
    let mut out = String::new();
    let mut in_entry = false;
    let mut wrote = false;
    for line in text.lines() {
        let trimmed = line.trim();
        if trimmed.starts_with('[') {
            if in_entry && !wrote {
                out.push_str(&format!("Hidden={value}\n"));
                wrote = true;
            }
            in_entry = trimmed == "[Desktop Entry]";
        } else if in_entry {
            let key = trimmed.split_once('=').map(|(k, _)| k.trim());
            if key == Some("Hidden") {
                if !wrote {
                    out.push_str(&format!("Hidden={value}\n"));
                    wrote = true;
                }
                continue;
            }
            if key == Some("X-GNOME-Autostart-enabled") {
                out.push_str(&format!("X-GNOME-Autostart-enabled={enabled}\n"));
                continue;
            }
        }
        out.push_str(line);
        out.push('\n');
    }
    if !wrote {
        out.push_str(&format!("Hidden={value}\n"));
    }
    fs::create_dir_all(user)?;
    fs::write(&target, out)?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn write(dir: &Path, name: &str, text: &str) {
        fs::create_dir_all(dir).unwrap();
        fs::write(dir.join(name), text).unwrap();
    }

    #[test]
    fn lists_and_switches_user_and_system_entries() {
        let root = tempfile::tempdir().unwrap();
        let user = root.path().join("user");
        let system = root.path().join("system");
        write(
            &user,
            "chat.desktop",
            "[Desktop Entry]\nName=Chat\nExec=/opt/chat/chat --hidden\n",
        );
        write(
            &system,
            "agent.desktop",
            "[Desktop Entry]\nName=Agent\nExec=\"/usr/lib/agent\" -x\n[Other]\nHidden=true\n",
        );
        let list = |u: &Path| list_in(Some(u), std::slice::from_ref(&system));

        let items = list(&user);
        assert_eq!(items.len(), 2);
        let agent = items.iter().find(|f| f.name == "Agent").unwrap();
        assert!(agent.enabled);
        assert_eq!(agent.scope, StartupScope::AllUsers);
        assert_eq!(agent.program.as_deref(), Some("/usr/lib/agent"));

        // Switching a system entry off writes a user copy and leaves the
        // system file alone.
        set_enabled_in(&user, agent, false).unwrap();
        let items = list(&user);
        let agent = items.iter().find(|f| f.name == "Agent").unwrap();
        assert!(!agent.enabled);
        assert!(fs::read_to_string(system.join("agent.desktop"))
            .unwrap()
            .contains("Exec="));
        set_enabled_in(&user, agent, true).unwrap();
        let items = list(&user);
        assert!(items.iter().find(|f| f.name == "Agent").unwrap().enabled);

        let chat = items.iter().find(|f| f.name == "Chat").unwrap();
        assert_eq!(chat.scope, StartupScope::CurrentUser);
        set_enabled_in(&user, chat, false).unwrap();
        let text = fs::read_to_string(user.join("chat.desktop")).unwrap();
        assert!(text.contains("Hidden=true"));
        assert!(text.contains("Exec=/opt/chat/chat --hidden"));
        assert!(!list(&user).iter().find(|f| f.name == "Chat").unwrap().enabled);
    }

    #[test]
    fn hidden_only_override_shows_the_system_entry_off() {
        let root = tempfile::tempdir().unwrap();
        let user = root.path().join("user");
        let system = root.path().join("system");
        write(&system, "a.desktop", "[Desktop Entry]\nName=A\nExec=/bin/a\n");
        write(&user, "a.desktop", "[Desktop Entry]\nHidden=true\n");
        let items = list_in(Some(&user), std::slice::from_ref(&system));
        assert_eq!(items.len(), 1);
        assert_eq!(items[0].name, "A");
        assert!(!items[0].enabled);
        set_enabled_in(&user, &items[0], true).unwrap();
        let items = list_in(Some(&user), &[root.path().join("system")]);
        assert!(items[0].enabled);
        assert_eq!(items[0].program.as_deref(), Some("/bin/a"));
    }
}
