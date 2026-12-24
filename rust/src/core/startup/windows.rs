//! What Task Manager's Startup tab shows: the Run keys and Startup folders.
//!
//! Like Task Manager, switching writes a marker under
//! `Explorer\StartupApproved` and leaves the entry itself alone. Entries for
//! all users keep that marker in HKEY_LOCAL_MACHINE, which needs an
//! administrator: Windows asks for confirmation then.

use std::ffi::c_void;
use std::os::windows::ffi::OsStrExt;
use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

use windows::core::{Interface, PCWSTR};
use windows::Win32::Foundation::CloseHandle;
use windows::Win32::Storage::FileSystem::{
    GetFileVersionInfoSizeW, GetFileVersionInfoW, VerQueryValueW,
};
use windows::Win32::System::Com::{
    CoCreateInstance, CoInitializeEx, IPersistFile, CLSCTX_INPROC_SERVER,
    COINIT_APARTMENTTHREADED, STGM_READ,
};
use windows::Win32::System::Threading::{GetExitCodeProcess, WaitForSingleObject, INFINITE};
use windows::Win32::UI::Shell::{
    IShellLinkW, ShellExecuteExW, ShellLink, SEE_MASK_NOCLOSEPROCESS, SHELLEXECUTEINFOW,
};
use windows::Win32::UI::WindowsAndMessaging::SW_HIDE;
use winreg::enums::{
    RegType, HKEY_CURRENT_USER, HKEY_LOCAL_MACHINE, KEY_READ, KEY_SET_VALUE, KEY_WOW64_64KEY,
};
use winreg::{RegKey, RegValue, HKEY};

use super::{Found, StartupKind, StartupScope, StartupTrigger};

const APPROVED: &str = r"Software\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved";

struct Source {
    hive: HKEY,
    /// Registry key with the entries, or None for a Startup folder.
    key: Option<&'static str>,
    folder: Option<PathBuf>,
    /// Subkey of StartupApproved, in the same hive.
    approved: &'static str,
    scope: StartupScope,
}

fn sources() -> Vec<Source> {
    let env = |k: &str| std::env::var_os(k).map(PathBuf::from);
    let mut list = vec![
        Source {
            hive: HKEY_CURRENT_USER,
            key: Some(r"Software\Microsoft\Windows\CurrentVersion\Run"),
            folder: None,
            approved: "Run",
            scope: StartupScope::CurrentUser,
        },
        Source {
            hive: HKEY_LOCAL_MACHINE,
            key: Some(r"Software\Microsoft\Windows\CurrentVersion\Run"),
            folder: None,
            approved: "Run",
            scope: StartupScope::AllUsers,
        },
        Source {
            hive: HKEY_LOCAL_MACHINE,
            key: Some(r"Software\WOW6432Node\Microsoft\Windows\CurrentVersion\Run"),
            folder: None,
            approved: "Run32",
            scope: StartupScope::AllUsers,
        },
    ];
    if let Some(appdata) = env("APPDATA") {
        list.push(Source {
            hive: HKEY_CURRENT_USER,
            key: None,
            folder: Some(appdata.join(r"Microsoft\Windows\Start Menu\Programs\Startup")),
            approved: "StartupFolder",
            scope: StartupScope::CurrentUser,
        });
    }
    if let Some(data) = env("ProgramData") {
        list.push(Source {
            hive: HKEY_LOCAL_MACHINE,
            key: None,
            folder: Some(data.join(r"Microsoft\Windows\Start Menu\Programs\StartUp")),
            approved: "StartupFolder",
            scope: StartupScope::AllUsers,
        });
    }
    list
}

fn hive_name(hive: HKEY) -> &'static str {
    if hive == HKEY_CURRENT_USER {
        "HKEY_CURRENT_USER"
    } else {
        "HKEY_LOCAL_MACHINE"
    }
}

/// The key of the entry is `<approved subkey>\<value name>`, which is
/// enough to find its marker again.
fn split_key(key: &str) -> (&str, &str) {
    key.split_once('\\').unwrap_or(("", key))
}

