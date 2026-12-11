use std::collections::HashMap;
#[cfg(target_os = "macos")]
use std::{
    io::Read,
    os::fd::AsRawFd,
    process::{Command, Stdio},
    time::{Duration, Instant},
};

type ProcessTotals = HashMap<u32, (u64, u64)>;

#[cfg(target_os = "macos")]
use super::ByteRates;

#[cfg(target_os = "macos")]
#[derive(Default)]
pub(super) struct ProcessTraffic {
    last: Option<(Instant, ProcessTotals)>,
}

#[cfg(target_os = "macos")]
impl ProcessTraffic {
    pub(super) fn sample(&mut self) -> (bool, HashMap<u32, ByteRates>) {
        // nettop is the system-supplied reader of network statistics on macOS.
        // One noninteractive sample with numeric addresses and raw byte counts.
        let previous = self.last.take();
        let data = read_totals();
        let Some(current) = data else {
            return (false, HashMap::new());
        };
        let now = Instant::now();
        let mut rates = HashMap::new();
        if let Some((then, previous)) = &previous {
            let sec = (now - *then).as_secs_f64();
            if sec > 0.0 {
                for (&pid, &(rx, tx)) in &current {
                    let rate =
                        |bytes: u64, old: u64| bytes.checked_sub(old).map(|d| d as f64 / sec);
                    let value = previous
                        .get(&pid)
                        .map_or((None, None), |&(old_rx, old_tx)| {
                            (rate(rx, old_rx), rate(tx, old_tx))
                        });
                    rates.insert(pid, value);
                }
            }
        }
        let covered = previous.is_some();
        self.last = Some((now, current));
        (covered, rates)
    }
}

#[cfg(target_os = "macos")]
fn read_totals() -> Option<ProcessTotals> {
    let mut child = Command::new("/usr/bin/nettop")
        .args([
            "-P",
            "-L",
            "1",
            "-n",
            "-x",
            "-t",
            "external",
            "-J",
            "bytes_in,bytes_out",
        ])
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
        .ok()?;
    let mut stdout = child.stdout.take().expect("piped nettop output");
    let mut ready = libc::pollfd {
        fd: stdout.as_raw_fd(),
        events: libc::POLLIN,
        revents: 0,
    };
    let deadline = Instant::now() + Duration::from_secs(1);
    let mut data = Vec::new();
    let mut buf = [0; 8192];
    let complete = loop {
        // Drain stdout while the child runs, even on hosts with more output
        // than fits in a pipe. Bound a stalled probe so CPU/GPU keep updating.
        let left = deadline
            .saturating_duration_since(Instant::now())
            .as_millis() as i32;
        if left <= 0 || unsafe { libc::poll(&mut ready, 1, left) } <= 0 {
            break false;
        }
        match stdout.read(&mut buf) {
            Ok(0) => break true,
            Ok(n) => data.extend_from_slice(&buf[..n]),
            Err(_) => break false,
        }
    };
    if !complete {
        let _ = child.kill();
    }
    let status = child.wait().ok()?;
    if complete && status.success() {
        parse_sample(&String::from_utf8_lossy(&data))
    } else {
        None
    }
}

fn parse_sample(output: &str) -> Option<ProcessTotals> {
    let mut lines = output.lines().filter(|line| !line.trim().is_empty());
    let header = lines.next()?.trim_end_matches(',');
    if !header.ends_with("bytes_in,bytes_out") {
        return None;
    }
    let mut counters = HashMap::new();
    for line in lines {
        // Read from the end: the first field can include a timestamp, commas
        // or periods in the process name. Only the final numeric PID is used.
        let mut fields = line.trim_end_matches(',').rsplitn(3, ',');
        let tx = fields.next()?.trim().parse().ok()?;
        let rx = fields.next()?.trim().parse().ok()?;
        let pid = fields
            .next()?
            .trim_end_matches('"')
            .rsplit_once('.')?
            .1
            .parse()
            .ok()?;
        counters.insert(pid, (rx, tx));
    }
    Some(counters)
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn reads_process_counters_with_optional_timestamp_and_qualified_names() {
        let csv = "time,,bytes_in,bytes_out,\n17:00:00.001,com.apple.WebKit.Networking.123,9100,807,\n17:00:00.001,\"Name, With Comma.345\",0,15,\n";
        let result = parse_sample(csv).unwrap();
        assert_eq!(result[&123], (9100, 807));
        assert_eq!(result[&345], (0, 15));
        assert_eq!(
            parse_sample(",bytes_in,bytes_out,\nFirefox.987,32,12,").unwrap()[&987],
            (32, 12)
        );
        assert_eq!(parse_sample("permission denied"), None);
    }
}
