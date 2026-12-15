//! A PID may have been recycled while a process menu or archived sample was open.
use super::ProcessCounters;
use anyhow::{ensure, Result};

fn selectable(pid: u32) -> bool {
    pid > 1 && pid != std::process::id() && (!cfg!(windows) || pid > 4)
}

pub(super) fn instance_id(pid: u32, counters: &ProcessCounters) -> Option<String> {
    if !selectable(pid) || counters.started_at <= 0 {
        return None;
    }
    #[cfg(windows)]
    return (counters.session_id != 0).then(|| windows_id(pid, counters.birth));
    #[cfg(target_os = "linux")]
    return linux::identity(pid)
        .filter(|(_, start)| *start == counters.started_at)
        .map(|(id, _)| id);
    #[cfg(target_os = "macos")]
    return macos::identity(pid)
        .filter(|(_, start)| *start == counters.started_at)
        .map(|(id, _)| id);
    #[cfg(not(any(windows, target_os = "linux", target_os = "macos")))]
    None
}

pub(crate) fn end_process(pid: u32, instance_id: &str) -> Result<()> {
    ensure!(selectable(pid), "SpaceMan cannot end this process.");
    ensure!(
        !instance_id.is_empty(),
        "This process has no verified identity."
    );
    #[cfg(windows)]
    return end_windows(pid, instance_id);
    #[cfg(target_os = "linux")]
    return linux::end(pid, instance_id);
    #[cfg(target_os = "macos")]
    return macos::end(pid, instance_id);
    #[cfg(not(any(windows, target_os = "linux", target_os = "macos")))]
    anyhow::bail!("Ending processes is unavailable on this platform.")
}

#[cfg(windows)]
fn windows_id(pid: u32, birth: u64) -> String {
    format!("win:{pid}:{birth}")
}

#[cfg(windows)]
fn end_windows(pid: u32, expected: &str) -> Result<()> {
    use ::windows::core::{Owned, BOOL};
    use ::windows::Win32::Foundation::{FILETIME, HANDLE, LUID};
    use ::windows::Win32::System::RemoteDesktop::ProcessIdToSessionId;
    use ::windows::Win32::System::Threading::{
        GetCurrentProcess, GetProcessTimes, IsProcessCritical, OpenProcess, TerminateProcess,
        PROCESS_QUERY_LIMITED_INFORMATION, PROCESS_TERMINATE,
    };
    use anyhow::Context;

    // A desktop session also includes OS-owned processes. Compare the logon
    // identity using the same handles used for validation and termination.
    fn logon_id(process: HANDLE) -> Result<LUID> {
        use ::windows::Win32::Security::{
            GetTokenInformation, TokenStatistics, TOKEN_QUERY, TOKEN_STATISTICS,
        };
        use ::windows::Win32::System::Threading::OpenProcessToken;

        let mut token = HANDLE::default();
        let mut stats = TOKEN_STATISTICS::default();
        let mut size = 0;
        unsafe {
            OpenProcessToken(process, TOKEN_QUERY, &mut token)?;
            let token = Owned::new(token);
            GetTokenInformation(
                *token,
                TokenStatistics,
                Some(std::ptr::from_mut(&mut stats).cast()),
                size_of::<TOKEN_STATISTICS>() as u32,
                &mut size,
            )?;
        }
        Ok(stats.AuthenticationId)
    }

    // Keep a single handle from validation through termination, including on PID reuse.
    let process = unsafe {
        Owned::new(
            OpenProcess(
                PROCESS_QUERY_LIMITED_INFORMATION | PROCESS_TERMINATE,
                false,
                pid,
            )
            .context("The process has exited or Windows denied access.")?,
        )
    };
    let mut created = FILETIME::default();
    let mut exited = FILETIME::default();
    let mut kernel = FILETIME::default();
    let mut user = FILETIME::default();
    unsafe { GetProcessTimes(*process, &mut created, &mut exited, &mut kernel, &mut user) }
        .context("Windows could not verify the process start time.")?;
    let birth = (u64::from(created.dwHighDateTime) << 32) | u64::from(created.dwLowDateTime);
    ensure!(
        birth > 0 && expected == windows_id(pid, birth),
        "The selected process is no longer running."
    );
    let mut session = 0;
    let mut current = 0;
    let mut critical = BOOL::default();
    unsafe {
        ProcessIdToSessionId(pid, &mut session)?;
        ProcessIdToSessionId(std::process::id(), &mut current)?;
        IsProcessCritical(*process, &mut critical)?;
    }
    ensure!(
        session != 0
            && session == current
            && !critical.as_bool()
            && logon_id(*process)? == logon_id(unsafe { GetCurrentProcess() })?,
        "SpaceMan can only end non-critical processes from your own sign-in session."
    );
    unsafe { TerminateProcess(*process, 1) }.context("Windows could not end the process.")
}