pub(crate) fn list() -> Vec<Found> {
    // Shortcut targets need COM; already initialised is fine too.
    // SAFETY: called once per thread before any COM use below.
    let _ = unsafe { CoInitializeEx(None, COINIT_APARTMENTTHREADED) };
    let mut found = Vec::new();
    for source in sources() {
        let approved = RegKey::predef(source.hive)
            .open_subkey_with_flags(format!(r"{APPROVED}\{}", source.approved), KEY_READ)
            .ok();
        let enabled = |name: &str| {
            approved
                .as_ref()
                .and_then(|k| k.get_raw_value(name).ok())
                .map(|v| is_enabled(&v.bytes))
                .unwrap_or(true)
        };
        let needs_admin = source.scope != StartupScope::CurrentUser;
        if let Some(path) = source.key {
            let Ok(key) = RegKey::predef(source.hive)
                .open_subkey_with_flags(path, KEY_READ | KEY_WOW64_64KEY)
            else {
                continue;
            };
            for (name, value) in key.enum_values().flatten() {
                if !matches!(value.vtype, RegType::REG_SZ | RegType::REG_EXPAND_SZ) {
                    continue;
                }
                let command = reg_string(&value.bytes);
                if command.trim().is_empty() {
                    continue;
                }
                let program = program_of(&command);
                found.push(Found {
                    key: format!(r"{}\{name}", source.approved),
                    publisher: program.as_deref().and_then(company_name),
                    name: name.clone(),
                    command,
                    program,
                    location: format!(r"{}\{path}", hive_name(source.hive)),
                    kind: StartupKind::Registry,
                    scope: source.scope,
                    trigger: StartupTrigger::Login,
                    enabled: enabled(&name),
                    can_toggle: true,
                    needs_admin,
                });
            }
        }
        if let Some(folder) = &source.folder {
            let Ok(entries) = std::fs::read_dir(folder) else {
                continue;
            };
            for entry in entries.flatten() {
                let path = entry.path();
                let file = entry.file_name().to_string_lossy().to_string();
                if file.eq_ignore_ascii_case("desktop.ini") || path.is_dir() {
                    continue;
                }
                let is_link = path
                    .extension()
                    .is_some_and(|e| e.eq_ignore_ascii_case("lnk"));
                let (program, args) = if is_link {
                    shortcut_target(&path).unwrap_or((None, String::new()))
                } else {
                    (Some(path.to_string_lossy().to_string()), String::new())
                };
                let command = match &program {
                    Some(p) if args.is_empty() => format!("\"{p}\""),
                    Some(p) => format!("\"{p}\" {args}"),
                    None => path.to_string_lossy().to_string(),
                };
                let name = path
                    .file_stem()
                    .map(|s| s.to_string_lossy().to_string())
                    .unwrap_or(file.clone());
                found.push(Found {
                    key: format!(r"{}\{file}", source.approved),
                    publisher: program.as_deref().and_then(company_name),
                    name,
                    command,
                    program,
                    location: path.to_string_lossy().to_string(),
                    kind: StartupKind::StartupFolder,
                    scope: source.scope,
                    trigger: StartupTrigger::Login,
                    enabled: enabled(&file),
                    can_toggle: true,
                    needs_admin,
                });
            }
        }
    }
    found
}

/// StartupApproved values: 12 bytes, the first odd when switched off.
fn is_enabled(bytes: &[u8]) -> bool {
    bytes.first().is_none_or(|b| b & 1 == 0)
}

fn marker(enabled: bool) -> Vec<u8> {
    let mut bytes = vec![0u8; 12];
    if enabled {
        bytes[0] = 2;
    } else {
        bytes[0] = 3;
        // When it was switched off, as a FILETIME, like Task Manager.
        let since_1601 = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map(|d| (d.as_secs() + 11_644_473_600) * 10_000_000 + d.subsec_nanos() as u64 / 100)
            .unwrap_or(0);
        bytes[4..].copy_from_slice(&since_1601.to_le_bytes());
    }
    bytes
}

fn reg_string(bytes: &[u8]) -> String {
    let wide: Vec<u16> = bytes
        .as_chunks::<2>()
        .0
        .iter()
        .map(|&c| u16::from_le_bytes(c))
        .take_while(|&c| c != 0)
        .collect();
    String::from_utf16_lossy(&wide)
}

