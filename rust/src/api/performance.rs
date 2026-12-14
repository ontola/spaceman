use std::sync::Mutex;

use crate::core::performance::{PerformanceSnapshot, Sampler};

/// A monitor belongs to one open Performance view. Dropping it releases its
/// platform counters and discards the baseline for the next measurement.
#[flutter_rust_bridge::frb(opaque)]
pub struct PerformanceMonitor(Mutex<Sampler>);

pub fn create_performance_monitor() -> PerformanceMonitor {
    PerformanceMonitor(Mutex::new(Sampler::default()))
}

impl PerformanceMonitor {
    pub fn sample(&self, track_cores: bool) -> PerformanceSnapshot {
        let mut sampler = self.0.lock().unwrap_or_else(|e| e.into_inner());
        sampler.set_core_tracking(track_cores);
        sampler.sample()
    }
}

/// Stop only the selected process instance, even if its PID has been reused.
pub fn end_process(pid: u32, instance_id: String) -> anyhow::Result<()> {
    crate::core::performance::end_process(pid, &instance_id)
}
