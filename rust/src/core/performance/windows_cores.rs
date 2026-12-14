//! Attribute scheduled CPU time to live threads. ETW supplies actual context
//! switches, not an affinity mask or the processor a thread last ran on.
use std::collections::HashMap;
use std::time::{SystemTime, UNIX_EPOCH};

use ::windows::core::{w, GUID, PCWSTR};
use ::windows::Win32::System::Diagnostics::Etw::*;

use super::windows_process::{self, Threads};
use super::windows_trace::{Source, Trace};
use super::{CoreUsage, ProcessCounters};

type Usage = HashMap<u32, Vec<CoreUsage>>;

#[derive(Default)]
pub(super) struct Tracker {
    enabled: bool,
    pub(super) access_denied: bool,
    trace: Option<Trace<Scheduler>>,
}

impl Tracker {
    pub(super) fn set_enabled(&mut self, enabled: bool) {
        if enabled != self.enabled {
            self.enabled = enabled;
            // System tracing may be unavailable to a standard Windows user.
            // Avoid retrying every second or prompting for elevation.
            self.access_denied = false;
            self.trace = if enabled {
                let trace = Trace::start();
                self.access_denied =
                    matches!(&trace, Err(e) if e.kind() == std::io::ErrorKind::PermissionDenied);
                trace.ok()
            } else {
                None
            };
        }
    }

    pub(super) fn flush(&mut self) {
        // Ask ETW to deliver pending switches while sysinfo refreshes the
        // process list. Do not block a sample waiting for the consumer.
        if let Some(trace) = &mut self.trace {
            drop(trace.read(EVENT_TRACE_CONTROL_FLUSH));
        }
    }

    pub(super) fn read(&mut self, cores: usize) -> (HashMap<u32, ProcessCounters>, Option<Usage>) {
        let Some(trace) = self.trace.as_mut() else {
            return (windows_process::read(None), None);
        };
        let mut threads = Threads::new();
        let counters = windows_process::read(Some(&mut threads));
        let batch = trace
            .read(EVENT_TRACE_CONTROL_QUERY)
            .and_then(|mut s| s.take(cores));
        // Like CreateTime, ProcessTrace timestamps are FILETIME, 100 ns units
        // from 1601. Suppress stale data if ETW has fallen behind the monitor.
        let now = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .ok()
            .map(|t| (t.as_nanos() / 100) as u64 + 116_444_736_000_000_000);
        let usage = batch
            .filter(|b| now.is_some_and(|ts| ts.abs_diff(b.end) <= 2_500_000))
            .map(|b| b.resolve(&threads));
        (counters, usage)
    }
}

#[derive(Default)]
struct Scheduler {
    start: u64,
    latest: u64,
    // Logical CPU -> running TID and last accounting boundary.
    running: Vec<Option<(u32, u64)>>,
    // (CPU, TID) -> first observed start and total scheduled ticks.
    ticks: HashMap<(usize, u32), (u64, u64)>,
    incomplete: bool,
}

impl Source for Scheduler {
    const ID: GUID = GUID::from_u128(0xfb49d5ad_9b19_4c8f_b601_a44951f8c019);
    const NAME: PCWSTR = w!("SpaceMan-Core-Activity");
    const OWNER: PCWSTR = w!("Global\\SpaceMan-Core-Activity-Owner");

    fn configure(props: &mut EVENT_TRACE_PROPERTIES) {
        // A separate system logger with our own GUID. Never use or modify
        // the NT Kernel Logger or another application's profiling session.
        props.LogFileMode = EVENT_TRACE_REAL_TIME_MODE | EVENT_TRACE_SYSTEM_LOGGER_MODE;
        props.EnableFlags = EVENT_TRACE_FLAG_CSWITCH;
        // Let ETW size the per-CPU buffer pool for the machine.
        props.MinimumBuffers = 0;
        props.MaximumBuffers = 0;
    }

    fn record(&mut self, header: &EVENT_HEADER, cpu: usize, payload: &[u8]) {
        // Microsoft CSwitch (Thread, opcode 36): NewThreadId, OldThreadId.
        if header.ProviderId != ThreadGuid || header.EventDescriptor.Opcode != 36 {
            return;
        }
        let Some((new, old)) = switch_ids(payload) else {
            self.incomplete = true;
            return;
        };
        if let Ok(at) = u64::try_from(header.TimeStamp) {
            self.switch(cpu, at, old, new);
        }
    }
}

fn switch_ids(payload: &[u8]) -> Option<(u32, u32)> {
    Some((
        u32::from_le_bytes(payload.get(..4)?.try_into().ok()?),
        u32::from_le_bytes(payload.get(4..8)?.try_into().ok()?),
    ))
}

impl Scheduler {
    fn switch(&mut self, cpu: usize, at: u64, old: u32, new: u32) {
        if self.running.len() <= cpu {
            self.running.resize(cpu + 1, None);
        }
        self.latest = self.latest.max(at);
        let last = self.running[cpu].replace((new, at));
        let (expected, from) = last.unwrap_or((old, self.start));
        if expected != old || from > at {
            // An unreported switch or timestamp reversal invalidates the interval.
            self.incomplete = true;
        } else if self.start != 0 {
            self.charge(cpu, old, from, at);
        }
    }

