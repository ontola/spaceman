use std::collections::HashMap;
use std::ffi::CStr;
use std::ptr;
use std::time::Instant;

use core_foundation::base::{CFType, TCFType};
use core_foundation::dictionary::CFDictionary;
use core_foundation::number::CFNumber;
use core_foundation::string::CFString;
use io_kit_sys::keys::kIOServicePlane;
use io_kit_sys::types::io_object_t;
use io_kit_sys::{
    IOIteratorNext, IOObjectRelease, IORegistryEntryCreateCFProperty, IORegistryEntryGetChildEntry,
    IORegistryEntryGetName, IORegistryEntryGetRegistryEntryID, IOServiceGetMatchingServices,
    IOServiceMatching,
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
    let iterator = Object(iterator);
    std::iter::from_fn(|| {
        let service = unsafe { IOIteratorNext(iterator.0) };
        (service != 0).then(|| Object(service))
    })
    .collect()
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
}

#[derive(Default)]
pub(super) struct Devices {
    disks: HashMap<u64, DiskCounters>,
}

impl Devices {
    pub(super) fn sample(&mut self) -> (Vec<GpuLoad>, Vec<DiskLoad>) {
        let mut gpus = Vec::new();
        for service in services(c"IOAccelerator") {
            let Some(id) = service.id() else { continue };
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
            };
            let rate = |get: fn(&DiskCounters) -> Option<u64>| {
                let old = previous.get(&id)?;
                let elapsed = counters.time.duration_since(old.time).as_secs_f64();
                let delta = get(&counters)?.checked_sub(get(old)?)?;
                (elapsed > 0.0).then_some(delta as f64 / elapsed)
            };
            disks.push(DiskLoad {
                name,
                // IOKit exposes cumulative per-request times. Parallel requests
                // overlap, so their sum cannot measure a disk's busy percentage.
                busy_percent: None,
                read_bytes_per_second: rate(|c| c.read),
                write_bytes_per_second: rate(|c| c.written),
            });
            self.disks.insert(id, counters);
        }
        disks.sort_by(|a, b| a.name.cmp(&b.name));
        (gpus, disks)
    }
}
