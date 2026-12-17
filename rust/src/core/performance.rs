use std::collections::HashMap;
use std::path::Path;
use std::time::{Duration, Instant};

use sysinfo::{
    MemoryRefreshKind, ProcessRefreshKind, ProcessesToUpdate, System, UpdateKind,
    MINIMUM_CPU_UPDATE_INTERVAL,
};

#[cfg(any(target_os = "linux", target_os = "android"))]
mod linux;
#[cfg(target_os = "macos")]
mod macos;
mod network;
mod process_actions;
pub(crate) use process_actions::end_process;
#[cfg(windows)]
mod windows;
#[cfg(windows)]
mod windows_cores;
#[cfg(windows)]
mod windows_process;
#[cfg(windows)]
mod windows_trace;

#[cfg(any(target_os = "linux", target_os = "android"))]
use linux::Devices;
#[cfg(target_os = "macos")]
use macos::Devices;
#[cfg(windows)]
use windows::Devices;

pub struct GpuLoad {
    pub name: String,
    pub busy_percent: Option<f64>,
    /// Video memory in use on this GPU. On unified-memory systems this is the
    /// share of system memory that the GPU driver has allocated.
    pub memory_bytes: Option<f64>,
}

pub struct DiskLoad {
    pub name: String,
    pub busy_percent: Option<f64>,
    pub read_bytes_per_second: Option<f64>,
    pub write_bytes_per_second: Option<f64>,
}

/// CPU time on one logical processor during a sample interval.
pub struct CoreUsage {
    /// Zero-based index in PerformanceSnapshot.core_percents.
    pub core: u32,
    /// Share of this logical processor's wall-clock interval, from 0 to 100.
    pub percent: f64,
}

pub struct ProcessResourceLoad {
    /// Executable or app bundle shared by this application's processes.
    pub app_id: String,
    /// Full path of the executable, if available. Not the application grouping key.
    pub executable_path: Option<String>,
    /// Opaque creation identity for stopping exactly this process. Never infer it from a PID.
    pub instance_id: Option<String>,
    pub name: String,
    pub pid: u32,
    pub started_at: i64,
    /// Share of whole-machine CPU capacity.
    pub cpu_percent: Option<f64>,
    /// Sparse scheduler readings. None when unavailable, empty when idle.
    pub core_usage: Option<Vec<CoreUsage>>,
    pub memory_bytes: Option<f64>,
    pub read_bytes_per_second: Option<f64>,
    pub write_bytes_per_second: Option<f64>,
    pub gpu_percent: Option<f64>,
    /// Video memory held by this process, summed over GPUs. Windows counts
    /// dedicated and shared usage, like Task Manager's "GPU memory".
    pub gpu_memory_bytes: Option<f64>,
    /// Total attributed traffic, including on systems that only expose a combined counter.
    pub network_bytes_per_second: Option<f64>,
    pub receive_bytes_per_second: Option<f64>,
    pub send_bytes_per_second: Option<f64>,
}

/// Each missing value denotes a counter still warming up or unavailable.
pub struct PerformanceSnapshot {
    pub cpu_percent: Option<f64>,
    pub processes: Vec<ProcessResourceLoad>,
    pub receive_bytes_per_second: Option<f64>,
    pub send_bytes_per_second: Option<f64>,
    pub busiest_core_percent: Option<f64>,
    /// Usage per logical CPU, in processor order. Missing counters keep their slot.
    pub core_percents: Option<Vec<Option<f64>>>,
    /// True if Windows explicitly refused access to scheduling events.
    pub core_trace_denied: Option<bool>,
    /// Percentage of physical memory that is unavailable for new work.
    pub memory_percent: Option<f64>,
    pub gpus: Vec<GpuLoad>,
    pub disks: Vec<DiskLoad>,
}

#[derive(Default)]
pub(crate) struct Sampler {
    system: System,
    cpu_baseline: Option<Instant>,
    previous: HashMap<u32, ProcessCounters>,
    network: network::NetworkSampler,
    #[cfg(windows)]
    core_tracker: windows_cores::Tracker,
    #[cfg(any(
        windows,
        target_os = "linux",
        target_os = "android",
        target_os = "macos"
    ))]
    devices: Devices,
}

