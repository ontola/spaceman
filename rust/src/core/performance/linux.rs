use std::collections::{BTreeMap, HashMap};
use std::fs;
use std::path::Path;
use std::time::Instant;

#[cfg(target_os = "linux")]
use nvml_wrapper::enums::device::UsedGpuMemory;

use super::{DiskLoad, GpuLoad};

#[derive(Default)]
pub(super) struct Devices {
    disks: HashMap<String, DiskCounters>,
    #[cfg(target_os = "linux")]
    nvml: std::sync::OnceLock<Option<nvml_wrapper::Nvml>>,
    #[cfg(target_os = "linux")]
    last_gpu_sample_us: Option<u64>,
    #[cfg(target_os = "linux")]
    pub(super) process_gpu: HashMap<u32, f64>,
    #[cfg(target_os = "linux")]
    pub(super) process_gpu_memory: HashMap<u32, u64>,
}

struct DiskCounters {
    time: Instant,
    sectors_read: u64,
    sectors_written: u64,
    busy_ms: u64,
}

impl DiskCounters {
    // The block layer counts sectors in fixed 512-byte units, including on 4K disks.
    fn parse(stat: &str, time: Instant) -> Option<Self> {
        let mut fields = stat.split_whitespace();
        Some(Self {
            time,
            sectors_read: fields.nth(2)?.parse().ok()?,
            sectors_written: fields.nth(3)?.parse().ok()?,
            busy_ms: fields.nth(2)?.parse().ok()?,
        })
    }

    fn load(&self, name: String, previous: Option<&Self>) -> DiskLoad {
        let rate = |value: u64, old: fn(&Self) -> u64| {
            let previous = previous?;
            let elapsed = self.time.duration_since(previous.time).as_secs_f64();
            let delta = value.checked_sub(old(previous))?;
            (elapsed > 0.0).then_some(delta as f64 / elapsed)
        };
        DiskLoad {
            name,
            read_bytes_per_second: rate(self.sectors_read, |p| p.sectors_read).map(|v| v * 512.0),
            write_bytes_per_second: rate(self.sectors_written, |p| p.sectors_written)
                .map(|v| v * 512.0),
            busy_percent: rate(self.busy_ms, |p| p.busy_ms).map(|v| (v / 10.0).min(100.0)),
        }
    }
}

impl Devices {
    pub(super) fn sample(&mut self) -> (Vec<GpuLoad>, Vec<DiskLoad>) {
        let gpus = drm_gpus(Path::new("/sys/class/drm"));
        #[cfg(target_os = "linux")]
        let mut gpus = gpus;
        #[cfg(target_os = "linux")]
        let previous_timestamp = {
            self.process_gpu.clear();
            self.process_gpu_memory.clear();
            let now = std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .ok()
                .map(|d| d.as_micros() as u64);
            std::mem::replace(&mut self.last_gpu_sample_us, now)
        };
        #[cfg(target_os = "linux")]
        if let Some(nvml) = self.nvml.get_or_init(|| nvml_wrapper::Nvml::init().ok()) {
            for index in 0..nvml.device_count().unwrap_or_default() {
                let Ok(device) = nvml.device_by_index(index) else {
                    continue;
                };
                if let Some(previous) = previous_timestamp {
                    if let Ok(samples) = device.process_utilization_stats(previous) {
                        // Each NVML sample is a short driver-defined window. Keep
                        // the newest observation per PID on this adapter.
                        let mut latest = HashMap::new();
                        for s in samples {
                            let busy = [s.sm_util, s.enc_util, s.dec_util]
                                .into_iter()
                                .filter(|v| *v <= 100)
                                .max();
                            if let Some(busy) = busy {
                                let observation = latest.entry(s.pid).or_insert((0, 0));
                                if s.timestamp > observation.0 {
                                    *observation = (s.timestamp, busy);
                                }
                            }
                        }
                        for (pid, (_, busy)) in latest {
                            let load = self.process_gpu.entry(pid).or_default();
                            *load = load.max(f64::from(busy));
                        }
                    }
                }
                // A process using both graphics and compute appears in both
                // lists with the same allocation, so take the larger reading.
                let mut memory = HashMap::<u32, u64>::new();
                let running = [
                    device.running_graphics_processes(),
                    device.running_compute_processes(),
                ];
                for process in running.into_iter().flatten().flatten() {
                    if let UsedGpuMemory::Used(bytes) = process.used_gpu_memory {
                        let used = memory.entry(process.pid).or_default();
                        *used = (*used).max(bytes);
                    }
                }
                for (pid, bytes) in memory {
                    *self.process_gpu_memory.entry(pid).or_default() += bytes;
                }
                let pci = device.pci_info().ok().map(|pci| pci_key(&pci.bus_id));
                let key = pci.unwrap_or_else(|| format!("NVIDIA {index}"));
                let model = device.name().unwrap_or_else(|_| "NVIDIA GPU".into());
                let load = device
                    .utilization_rates()
                    .ok()
                    .map(|r| f64::from(r.gpu))
                    .filter(|v| *v <= 100.0);
                let busy_percent = load.or_else(|| gpus.get(&key)?.busy_percent);
                let memory_bytes = device
                    .memory_info()
                    .ok()
                    .map(|m| m.used as f64)
                    .or_else(|| gpus.get(&key)?.memory_bytes);
                let name = format!("{model} ({key})");
                gpus.insert(
                    key,
                    GpuLoad {
                        name,
                        busy_percent,
                        memory_bytes,
                    },
                );
            }
        }
        let mut gpus: Vec<_> = gpus.into_values().collect();
        gpus.sort_by(|a, b| a.name.cmp(&b.name));
        (gpus, self.sample_disks(Path::new("/sys/block")))
    }

