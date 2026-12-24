//! launchd agents and daemons outside /System. Apps that use the newer
//! SMAppService keep their agents inside their bundle, and plain login items
//! live in a database only System Settings may change; the app links there.
//!
//! Switching uses `launchctl disable/enable`, which keeps the plist as it is.
//! System daemons need an administrator, so macOS asks for a password.

use std::collections::HashMap;
use std::fs;
use std::path::{Path, PathBuf};
use std::process::Command;

use plist::Value;

use super::{Found, StartupKind, StartupScope, StartupTrigger};

fn dirs() -> Vec<(PathBuf, StartupKind, StartupScope)> {
    let mut dirs = Vec::new();
    if let Some(home) = std::env::var_os("HOME") {
        dirs.push((
            PathBuf::from(home).join("Library/LaunchAgents"),
            StartupKind::LaunchAgent,
            StartupScope::CurrentUser,
        ));
    }
    dirs.push((
        PathBuf::from("/Library/LaunchAgents"),
        StartupKind::LaunchAgent,
        StartupScope::AllUsers,
    ));
    dirs.push((
        PathBuf::from("/Library/LaunchDaemons"),
        StartupKind::LaunchDaemon,
        StartupScope::System,
    ));
    dirs
}

fn uid() -> u32 {
    // SAFETY: getuid has no preconditions and cannot fail.
    unsafe { libc::getuid() }
}

fn domain(scope: StartupScope) -> String {
    match scope {
        StartupScope::System => "system".to_string(),
        _ => format!("gui/{}", uid()),
    }
}

/// launchd's own on/off overrides for a domain, by label.
fn overrides(domain: &str) -> HashMap<String, bool> {
    let Ok(out) = Command::new("/bin/launchctl")
        .args(["print-disabled", domain])
        .output()
    else {
        return HashMap::new();
    };
    parse_overrides(&String::from_utf8_lossy(&out.stdout))
}

/// Lines look like `"com.example.agent" => disabled` (older macOS: `=> true`).
fn parse_overrides(text: &str) -> HashMap<String, bool> {
    let mut map = HashMap::new();
    for line in text.lines() {
        let Some((label, state)) = line.trim().split_once("=>") else {
            continue;
        };
        let label = label.trim().trim_matches('"');
        let disabled = match state.trim() {
            "disabled" | "true" => true,
            "enabled" | "false" => false,
            _ => continue,
        };
        map.insert(label.to_string(), disabled);
    }
    map
}

pub(crate) fn list() -> Vec<Found> {
    let user = overrides(&domain(StartupScope::CurrentUser));
    let system = overrides(&domain(StartupScope::System));
    let mut found = Vec::new();
    for (dir, kind, scope) in dirs() {
        let Ok(entries) = fs::read_dir(&dir) else {
            continue;
        };
        let mut paths: Vec<PathBuf> = entries
            .flatten()
            .map(|e| e.path())
            .filter(|p| p.extension().is_some_and(|e| e == "plist"))
            .collect();
        paths.sort();
        for path in paths {
            let Some(job) = Job::read(&path) else {
                continue;
            };
            let disabled_here = if scope == StartupScope::System {
                &system
            } else {
                &user
            };
            let enabled = !disabled_here.get(&job.label).copied().unwrap_or(job.disabled);
            found.push(Found {
                key: job.label.clone(),
                name: display_name(&job),
                command: job.arguments.join(" "),
                publisher: job.program.as_deref().and_then(bundle_name),
                program: job.program,
                location: path.to_string_lossy().to_string(),
                kind,
                scope,
                trigger: job.trigger,
                enabled,
                can_toggle: safe_label(&job.label),
                needs_admin: scope == StartupScope::System,
            });
        }
    }
    found
}

struct Job {
    label: String,
    program: Option<String>,
    arguments: Vec<String>,
    disabled: bool,
    trigger: StartupTrigger,
}

impl Job {
    fn read(path: &Path) -> Option<Job> {
        let value = Value::from_file(path).ok()?;
        Self::from_value(&value, path)
    }

