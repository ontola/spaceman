use std::collections::HashMap;
use std::time::{Duration, Instant};

use sysinfo::{
    MemoryRefreshKind, ProcessRefreshKind, ProcessesToUpdate, System, MINIMUM_CPU_UPDATE_INTERVAL,
};

#[cfg(any(target_os = "linux", target_os = "android"))]
mod linux;
#[cfg(target_os = "macos")]
mod macos;
#[cfg(windows)]
mod windows;

#[cfg(any(target_os = "linux", target_os = "android"))]
use linux::Devices;
#[cfg(target_os = "macos")]
use macos::Devices;
#[cfg(windows)]
use windows::Devices;

pub struct GpuLoad {
    pub name: String,
    pub busy_percent: Option<f64>,
}

pub struct DiskLoad {
    pub name: String,
    pub busy_percent: Option<f64>,
    pub read_bytes_per_second: Option<f64>,
    pub write_bytes_per_second: Option<f64>,
}

pub struct CpuProcessLoad {
    pub pid: u32,
    pub name: String,
    /// Share of the whole machine, normalized across logical CPUs.
    pub cpu_percent: f64,
}

/// Each missing value denotes a counter still warming up or unavailable.
pub struct PerformanceSnapshot {
    pub cpu_percent: Option<f64>,
    pub top_cpu_processes: Vec<CpuProcessLoad>,
    pub busiest_core_percent: Option<f64>,
    /// Percentage of physical memory that is unavailable for new work.
    pub memory_percent: Option<f64>,
    pub gpus: Vec<GpuLoad>,
    pub disks: Vec<DiskLoad>,
}

#[derive(Default)]
pub(crate) struct Sampler {
    system: System,
    cpu_baseline: Option<Instant>,
    // PID and start time identify one process even when PIDs are recycled.
    process_times: HashMap<(u32, u64), u64>,
    #[cfg(any(
        windows,
        target_os = "linux",
        target_os = "android",
        target_os = "macos"
    ))]
    devices: Devices,
}

impl Sampler {
    pub(crate) fn sample(&mut self) -> PerformanceSnapshot {
        let now = Instant::now();
        let mut cpu_percent = None;
        let mut busiest_core_percent = None;
        let mut top_cpu_processes = Vec::new();
        if self
            .cpu_baseline
            .is_none_or(|last| now.duration_since(last) >= MINIMUM_CPU_UPDATE_INTERVAL)
        {
            self.system.refresh_cpu_usage();
            self.system.refresh_processes_specifics(
                ProcessesToUpdate::All,
                true,
                ProcessRefreshKind::nothing().with_cpu().without_tasks(),
            );
            let measured_at = Instant::now();
            let elapsed = self
                .cpu_baseline
                .replace(measured_at)
                .map(|previous| measured_at.duration_since(previous));
            top_cpu_processes = self.top_processes(elapsed);
            if !self.system.cpus().is_empty() && elapsed.is_some() {
                let percent = |value: f32| {
                    value
                        .is_finite()
                        .then(|| f64::from(value.clamp(0.0, 100.0)))
                };
                cpu_percent = percent(self.system.global_cpu_usage());
                busiest_core_percent = self
                    .system
                    .cpus()
                    .iter()
                    .filter_map(|cpu| percent(cpu.cpu_usage()))
                    .reduce(f64::max);
            }
        }
        self.system
            .refresh_memory_specifics(MemoryRefreshKind::nothing().with_ram());
        let total = self.system.total_memory();
        let available = self.system.available_memory();
        let memory_percent = (total > 0 && available <= total)
            .then(|| (total - available) as f64 * 100.0 / total as f64);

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

        PerformanceSnapshot {
            cpu_percent,
            busiest_core_percent,
            top_cpu_processes,
            memory_percent,
            gpus,
            disks,
        }
    }
    fn top_processes(&mut self, elapsed: Option<Duration>) -> Vec<CpuProcessLoad> {
        // Use the change in CPU time for processes observed in both samples.
        // On Windows a newly seen process can report a lifetime-average rate.
        let previous = std::mem::take(&mut self.process_times);
        let capacity_ms =
            elapsed.unwrap_or_default().as_secs_f64() * 1000.0 * self.system.cpus().len() as f64;
        let mut active = Vec::new();
        for process in self.system.processes().values() {
            let pid = process.pid().as_u32();
            if cfg!(windows) && pid == 0 {
                continue;
            } // Windows idle process
            let key = (pid, process.start_time());
            let total = process.accumulated_cpu_time();
            self.process_times.insert(key, total);
            if let Some(delta) = previous.get(&key).and_then(|old| total.checked_sub(*old)) {
                if delta > 0 && capacity_ms > 0.0 {
                    active.push((delta, process));
                }
            }
        }
        active.sort_unstable_by_key(|(delta, process)| (std::cmp::Reverse(*delta), process.pid()));
        active
            .into_iter()
            .take(5)
            .map(|(delta, process)| CpuProcessLoad {
                pid: process.pid().as_u32(),
                name: process.name().to_string_lossy().into_owned(),
                cpu_percent: (100.0 * delta as f64 / capacity_ms).min(100.0),
            })
            .collect()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn new_monitor_needs_a_cpu_baseline() {
        let first = Sampler::default().sample();
        assert_eq!(first.cpu_percent, None);
        assert!(first.top_cpu_processes.is_empty());
        assert_eq!(first.busiest_core_percent, None);
        assert!(first
            .memory_percent
            .is_none_or(|p| (0.0..=100.0).contains(&p)));
    }
}