/// Expands `%VAR%` with the current environment, leaving unknown ones.
fn expand(text: &str) -> String {
    let mut out = String::new();
    let mut rest = text;
    while let Some(start) = rest.find('%') {
        out.push_str(&rest[..start]);
        let after = &rest[start + 1..];
        match after.find('%') {
            Some(end) => {
                let name = &after[..end];
                match std::env::var(name) {
                    Ok(v) if !name.is_empty() => out.push_str(&v),
                    _ => {
                        out.push('%');
                        out.push_str(name);
                        out.push('%');
                    }
                }
                rest = &after[end + 1..];
            }
            None => {
                out.push_str(&rest[start..]);
                rest = "";
            }
        }
    }
    out.push_str(rest);
    out
}

/// The program a command line starts. Unquoted paths with spaces are
/// common in Run keys, so try longer prefixes until one is a file.
pub(crate) fn program_of(command: &str) -> Option<String> {
    let command = expand(command.trim());
    if let Some(rest) = command.strip_prefix('"') {
        return rest.split('"').next().map(str::to_string);
    }
    let words: Vec<&str> = command.split(' ').collect();
    for n in 1..=words.len() {
        let candidate = words[..n].join(" ");
        let path = Path::new(&candidate);
        if path.is_file() {
            return Some(candidate);
        }
        let with_exe = format!("{candidate}.exe");
        if !candidate.to_lowercase().ends_with(".exe") && Path::new(&with_exe).is_file() {
            return Some(with_exe);
        }
        if candidate.to_lowercase().ends_with(".exe") {
            return Some(candidate);
        }
    }
    words.first().map(|w| w.to_string())
}

fn wide(s: &str) -> Vec<u16> {
    std::ffi::OsStr::new(s)
        .encode_wide()
        .chain(std::iter::once(0))
        .collect()
}

/// Where a .lnk shortcut points, and its arguments.
fn shortcut_target(path: &Path) -> Option<(Option<String>, String)> {
    // SAFETY: plain COM calls on a freshly created object; buffers are sized.
    unsafe {
        let link: IShellLinkW = CoCreateInstance(&ShellLink, None, CLSCTX_INPROC_SERVER).ok()?;
        let file: IPersistFile = link.cast().ok()?;
        let p = wide(&path.to_string_lossy());
        file.Load(PCWSTR(p.as_ptr()), STGM_READ).ok()?;
        let mut target = [0u16; 1024];
        link.GetPath(&mut target, std::ptr::null_mut(), 0).ok()?;
        let mut args = [0u16; 2048];
        let _ = link.GetArguments(&mut args);
        let s = |b: &[u16]| {
            let end = b.iter().position(|&c| c == 0).unwrap_or(b.len());
            String::from_utf16_lossy(&b[..end])
        };
        let target = s(&target);
        Some(((!target.is_empty()).then_some(target), s(&args)))
    }
}

/// The CompanyName in a program's version resource.
fn company_name(program: &str) -> Option<String> {
    let path = wide(program);
    // SAFETY: the buffer is as large as Windows asked for, and pointers
    // returned by VerQueryValueW point into it while it lives.
    unsafe {
        let size = GetFileVersionInfoSizeW(PCWSTR(path.as_ptr()), None);
        if size == 0 {
            return None;
        }
        let mut data = vec![0u8; size as usize];
        GetFileVersionInfoW(
            PCWSTR(path.as_ptr()),
            None,
            size,
            data.as_mut_ptr() as *mut c_void,
        )
        .ok()?;
        let block = data.as_ptr() as *const c_void;
        let mut ptr: *mut c_void = std::ptr::null_mut();
        let mut len = 0u32;
        let translation = wide(r"\VarFileInfo\Translation");
        let mut langs = Vec::new();
        if VerQueryValueW(block, PCWSTR(translation.as_ptr()), &mut ptr, &mut len).as_bool()
            && len >= 4
        {
            let pairs = std::slice::from_raw_parts(ptr as *const u16, (len / 2) as usize);
            for pair in pairs.as_chunks::<2>().0 {
                langs.push(format!("{:04x}{:04x}", pair[0], pair[1]));
            }
        }
        // Common fallbacks: US English with Unicode, and neutral.
        langs.extend(["040904b0".to_string(), "000004b0".to_string()]);
        for lang in langs {
            let query = wide(&format!(r"\StringFileInfo\{lang}\CompanyName"));
            if VerQueryValueW(block, PCWSTR(query.as_ptr()), &mut ptr, &mut len).as_bool()
                && len > 1
            {
                let chars = std::slice::from_raw_parts(ptr as *const u16, len as usize);
                let end = chars.iter().position(|&c| c == 0).unwrap_or(chars.len());
                let name = String::from_utf16_lossy(&chars[..end]).trim().to_string();
                if !name.is_empty() {
                    return Some(name);
                }
            }
        }
        None
    }
}