#[cfg(target_os = "linux")]
mod linux {
    use anyhow::{ensure, Context, Result};
    use std::fs;
    use std::os::fd::{AsRawFd, FromRawFd, OwnedFd};
    use std::os::unix::fs::MetadataExt;
    use std::sync::OnceLock;

    pub(super) fn identity(pid: u32) -> Option<(String, i64)> {
        let path = format!("/proc/{pid}/stat");
        let uid = fs::metadata(&path).ok()?.uid();
        if uid == 0 || uid != unsafe { libc::geteuid() } {
            return None;
        }
        // The command field may contain arbitrary bytes, spaces and closing parentheses.
        // Field 3 starts after the last ')', and starttime is field 22.
        let stat = fs::read(path).ok()?;
        let fields = &stat[stat.iter().rposition(|c| *c == b')')? + 1..];
        let ticks: u64 = std::str::from_utf8(fields)
            .ok()?
            .split_ascii_whitespace()
            .nth(19)?
            .parse()
            .ok()?;
        static CLOCK: OnceLock<(u64, u64)> = OnceLock::new();
        let &(boot, hz) = CLOCK.get_or_init(|| {
            (
                sysinfo::System::boot_time(),
                unsafe { libc::sysconf(libc::_SC_CLK_TCK) } as u64,
            )
        });
        if ticks == 0 || boot == 0 || hz == 0 || hz > i64::MAX as u64 {
            return None;
        }
        Some((
            format!("linux:{pid}:{boot}:{ticks}"),
            (boot + ticks / hz) as i64,
        ))
    }

    pub(super) fn end(pid: u32, expected: &str) -> Result<()> {
        // Acquire the pidfd before reading /proc. Never fall back to kill(pid) on older kernels.
        let fd = unsafe { libc::syscall(libc::SYS_pidfd_open, pid, 0) };
        if fd < 0 {
            return Err(std::io::Error::last_os_error())
                .context("Linux could not open this process.");
        }
        let fd = unsafe { OwnedFd::from_raw_fd(fd as _) };
        ensure!(
            identity(pid).is_some_and(|(id, _)| id == expected),
            "The selected process is no longer running or cannot be verified."
        );
        let result = unsafe {
            libc::syscall(
                libc::SYS_pidfd_send_signal,
                fd.as_raw_fd(),
                libc::SIGKILL,
                std::ptr::null::<libc::siginfo_t>(),
                0,
            )
        };
        if result != 0 {
            return Err(std::io::Error::last_os_error())
                .context("Linux could not end the process.");
        }
        Ok(())
    }
}

#[cfg(target_os = "macos")]
mod macos {
    use anyhow::{ensure, Result};
    use std::ffi::CStr;

    /// Processes that end the user's session or desktop when they quit.
    const PROTECTED: &[&str] = &["loginwindow", "WindowServer", "launchd"];

    fn info(pid: u32) -> Option<libc::proc_bsdinfo> {
        let mut info = std::mem::MaybeUninit::<libc::proc_bsdinfo>::uninit();
        let size = size_of::<libc::proc_bsdinfo>() as libc::c_int;
        let read = unsafe {
            libc::proc_pidinfo(
                pid as libc::c_int,
                libc::PROC_PIDTBSDINFO,
                0,
                info.as_mut_ptr().cast(),
                size,
            )
        };
        (read == size).then(|| unsafe { info.assume_init() })
    }