    fn sample_disks(&mut self, root: &Path) -> Vec<DiskLoad> {
        let previous = std::mem::take(&mut self.disks);
        let mut disks = Vec::new();
        let Ok(entries) = fs::read_dir(root) else {
            return disks;
        };
        for entry in entries.flatten() {
            let path = entry.path();
            // /sys/block contains only whole devices. Exclude software devices
            // such as loop, dm and md to avoid counting the same I/O twice.
            if !path.join("device").exists() {
                continue;
            }
            let name = entry.file_name().to_string_lossy().into_owned();
            let Some(counters) = fs::read_to_string(path.join("stat"))
                .ok()
                .and_then(|s| DiskCounters::parse(&s, Instant::now()))
            else {
                continue;
            };
            // diskseq changes when the kernel reuses a name after hot unplug.
            let seq = fs::read_to_string(path.join("diskseq")).unwrap_or_default();
            let key = format!("{name}/{}", seq.trim());
            disks.push(counters.load(name, previous.get(&key)));
            self.disks.insert(key, counters);
        }
        disks.sort_by(|a, b| a.name.cmp(&b.name));
        disks
    }
}

fn drm_gpus(root: &Path) -> BTreeMap<String, GpuLoad> {
    let mut gpus = BTreeMap::new();
    let Ok(entries) = fs::read_dir(root) else {
        return gpus;
    };
    for entry in entries.flatten() {
        let card = entry.file_name().to_string_lossy().into_owned();
        if card
            .strip_prefix("card")
            .is_none_or(|n| n.parse::<u32>().is_err())
        {
            continue;
        }
        let device = entry.path().join("device");
        let uevent = fs::read_to_string(device.join("uevent")).unwrap_or_default();
        let key = uevent
            .lines()
            .find_map(|s| s.strip_prefix("PCI_SLOT_NAME="))
            .map(pci_key)
            .unwrap_or_else(|| card.clone());
        let vendor = fs::read_to_string(device.join("vendor")).unwrap_or_default();
        let model = fs::read_to_string(device.join("product_name")).unwrap_or_default();
        let model = match model.trim() {
            "" => match vendor.trim() {
                "0x1002" => "AMD GPU",
                "0x8086" => "Intel GPU",
                "0x10de" => "NVIDIA GPU",
                _ => "GPU",
            },
            model => model,
        };
        let busy_percent = fs::read_to_string(device.join("gpu_busy_percent"))
            .ok()
            .and_then(|s| s.trim().parse::<f64>().ok())
            .filter(|v| (0.0..=100.0).contains(v));
        // amdgpu reports VRAM in use. Other drivers expose no such file.
        let memory_bytes = fs::read_to_string(device.join("mem_info_vram_used"))
            .ok()
            .and_then(|s| s.trim().parse::<u64>().ok())
            .map(|bytes| bytes as f64);
        gpus.insert(
            key,
            GpuLoad {
                name: format!("{model} ({card})"),
                busy_percent,
                memory_bytes,
            },
        );
    }
    gpus
}