impl Sampler {
    /// Scheduler tracing is opt-in. Changing views or disposing this monitor
    /// releases the trace, including its Windows buffers and reader thread.
    pub fn set_core_tracking(&mut self, enabled: bool) {
        #[cfg(windows)]
        self.core_tracker.set_enabled(enabled);
        #[cfg(not(windows))]
        let _ = enabled;
    }

    pub(crate) fn sample(&mut self) -> PerformanceSnapshot {
        #[cfg(any(
            windows,
            target_os = "linux",
            target_os = "android",
            target_os = "macos"
        ))]
        let (gpus, disks) = self.devices.sample();
        #[cfg(not(any(
            windows,
            target_os = "linux",
            target_os = "android",
            target_os = "macos"
        )))]
        let (gpus, disks) = (Vec::new(), Vec::new());

        let net = self.network.sample();
        let now = Instant::now();
        let mut cpu_percent = None;
        let mut core_percents = None;
        let refresh_processes = self
            .cpu_baseline
            .is_none_or(|last| now.duration_since(last) >= MINIMUM_CPU_UPDATE_INTERVAL);
        let mut elapsed = None;
        if refresh_processes {
            #[cfg(windows)]
            self.core_tracker.flush();
            self.system.refresh_cpu_usage();
            let refresh = ProcessRefreshKind::nothing()
                .with_exe(UpdateKind::OnlyIfNotSet)
                .without_tasks();
            // The Windows system-wide snapshot already includes CPU and memory.
            #[cfg(not(windows))]
            let refresh = refresh.with_cpu().with_memory();
            self.system
                .refresh_processes_specifics(ProcessesToUpdate::All, true, refresh);
            let measured_at = Instant::now();
            elapsed = self
                .cpu_baseline
                .replace(measured_at)
                .map(|p| measured_at.duration_since(p));
            if !self.system.cpus().is_empty() && elapsed.is_some() {
                let percent = |value: f32| {
                    value
                        .is_finite()
                        .then(|| f64::from(value.clamp(0.0, 100.0)))
                };
                cpu_percent = percent(self.system.global_cpu_usage());
                core_percents = Some(
                    self.system
                        .cpus()
                        .iter()
                        .map(|cpu| percent(cpu.cpu_usage()))
                        .collect::<Vec<_>>(),
                );
            }
        }
        self.system
            .refresh_memory_specifics(MemoryRefreshKind::nothing().with_ram());
        let total = self.system.total_memory();
        let available = self.system.available_memory();
        let memory_percent = (total > 0 && available <= total)
            .then(|| (total - available) as f64 * 100.0 / total as f64);

        let mut processes = if refresh_processes {
            self.process_loads(elapsed, &net)
        } else {
            Vec::new()
        };
        // PID order keeps the bridge payload and UI series deterministic.
        processes.sort_unstable_by_key(|p| p.pid);
        PerformanceSnapshot {
            cpu_percent,
            busiest_core_percent: core_percents
                .as_ref()
                .and_then(|cores| cores.iter().flatten().copied().reduce(f64::max)),
            core_percents,
            #[cfg(windows)]
            core_trace_denied: self.core_tracker.access_denied.then_some(true),
            #[cfg(not(windows))]
            core_trace_denied: None,
            processes,
            receive_bytes_per_second: net.receive,
            send_bytes_per_second: net.send,
            memory_percent,
            gpus,
            disks,
        }
    }

    fn process_loads(
        &mut self,
        elapsed: Option<Duration>,
        net: &network::NetworkSample,
    ) -> Vec<ProcessResourceLoad> {
        let previous = std::mem::take(&mut self.previous);
        let mut loads = Vec::with_capacity(self.system.processes().len());
        let cores = self.system.cpus().len();
        #[cfg(windows)]
        let (mut counters, mut core_usage) = self.core_tracker.read(cores);
        let seconds = elapsed
            .map(|duration| duration.as_secs_f64())
            .filter(|s| *s > 0.0);
        for process in self.system.processes().values() {
            let pid = process.pid().as_u32();
            // Windows accounts idle time under PID 0.
            if cfg!(windows) && pid == 0 {
                continue;
            }
            #[cfg(windows)]
            let Some(current) = counters.remove(&pid) else {
                continue;
            };
            #[cfg(windows)]
            if process.start_time() != 0 && current.started_at != process.start_time() as i64 {
                // A PID was recycled between metadata and counter enumeration.
                continue;
            }
            #[cfg(not(windows))]
            let current = ProcessCounters::read(process);
            let old = current.same_process(previous.get(&pid));
            let rate = |get: fn(&ProcessCounters) -> Option<u64>| {
                counter_rate(get(&current), old.and_then(get), seconds)
            };
            let cpu_percent = rate(|c| c.cpu_ms)
                .filter(|_| cores > 0)
                .map(|ms| (ms / (10.0 * cores as f64)).min(100.0));
            let (mut receive, mut send) = (None, None);
            if old.is_some() {
                if let Some(rates) = net.processes.get(&pid) {
                    (receive, send) = *rates;
                } else if net.process_coverage {
                    (receive, send) = (Some(0.0), Some(0.0));
                }
            }
            let network = receive
                .zip(send)
                .map(|(r, s)| r + s)
                .or_else(|| rate(|c| c.network));
            #[cfg(any(windows, target_os = "linux", target_os = "macos"))]
            let gpu_percent = old.and_then(|_| self.devices.process_gpu.get(&pid).copied());
            #[cfg(not(any(windows, target_os = "linux", target_os = "macos")))]
            let gpu_percent = None;
            // Memory is a level, not a rate, so it needs no previous sample.
            #[cfg(any(windows, target_os = "linux"))]
            let gpu_memory_bytes = self.devices.process_gpu_memory.get(&pid).map(|&b| b as f64);
            // macOS has no public counter for it.
            #[cfg(not(any(windows, target_os = "linux")))]
            let gpu_memory_bytes = None;
            let name = process.name().to_string_lossy().into_owned();
            loads.push(ProcessResourceLoad {
                app_id: app_id(process.exe(), &name),
                executable_path: process
                    .exe()
                    .filter(|p| p.is_absolute())
                    .and_then(Path::to_str)
                    .map(str::to_owned),
                instance_id: process_actions::instance_id(pid, &current),
                name,
                pid,
                started_at: current.started_at,
                cpu_percent,
                #[cfg(windows)]
                core_usage: core_usage
                    .as_mut()
                    .map(|usage| usage.remove(&pid).unwrap_or_default()),
                #[cfg(not(windows))]
                core_usage: None,
                gpu_percent,
                gpu_memory_bytes,
                memory_bytes: current.memory.map(|bytes| bytes as f64),
                read_bytes_per_second: rate(|c| c.read),
                write_bytes_per_second: rate(|c| c.write),
                receive_bytes_per_second: receive,
                send_bytes_per_second: send,
                network_bytes_per_second: network,
            });
            self.previous.insert(pid, current);
        }
        loads
    }
}