    fn charge(&mut self, cpu: usize, tid: u32, from: u64, to: u64) {
        // TID zero is idle time. Bound memory if a monitor stops polling.
        if tid == 0 || from == to || self.incomplete {
            return;
        }
        if self.ticks.len() >= 65_536 {
            self.incomplete = true;
            return;
        }
        let entry = self.ticks.entry((cpu, tid)).or_insert((from, 0));
        entry.1 += to - from;
    }

    fn take(&mut self, cores: usize) -> Option<Batch> {
        let end = self.latest;
        if self.incomplete || self.running.len() > cores || end <= self.start {
            *self = Self::default();
            return None;
        }
        let start = std::mem::replace(&mut self.start, end);
        for cpu in 0..self.running.len() {
            if let Some((tid, from)) = self.running[cpu] {
                // A CPU-bound thread can continue across many samples with
                // no intervening switch. Split it at each interval boundary.
                self.charge(cpu, tid, from, end);
                self.running[cpu] = Some((tid, end));
            }
        }
        let ticks = std::mem::take(&mut self.ticks);
        (start != 0 && !self.incomplete).then_some(Batch { start, end, ticks })
    }
}

struct Batch {
    start: u64,
    end: u64,
    ticks: HashMap<(usize, u32), (u64, u64)>,
}

impl Batch {
    fn resolve(self, threads: &Threads) -> Usage {
        let mut grouped = HashMap::<(u32, usize), u64>::new();
        for ((cpu, tid), (first, ticks)) in self.ticks {
            // A thread can exit before the snapshot or its ID may be
            // reused. Never give the old thread's work to the new owner.
            if let Some(&(pid, created)) = threads.get(&tid) {
                if created <= first && pid != 0 {
                    *grouped.entry((pid, cpu)).or_default() += ticks;
                }
            }
        }
        let mut usage = Usage::new();
        let duration = (self.end - self.start) as f64;
        for ((pid, cpu), ticks) in grouped {
            usage.entry(pid).or_default().push(CoreUsage {
                core: cpu as u32,
                percent: (100.0 * ticks as f64 / duration).min(100.0),
            });
        }
        for loads in usage.values_mut() {
            loads.sort_unstable_by_key(|v| v.core);
        }
        usage
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_scheduler_records_use_the_new_then_old_tid_layout() {
        let bytes = [42, 0, 0, 0, 73, 1, 0, 0];
        assert_eq!(switch_ids(&bytes), Some((42, 329)));
        assert_eq!(switch_ids(&bytes[..7]), None);
        let mut header = EVENT_HEADER {
            ProviderId: ThreadGuid,
            TimeStamp: 42,
            ..Default::default()
        };
        let mut s = Scheduler::default();
        s.record(&header, 23, &bytes);
        assert!(s.running.is_empty());
        header.EventDescriptor.Opcode = 36;
        s.record(&header, 23, &bytes);
        assert_eq!(s.running[23], Some((42, 42)));
    }

    #[test]
    fn follows_migrating_threads_and_combines_threads_of_the_same_process() {
        let mut s = Scheduler::default();
        s.switch(0, 100, 0, 7);
        s.switch(1, 100, 0, 8);
        assert!(s.take(2).is_none());
        s.switch(0, 120, 7, 9);
        s.switch(1, 140, 8, 7);
        s.switch(0, 170, 9, 0);
        s.switch(1, 200, 7, 0);
        let usage = s.take(2).unwrap().resolve(&HashMap::from([
            (7, (34, 1)),
            (9, (34, 90)),
            (8, (35, 18)),
        ]));
        assert_eq!(usage[&34].len(), 2);
        assert_eq!(usage[&34][0].core, 0);
        assert_eq!(usage[&34][0].percent, 70.0);
        assert_eq!(usage[&34][1].core, 1);
        assert_eq!(usage[&34][1].percent, 60.0);
        assert_eq!(usage[&35][0].percent, 40.0);
    }

    #[test]
    fn busy_thread_across_sample_boundaries_gets_only_the_current_slice() {
        let mut s = Scheduler::default();
        let owners = HashMap::from([(1, (20, 1))]);
        s.switch(0, 100, 0, 1);
        assert!(s.take(2).is_none());
        s.switch(1, 200, 0, 4);
        let usage = s.take(2).unwrap().resolve(&owners);
        assert_eq!(usage[&20][0].percent, 100.0);
        s.switch(0, 225, 1, 0);
        s.switch(1, 300, 4, 0);
        let usage = s.take(2).unwrap().resolve(&owners);
        assert_eq!(usage[&20][0].percent, 25.0);
    }

    #[test]
    fn rejects_reused_or_gone_threads_and_incomplete_intervals() {
        let mut s = Scheduler::default();
        s.switch(0, 100, 0, 7);
        assert!(s.take(1).is_none());
        s.switch(0, 130, 7, 8);
        s.switch(0, 170, 8, 0);
        let usage = s.take(1).unwrap().resolve(&HashMap::from([(7, (10, 125))]));
        assert!(usage.is_empty());
        s.switch(0, 200, 5, 6);
        assert!(s.take(1).is_none());
        s.switch(1, 250, 0, 7);
        assert!(s.take(1).is_none());
    }
}
