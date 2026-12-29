use std::collections::HashMap;
use std::ffi::CStr;
use std::ptr;
use std::time::Instant;

use core_foundation::array::CFArray;
use core_foundation::base::{CFType, TCFType};
use core_foundation::dictionary::CFDictionary;
use core_foundation::number::CFNumber;
use core_foundation::string::CFString;
use io_kit_sys::keys::kIOServicePlane;
use io_kit_sys::types::io_object_t;
use io_kit_sys::{
    IOIteratorNext, IOObjectRelease, IORegistryEntryCreateCFProperty, IORegistryEntryGetChildEntry,
    IORegistryEntryGetChildIterator, IORegistryEntryGetName, IORegistryEntryGetRegistryEntryID,
    IOServiceGetMatchingServices, IOServiceMatching,
};

use super::{DiskLoad, GpuLoad};

/// Owns the IOKit reference returned for a service, its child, or an iterator.
struct Object(io_object_t);

impl Drop for Object {
    fn drop(&mut self) {
        unsafe { IOObjectRelease(self.0) };
    }
}

impl Object {
    fn id(&self) -> Option<u64> {
        let mut id = 0;
        (unsafe { IORegistryEntryGetRegistryEntryID(self.0, &mut id) } == 0).then_some(id)
    }

    fn name(&self) -> Option<String> {
        // IORegistryEntryGetName takes an io_name_t (128 bytes).
        let mut name = [0; 128];
        if unsafe { IORegistryEntryGetName(self.0, name.as_mut_ptr()) } != 0 {
            return None;
        }
        let name = unsafe { CStr::from_ptr(name.as_ptr()) };
        Some(name.to_string_lossy().into_owned())
    }

    fn child(&self) -> Option<Self> {
        let mut child = 0;
        (unsafe { IORegistryEntryGetChildEntry(self.0, kIOServicePlane, &mut child) } == 0
            && child != 0)
            .then(|| Self(child))
    }

    fn children(&self) -> Vec<Self> {
        let mut iterator = 0;
        if unsafe { IORegistryEntryGetChildIterator(self.0, kIOServicePlane, &mut iterator) } != 0
            || iterator == 0
        {
            return Vec::new();
        }
        collect(Self(iterator))
    }

    fn property(&self, key: &'static str) -> Option<CFType> {
        let key = CFString::from_static_string(key);
        let value = unsafe {
            IORegistryEntryCreateCFProperty(self.0, key.as_concrete_TypeRef(), ptr::null(), 0)
        };
        (!value.is_null()).then(|| unsafe { CFType::wrap_under_create_rule(value) })
    }

    fn dictionary(&self, key: &'static str) -> Option<CFDictionary> {
        self.property(key)?.downcast_into()
    }
}

fn services(class: &CStr) -> Vec<Object> {
    let mut iterator = 0;
    // GetMatchingServices consumes the matching dictionary on success or error.
    let matching = unsafe { IOServiceMatching(class.as_ptr()) };
    if matching.is_null()
        || unsafe { IOServiceGetMatchingServices(0, matching, &mut iterator) } != 0
        || iterator == 0
    {
        return Vec::new();
    }
    collect(Object(iterator))
}

fn collect(iterator: Object) -> Vec<Object> {
    std::iter::from_fn(|| {
        let service = unsafe { IOIteratorNext(iterator.0) };
        (service != 0).then(|| Object(service))
    })
    .collect()
}

/// The process that opened a GPU client, from "pid 406, WindowServer".
fn creator_pid(creator: &str) -> Option<u32> {
    creator
        .strip_prefix("pid ")?
        .split(',')
        .next()?
        .parse()
        .ok()
}

/// GPU nanoseconds that one client used so far, over all its command queues.
/// Apple silicon drivers publish this; others leave it out.
fn client_gpu_time(client: &Object) -> Option<u64> {
    let usage: CFArray = client.property("AppUsage")?.downcast_into()?;
    let mut total = 0u64;
    for queue in &usage {
        // The array borrows its values; retain before checking the type.
        let queue: CFDictionary = unsafe { CFType::wrap_under_get_rule(*queue) }.downcast_into()?;
        let time = number(&queue, "accumulatedGPUTime")?.to_i64()?;
        total = total.checked_add(u64::try_from(time).ok()?)?;
    }
    Some(total)
}

fn busy_share(nanoseconds: u64, seconds: f64) -> Option<f64> {
    (seconds > 0.0).then(|| (nanoseconds as f64 / 1e7 / seconds).min(100.0))
}

fn number(dict: &CFDictionary, key: &'static str) -> Option<CFNumber> {
    let key = CFString::from_static_string(key);
    let value = dict.find(key.as_CFTypeRef())?;
    // The untyped dictionary borrows its values. Retain the CF object before
    // checking its type because these dictionaries come from hardware drivers.
    unsafe { CFType::wrap_under_get_rule(*value) }.downcast_into()
}

struct DiskCounters {
    time: Instant,
    read: Option<u64>,
    written: Option<u64>,
    /// Nanoseconds summed over all requests.
    request_time: Option<u64>,
}

#[derive(Default)]
pub(super) struct Devices {
    disks: HashMap<u64, DiskCounters>,
    /// GPU time per client of the previous sample, and when that was.
    gpu_clients: HashMap<u64, u64>,
    gpu_sampled: Option<Instant>,
    pub(super) process_gpu: HashMap<u32, f64>,
}