fn app_id(executable: Option<&Path>, name: &str) -> String {
    let path = executable.filter(|p| !p.as_os_str().is_empty());
    #[cfg(target_os = "macos")]
    let path = path.map(|p| {
        p.ancestors()
            .filter(|a| a.extension().is_some_and(|ext| ext == "app"))
            .last()
            .unwrap_or(p)
    });
    let identity = path.map(|p| p.to_string_lossy()).unwrap_or(name.into());
    #[cfg(windows)]
    let identity = identity.to_lowercase();
    // Stable FNV-1a key, so local history needn't store executable paths.
    let mut hash = 0xcbf29ce484222325_u64;
    for byte in identity.bytes() {
        hash = (hash ^ u64::from(byte)).wrapping_mul(0x100000001b3);
    }
    let kind = if path.is_some() { "exe" } else { "name" };
    format!("{kind}-{hash:016x}")
}

struct ProcessCounters {
    // Native creation stamp where available, including subsecond precision.
    birth: u64,
    #[cfg(windows)]
    session_id: u32,
    started_at: i64,
    cpu_ms: Option<u64>,
    memory: Option<u64>,
    read: Option<u64>,
    write: Option<u64>,
    network: Option<u64>,
}

impl ProcessCounters {
    fn same_process<'a>(&self, previous: Option<&'a Self>) -> Option<&'a Self> {
        previous.filter(|p| p.birth == self.birth)
    }
}

fn counter_rate(current: Option<u64>, previous: Option<u64>, seconds: Option<f64>) -> Option<f64> {
    Some(current?.checked_sub(previous?)? as f64 / seconds?)
}