// NVML pads the PCI domain to eight hex digits. Sysfs uses four.
fn pci_key(bus_id: &str) -> String {
    if let Some((domain, address)) = bus_id.split_once(':') {
        if let Ok(domain) = u32::from_str_radix(domain, 16) {
            return format!("{domain:04x}:{}", address.to_ascii_lowercase());
        }
    }
    bus_id.to_owned()
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::Duration;

    #[test]
    fn disk_rates_use_elapsed_time_and_distinguish_reset_from_idle() {
        let time = Instant::now();
        let a = DiskCounters::parse("1 2 100 4 5 6 50 8 9 10 11", time).unwrap();
        assert_eq!(a.load("sda".into(), None).busy_percent, None);
        let b = DiskCounters::parse("1 2 104 4 5 6 50 8 9 510 11", time + Duration::from_secs(2))
            .unwrap();
        let load = b.load("sda".into(), Some(&a));
        assert_eq!(load.read_bytes_per_second, Some(1024.0));
        assert_eq!(load.write_bytes_per_second, Some(0.0));
        assert_eq!(load.busy_percent, Some(25.0));
        let c =
            DiskCounters::parse("1 2 0 4 5 6 0 8 9 0 11", time + Duration::from_secs(3)).unwrap();
        assert_eq!(c.load("sda".into(), Some(&b)).busy_percent, None);
        assert!(DiskCounters::parse("0 1 2", time).is_none());
    }

    #[test]
    fn disk_enumeration_ignores_virtual_drives_and_rebaselines_replacements() {
        let root = tempfile::tempdir().unwrap();
        let physical = root.path().join("sda");
        let virtual_disk = root.path().join("dm-0");
        fs::create_dir_all(physical.join("device")).unwrap();
        fs::create_dir(&virtual_disk).unwrap();
        for path in [&physical, &virtual_disk] {
            fs::write(path.join("stat"), "1 2 3 4 5 6 7 8 9 10 11").unwrap();
        }
        fs::write(physical.join("diskseq"), "11").unwrap();
        let mut sampler = Devices::default();
        let loads = sampler.sample_disks(root.path());
        assert_eq!(loads.len(), 1);
        assert_eq!(loads[0].name, "sda");
        assert_eq!(loads[0].read_bytes_per_second, None);
        fs::write(physical.join("diskseq"), "12").unwrap();
        assert_eq!(sampler.sample_disks(root.path())[0].busy_percent, None);
    }

    #[test]
    fn drm_ignores_connector_nodes_and_invalid_percentages() {
        let root = tempfile::tempdir().unwrap();
        for (card, percent) in [("card0", "33"), ("card1", "101"), ("card0-DP-1", "82")] {
            let device = root.path().join(card).join("device");
            fs::create_dir_all(&device).unwrap();
            fs::write(device.join("gpu_busy_percent"), percent).unwrap();
        }
        let card0 = root.path().join("card0").join("device");
        fs::write(card0.join("mem_info_vram_used"), "1048576\n").unwrap();
        let gpus = drm_gpus(root.path());
        assert_eq!(gpus.len(), 2);
        assert_eq!(gpus["card0"].busy_percent, Some(33.0));
        assert_eq!(gpus["card1"].busy_percent, None);
        assert_eq!(gpus["card0"].memory_bytes, Some(1048576.0));
        assert_eq!(gpus["card1"].memory_bytes, None);
        assert_eq!(pci_key("00000000:0A:00.0"), "0000:0a:00.0");
    }
}