    /// Only the user's own, non-root processes are selectable. The start time
    /// includes microseconds, so a reused PID gets a different identity.
    pub(super) fn identity(pid: u32) -> Option<(String, i64)> {
        let info = info(pid)?;
        if info.pbi_uid == 0 || info.pbi_uid != unsafe { libc::geteuid() } {
            return None;
        }
        let name = unsafe { CStr::from_ptr(info.pbi_comm.as_ptr()) };
        if PROTECTED.iter().any(|p| name.to_bytes() == p.as_bytes()) {
            return None;
        }
        let seconds = info.pbi_start_tvsec as i64;
        if seconds <= 0 {
            return None;
        }
        Some((
            format!("macos:{pid}:{seconds}:{}", info.pbi_start_tvusec),
            seconds,
        ))
    }

    pub(super) fn end(pid: u32, expected: &str) -> Result<()> {
        // macOS has no process handles for signals. Verify the identity right
        // before signalling, so the window for PID reuse is microseconds.
        ensure!(
            identity(pid).is_some_and(|(id, _)| id == expected),
            "The selected process is no longer running or cannot be verified."
        );
        if unsafe { libc::kill(pid as libc::pid_t, libc::SIGKILL) } != 0 {
            let error = std::io::Error::last_os_error();
            anyhow::bail!(match error.raw_os_error() {
                Some(libc::EPERM) => "macOS did not allow SpaceMan to end this process.".into(),
                Some(libc::ESRCH) => "The process has already exited.".into(),
                _ => format!("macOS could not end the process: {error}"),
            });
        }
        Ok(())
    }
}

#[cfg(all(test, any(windows, target_os = "linux", target_os = "macos")))]
mod tests {
    use super::*;
    use crate::core::performance::Sampler;

    #[test]
    fn refuses_system_self_and_unverified_processes() {
        for pid in [0, 1, std::process::id()] {
            assert!(end_process(pid, "not-an-instance").is_err());
        }
        #[cfg(windows)]
        assert!(end_process(4, "not-an-instance").is_err());
    }

    #[test]
    fn ends_only_the_sampled_instance() {
        // Spawn a sleeping copy of just this test. It exits on its own if the parent fails.
        const CHILD: &str = "SPACEMAN_PROCESS_ACTION_TEST_CHILD";
        if std::env::var_os(CHILD).is_some() {
            std::thread::sleep(std::time::Duration::from_secs(20));
            return;
        }
        #[cfg(target_os = "linux")]
        if unsafe { libc::geteuid() } == 0 {
            return;
        }
        let executable = std::env::current_exe().unwrap();
        let mut child = std::process::Command::new(&executable)
            .arg("ends_only_the_sampled_instance")
            .env(CHILD, "1")
            .stdout(std::process::Stdio::null())
            .spawn()
            .unwrap();
        let pid = child.id();
        let sampled = Sampler::default()
            .sample()
            .processes
            .into_iter()
            .find(|p| p.pid == pid)
            .unwrap();
        assert_eq!(
            std::fs::canonicalize(sampled.executable_path.unwrap()).unwrap(),
            executable.canonicalize().unwrap()
        );
        #[cfg(windows)]
        {
            // Hosted service runners can only spawn children in session zero.
            // These processes must never be selectable in the desktop UI.
            use ::windows::Win32::System::RemoteDesktop::ProcessIdToSessionId;
            let mut session = 0;
            unsafe { ProcessIdToSessionId(pid, &mut session) }.unwrap();
            if session == 0 {
                assert!(sampled.instance_id.is_none());
                child.kill().unwrap();
                child.wait().unwrap();
                return;
            }
        }
        let id = sampled.instance_id.unwrap();
        assert!(end_process(pid, "").is_err());
        assert!(end_process(pid, &sampled.started_at.to_string()).is_err());
        assert!(end_process(pid, &format!("{id}0")).is_err());
        assert!(child.try_wait().unwrap().is_none());
        end_process(pid, &id).unwrap();
        assert!(!child.wait().unwrap().success());
        assert!(end_process(pid, &id).is_err());
    }
}
