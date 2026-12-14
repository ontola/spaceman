use std::collections::HashMap;
use std::time::Instant;

use sysinfo::Networks;

#[cfg(any(target_os = "macos", test))]
mod macos;
#[cfg(windows)]
mod windows;

type ByteRates = (Option<f64>, Option<f64>);

pub(super) struct NetworkSample {
    pub(super) receive: Option<f64>,
    pub(super) send: Option<f64>,
    pub(super) processes: HashMap<u32, ByteRates>,
    pub(super) process_coverage: bool,
}

#[derive(Default)]
pub(super) struct NetworkSampler {
    interfaces: Networks,
    previous: HashMap<String, (u64, u64)>,
    last_sample: Option<Instant>,
    #[cfg(windows)]
    trace: Option<windows::Trace>,
    #[cfg(target_os = "macos")]
    process_traffic: macos::ProcessTraffic,
}

impl NetworkSampler {
    pub(super) fn sample(&mut self) -> NetworkSample {
        #[cfg(windows)]
        if self.last_sample.is_none() {
            self.trace = windows::Trace::start().ok();
        }
        self.interfaces.refresh(true);
        let counters = self
            .interfaces
            .iter()
            .filter(|(name, data)| {
                let addresses = data.ip_networks();
                name.as_str() != "lo"
                    && name.as_str() != "lo0"
                    && (addresses.is_empty() || addresses.iter().any(|net| !net.addr.is_loopback()))
            })
            .map(|(name, data)| {
                (
                    name.clone(),
                    (data.total_received(), data.total_transmitted()),
                )
            })
            .collect();
        let now = Instant::now();
        let seconds = self
            .last_sample
            .replace(now)
            .map(|previous| (now - previous).as_secs_f64());
        let (receive, send) = interface_rates(&self.previous, &counters, seconds);
        self.previous = counters;
        #[cfg(windows)]
        let (process_coverage, processes) = if let (Some(bytes), Some(sec)) = (
            self.trace.as_mut().and_then(windows::Trace::take_bytes),
            seconds.filter(|s| *s > 0.0),
        ) {
            let rates = bytes
                .into_iter()
                .map(|(pid, (rx, tx))| (pid, (Some(rx as f64 / sec), Some(tx as f64 / sec))))
                .collect();
            (true, rates)
        } else {
            (false, HashMap::new())
        };
        #[cfg(target_os = "macos")]
        let (process_coverage, processes) = self.process_traffic.sample();
        #[cfg(not(any(windows, target_os = "macos")))]
        let (process_coverage, processes) = (false, HashMap::new());
        NetworkSample {
            receive,
            send,
            processes,
            process_coverage,
        }
    }
}

fn interface_rates(
    previous: &HashMap<String, (u64, u64)>,
    current: &HashMap<String, (u64, u64)>,
    seconds: Option<f64>,
) -> ByteRates {
    let Some(seconds) = seconds.filter(|s| *s > 0.0) else {
        return (None, None);
    };
    let mut rx = None;
    let mut tx = None;
    for (name, &(received, sent)) in current {
        if let Some(&(old_rx, old_tx)) = previous.get(name) {
            if let Some(bytes) = received.checked_sub(old_rx) {
                *rx.get_or_insert(0.0) += bytes as f64 / seconds;
            }
            if let Some(bytes) = sent.checked_sub(old_tx) {
                *tx.get_or_insert(0.0) += bytes as f64 / seconds;
            }
        }
    }
    (rx, tx)
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn interfaces_use_real_elapsed_time_and_ignore_new_reset_and_removed_counters() {
        let baseline = HashMap::from([("wifi".into(), (200, 300)), ("gone".into(), (500, 300))]);
        let now = HashMap::from([("wifi".into(), (700, 0)), ("new".into(), (40_000, 50_000))]);
        assert_eq!(
            interface_rates(&baseline, &now, Some(2.5)),
            (Some(200.0), None)
        );
        assert_eq!(interface_rates(&baseline, &now, None), (None, None));
        assert_eq!(
            interface_rates(&now, &now, Some(1.0)),
            (Some(0.0), Some(0.0))
        );
    }
}