#[cfg(not(windows))]
impl ProcessCounters {
    fn read(process: &sysinfo::Process) -> Self {
        let pid = process.pid().as_u32();
        let io = process_disk_bytes(pid);
        Self {
            birth: process.start_time(),
            started_at: process.start_time() as i64,
            cpu_ms: Some(process.accumulated_cpu_time()),
            memory: (process.memory() > 0).then(|| process.memory()),
            read: io.map(|(r, _)| r),
            write: io.map(|(_, w)| w),
            network: None,
        }
    }
}

#[cfg(any(target_os = "linux", target_os = "android"))]
fn process_disk_bytes(pid: u32) -> Option<(u64, u64)> {
    let io = std::fs::read_to_string(format!("/proc/{pid}/io")).ok()?;
    let field = |key| {
        io.lines()
            .find_map(|line| line.strip_prefix(key))?
            .trim()
            .parse()
            .ok()
    };
    Some((field("read_bytes:")?, field("write_bytes:")?))
}

#[cfg(target_os = "macos")]
fn process_disk_bytes(pid: u32) -> Option<(u64, u64)> {
    let mut usage = std::mem::MaybeUninit::<libc::rusage_info_v2>::uninit();
    let result =
        unsafe { libc::proc_pid_rusage(pid as _, libc::RUSAGE_INFO_V2, usage.as_mut_ptr().cast()) };
    if result != 0 {
        return None;
    }
    let usage = unsafe { usage.assume_init() };
    Some((usage.ri_diskio_bytesread, usage.ri_diskio_byteswritten))
}

#[cfg(not(any(
    windows,
    target_os = "linux",
    target_os = "android",
    target_os = "macos"
)))]
fn process_disk_bytes(_pid: u32) -> Option<(u64, u64)> {
    None
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn rates_require_consecutive_counters_from_the_same_process() {
        let counters = |birth| ProcessCounters {
            birth,
            #[cfg(windows)]
            session_id: 1,
            started_at: 0,
            cpu_ms: Some(11),
            memory: None,
            read: None,
            write: None,
            network: None,
        };
        let prior = counters(10);
        let same = counters(10);
        let recycled = counters(11);
        assert!(same.same_process(Some(&prior)).is_some());
        assert!(recycled.same_process(Some(&prior)).is_none());
        assert_eq!(counter_rate(Some(1000), None, Some(2.0)), None);
        assert_eq!(counter_rate(Some(1000), Some(900), Some(2.0)), Some(50.0));
        assert_eq!(counter_rate(Some(100), Some(900), Some(2.0)), None);
        assert_eq!(counter_rate(Some(900), Some(900), Some(2.0)), Some(0.0));
    }

    #[test]
    fn app_keys_group_the_same_executable_without_retaining_its_path() {
        let a = app_id(Some(Path::new("/opt/one/editor")), "editor");
        assert_eq!(a, app_id(Some(Path::new("/opt/one/editor")), "worker"));
        assert_ne!(a, app_id(Some(Path::new("/opt/two/editor")), "editor"));
        assert_ne!(a, app_id(None, "editor"));
        assert!(!a.contains("editor"));
    }

    #[test]
    fn new_monitor_needs_a_cpu_baseline() {
        let mut sampler = Sampler::default();
        let first = sampler.sample();
        assert_eq!(first.core_percents, None);
        assert_eq!(first.cpu_percent, None);
        assert!(first.processes.iter().all(|p| p.cpu_percent.is_none()));
        assert_eq!(first.busiest_core_percent, None);
        assert!(first
            .memory_percent
            .is_none_or(|p| (0.0..=100.0).contains(&p)));

        std::thread::sleep(MINIMUM_CPU_UPDATE_INTERVAL);
        let sample = sampler.sample();
        if sampler.system.cpus().is_empty() {
            assert_eq!(sample.core_percents, None);
            return;
        }
        let cores = sample.core_percents.unwrap();
        assert_eq!(cores.len(), sampler.system.cpus().len());
        assert!(cores.iter().flatten().all(|p| (0.0..=100.0).contains(p)));
        assert_eq!(
            sample.busiest_core_percent,
            cores.into_iter().flatten().reduce(f64::max)
        );
    }
}