    fn from_value(value: &Value, path: &Path) -> Option<Job> {
        let dict = value.as_dictionary()?;
        let label = dict
            .get("Label")
            .and_then(Value::as_string)
            .map(str::to_string)
            .or_else(|| Some(path.file_stem()?.to_string_lossy().to_string()))?;
        let arguments: Vec<String> = dict
            .get("ProgramArguments")
            .and_then(Value::as_array)
            .map(|a| {
                a.iter()
                    .filter_map(Value::as_string)
                    .map(str::to_string)
                    .collect()
            })
            .unwrap_or_default();
        let program = dict
            .get("Program")
            .and_then(Value::as_string)
            .map(str::to_string)
            .or_else(|| arguments.first().cloned());
        let arguments = if arguments.is_empty() {
            program.iter().cloned().collect()
        } else {
            arguments
        };
        let flag = |k: &str| dict.get(k).and_then(Value::as_boolean).unwrap_or(false);
        // KeepAlive may be a dictionary of conditions; it still starts it.
        let keep_alive = match dict.get("KeepAlive") {
            Some(Value::Boolean(b)) => *b,
            Some(Value::Dictionary(_)) => true,
            _ => false,
        };
        let trigger = if flag("RunAtLoad") || keep_alive {
            StartupTrigger::Login
        } else if dict.contains_key("StartInterval") || dict.contains_key("StartCalendarInterval")
        {
            StartupTrigger::Periodic
        } else {
            StartupTrigger::OnDemand
        };
        Some(Job {
            label,
            program,
            arguments,
            disabled: flag("Disabled"),
            trigger,
        })
    }
}

/// The app a helper belongs to: `/Applications/Foo.app/...` gives "Foo".
fn bundle_name(program: &str) -> Option<String> {
    let before = program.split(".app/").next()?;
    if before.len() == program.len() {
        return None;
    }
    before.rsplit('/').next().map(str::to_string)
}

/// A readable name: the owning app, else the program, else the label.
fn display_name(job: &Job) -> String {
    let program = job.program.as_deref().unwrap_or_default();
    if let Some(app) = bundle_name(program) {
        let file = Path::new(program)
            .file_name()
            .map(|f| f.to_string_lossy().to_string())
            .unwrap_or_default();
        return if file.is_empty() || file == app {
            app
        } else {
            format!("{app} ({file})")
        };
    }
    job.label.clone()
}

/// Labels go to launchctl and, for daemons, a shell run as administrator.
fn safe_label(label: &str) -> bool {
    !label.is_empty()
        && label
            .chars()
            .all(|c| c.is_ascii_alphanumeric() || matches!(c, '.' | '-' | '_'))
}

pub(crate) fn set_enabled(found: &Found, enabled: bool) -> anyhow::Result<()> {
    if !safe_label(&found.key) {
        anyhow::bail!("This label can not be switched safely");
    }
    let verb = if enabled { "enable" } else { "disable" };
    let target = format!("{}/{}", domain(found.scope), found.key);
    let output = if found.needs_admin {
        let script = format!(
            "do shell script \"/bin/launchctl {verb} {target}\" with administrator privileges"
        );
        Command::new("/usr/bin/osascript")
            .args(["-e", &script])
            .output()?
    } else {
        Command::new("/bin/launchctl")
            .args([verb, &target])
            .output()?
    };
    if !output.status.success() {
        let err = String::from_utf8_lossy(&output.stderr);
        if err.contains("-128") {
            anyhow::bail!("Cancelled");
        }
        anyhow::bail!("launchctl {verb} failed: {}", err.trim());
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn reads_overrides_old_and_new() {
        let map = parse_overrides(
            "disabled services = {\n\t\"com.a\" => disabled\n\t\"com.b\" => enabled\n\t\"com.c\" => true\n}\n",
        );
        assert_eq!(map.get("com.a"), Some(&true));
        assert_eq!(map.get("com.b"), Some(&false));
        assert_eq!(map.get("com.c"), Some(&true));
    }

    #[test]
    fn names_helpers_after_their_app() {
        assert_eq!(
            bundle_name("/Applications/Docker.app/Contents/MacOS/com.docker.helper"),
            Some("Docker".into())
        );
        assert_eq!(bundle_name("/usr/local/bin/thing"), None);
        assert!(safe_label("com.google.keystone.agent"));
        assert!(!safe_label("a\"; rm -rf ~"));
    }

    #[test]
    fn reads_a_job() {
        let mut dict = plist::Dictionary::new();
        dict.insert("Label".into(), "com.x.agent".into());
        dict.insert(
            "ProgramArguments".into(),
            Value::Array(vec!["/opt/x/agent".into(), "--quiet".into()]),
        );
        dict.insert("StartInterval".into(), 3600.into());
        let job = Job::from_value(&Value::Dictionary(dict), Path::new("x.plist")).unwrap();
        assert_eq!(job.program.as_deref(), Some("/opt/x/agent"));
        assert_eq!(job.arguments.join(" "), "/opt/x/agent --quiet");
        assert_eq!(job.trigger, StartupTrigger::Periodic);
        assert!(!job.disabled);
    }
}