pub(crate) fn set_enabled(found: &Found, enabled: bool) -> anyhow::Result<()> {
    let (approved, name) = split_key(&found.key);
    let hive = if found.scope == StartupScope::CurrentUser {
        HKEY_CURRENT_USER
    } else {
        HKEY_LOCAL_MACHINE
    };
    let bytes = marker(enabled);
    let path = format!(r"{APPROVED}\{approved}");
    let direct = RegKey::predef(hive)
        .create_subkey_with_flags(&path, KEY_SET_VALUE)
        .and_then(|(key, _)| {
            key.set_raw_value(
                name,
                &RegValue {
                    bytes: bytes.clone(),
                    vtype: RegType::REG_BINARY,
                },
            )
        });
    match direct {
        Ok(()) => Ok(()),
        Err(e) if e.kind() == std::io::ErrorKind::PermissionDenied && found.needs_admin => {
            set_elevated(&format!(r"HKLM\{path}"), name, &bytes)
        }
        Err(e) => Err(e.into()),
    }
}

/// Runs reg.exe as administrator, which shows Windows' confirmation.
fn set_elevated(key: &str, name: &str, bytes: &[u8]) -> anyhow::Result<()> {
    // Quotes and a trailing backslash would break reg.exe's quoting.
    if name.contains('"') || name.ends_with('\\') {
        anyhow::bail!("This entry's name can not be passed to Windows safely");
    }
    let hex: String = bytes.iter().map(|b| format!("{b:02x}")).collect();
    let params = format!("add \"{key}\" /v \"{name}\" /t REG_BINARY /d {hex} /f");
    let verb = wide("runas");
    let file = wide("reg.exe");
    let params = wide(&params);
    let mut info = SHELLEXECUTEINFOW {
        cbSize: std::mem::size_of::<SHELLEXECUTEINFOW>() as u32,
        fMask: SEE_MASK_NOCLOSEPROCESS,
        lpVerb: PCWSTR(verb.as_ptr()),
        lpFile: PCWSTR(file.as_ptr()),
        lpParameters: PCWSTR(params.as_ptr()),
        nShow: SW_HIDE.0,
        ..Default::default()
    };
    // SAFETY: the strings outlive the call; the process handle is closed.
    unsafe {
        if ShellExecuteExW(&mut info).is_err() {
            anyhow::bail!("Cancelled");
        }
        if info.hProcess.is_invalid() {
            anyhow::bail!("Windows did not start the change");
        }
        WaitForSingleObject(info.hProcess, INFINITE);
        let mut code = 1u32;
        let _ = GetExitCodeProcess(info.hProcess, &mut code);
        let _ = CloseHandle(info.hProcess);
        if code != 0 {
            anyhow::bail!("Windows refused the change (reg.exe exit code {code})");
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn markers_round_trip() {
        assert!(is_enabled(&marker(true)));
        assert!(!is_enabled(&marker(false)));
        assert!(is_enabled(&[6, 0, 0, 0]));
        assert!(!is_enabled(&[7, 0, 0, 0]));
        assert!(is_enabled(&[]));
    }

    #[test]
    fn finds_programs_in_commands() {
        assert_eq!(
            program_of(r#""C:\Program Files\App\app.exe" --min"#).as_deref(),
            Some(r"C:\Program Files\App\app.exe")
        );
        assert_eq!(
            program_of(r"C:\Tools\x.exe /background").as_deref(),
            Some(r"C:\Tools\x.exe")
        );
        std::env::set_var("SPACEMAN_TEST_DIR", r"C:\T");
        assert_eq!(expand(r"%SPACEMAN_TEST_DIR%\a %NOPE_X% 50%"), r"C:\T\a %NOPE_X% 50%");
    }
}