impl Devices {
    pub(super) fn sample(&mut self) -> (Vec<GpuLoad>, Vec<DiskLoad>) {
        let mut gpus = Vec::new();
        let mut gpu_time = HashMap::<u32, u64>::new();
        let previous_clients = std::mem::take(&mut self.gpu_clients);
        let sampled = Instant::now();
        let gpu_elapsed = self
            .gpu_sampled
            .replace(sampled)
            .map(|last| sampled.duration_since(last).as_secs_f64());
        for service in services(c"IOAccelerator") {
            let Some(id) = service.id() else { continue };
            for client in service.children() {
                let Some(client_id) = client.id() else {
                    continue;
                };
                let Some(pid) = client
                    .property("IOUserClientCreator")
                    .and_then(CFType::downcast_into::<CFString>)
                    .and_then(|s| creator_pid(&s.to_string()))
                else {
                    continue;
                };
                let Some(time) = client_gpu_time(&client) else {
                    continue;
                };
                // A client that was not there before did all its work since.
                let before = previous_clients.get(&client_id).copied().unwrap_or(0);
                *gpu_time.entry(pid).or_default() += time.saturating_sub(before);
                self.gpu_clients.insert(client_id, time);
            }
            let model = service
                .property("model")
                .and_then(CFType::downcast_into::<CFString>)
                .map(|s| s.to_string())
                .or_else(|| service.name())
                .unwrap_or_else(|| "GPU".into());
            let stats = service.dictionary("PerformanceStatistics");
            // Discrete GPUs report VRAM. Apple silicon shares system memory
            // and reports what the GPU driver has in use.
            let memory_bytes = stats.as_ref().and_then(|stats| {
                ["vramUsedBytes", "In use system memory"]
                    .iter()
                    .find_map(|key| number(stats, key)?.to_i64())
                    .filter(|bytes| *bytes >= 0)
                    .map(|bytes| bytes as f64)
            });
            let busy_percent = stats.as_ref().and_then(|stats| {
                ["Device Utilization %", "GPU Activity(%)"]
                    .iter()
                    .find_map(|key| {
                        number(stats, key)?
                            .to_f64()
                            .filter(|v| (0.0..=100.0).contains(v))
                    })
            });
            gpus.push(GpuLoad {
                name: format!("{model} ({id:x})"),
                busy_percent,
                memory_bytes,
            });
        }
        gpus.sort_by(|a, b| a.name.cmp(&b.name));
        self.process_gpu = gpu_time
            .into_iter()
            .filter_map(|(pid, time)| Some((pid, busy_share(time, gpu_elapsed?)?)))
            .collect();

        let previous = std::mem::take(&mut self.disks);
        let mut disks = Vec::new();
        for driver in services(c"IOBlockStorageDriver") {
            let Some(id) = driver.id() else { continue };
            let name = driver
                .child()
                .and_then(|media| media.property("BSD Name"))
                .and_then(CFType::downcast_into::<CFString>)
                .map(|s| s.to_string())
                .unwrap_or_else(|| format!("Disk {id:x}"));
            let stats = driver.dictionary("Statistics");
            let bytes = |key| u64::try_from(number(stats.as_ref()?, key)?.to_i64()?).ok();
            let counters = DiskCounters {
                time: Instant::now(),
                read: bytes("Bytes (Read)"),
                written: bytes("Bytes (Write)"),
                request_time: bytes("Total Time (Read)")
                    .zip(bytes("Total Time (Write)"))
                    .and_then(|(read, write)| read.checked_add(write)),
            };
            let rate = |get: fn(&DiskCounters) -> Option<u64>| {
                let old = previous.get(&id)?;
                let elapsed = counters.time.duration_since(old.time).as_secs_f64();
                let delta = get(&counters)?.checked_sub(get(old)?)?;
                (elapsed > 0.0).then_some(delta as f64 / elapsed)
            };
            disks.push(DiskLoad {
                name,
                // An estimate: IOKit only has cumulative time per request.
                // Parallel requests overlap, so a busy disk reads too high
                // and is capped at 100%.
                busy_percent: rate(|c| c.request_time).map(|ns| (ns / 1e7).min(100.0)),
                read_bytes_per_second: rate(|c| c.read),
                write_bytes_per_second: rate(|c| c.written),
            });
            self.disks.insert(id, counters);
        }
        disks.sort_by(|a, b| a.name.cmp(&b.name));
        (gpus, disks)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn reads_the_process_behind_a_gpu_client() {
        assert_eq!(creator_pid("pid 406, WindowServer"), Some(406));
        assert_eq!(creator_pid("pid 12, a, b"), Some(12));
        assert_eq!(creator_pid("WindowServer"), None);
    }

    #[test]
    fn shares_of_time_are_capped() {
        assert_eq!(busy_share(500_000_000, 2.0), Some(25.0));
        assert_eq!(busy_share(5_000_000_000, 2.0), Some(100.0));
        assert_eq!(busy_share(1, 0.0), None);
    }

    #[test]
    fn rates_need_two_samples_and_stay_in_range() {
        let mut devices = Devices::default();
        let (_, disks) = devices.sample();
        assert!(disks.iter().all(|d| d.busy_percent.is_none()));
        assert!(devices.process_gpu.is_empty());
        std::thread::sleep(std::time::Duration::from_millis(200));
        let (_, disks) = devices.sample();
        let shares = disks.iter().filter_map(|d| d.busy_percent);
        for share in shares.chain(devices.process_gpu.values().copied()) {
            assert!((0.0..=100.0).contains(&share));
        }
    }
}
