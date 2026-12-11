//! Windows performance counters are sampled together so disk rates and GPU
//! engine utilization describe the same interval.
use std::collections::{BTreeMap, HashMap};
use std::mem::size_of;

use windows::core::{w, PCWSTR};
use windows::Win32::Graphics::Dxgi::{
    CreateDXGIFactory1, IDXGIFactory1, DXGI_ADAPTER_FLAG_SOFTWARE,
};
use windows::Win32::System::Performance::{
    PdhAddEnglishCounterW, PdhCloseQuery, PdhCollectQueryData, PdhGetFormattedCounterArrayW,
    PdhOpenQueryW, PDH_CSTATUS_NEW_DATA, PDH_CSTATUS_VALID_DATA, PDH_FMT_COUNTERVALUE_ITEM_W,
    PDH_FMT_DOUBLE, PDH_HCOUNTER, PDH_HQUERY, PDH_MORE_DATA,
};

use super::{DiskLoad, GpuLoad};

#[derive(Default)]
pub(super) struct Devices {
    query: Option<Query>,
    pub(super) process_gpu: HashMap<u32, f64>,
}

impl Devices {
    pub(super) fn sample(&mut self) -> (Vec<GpuLoad>, Vec<DiskLoad>) {
        self.process_gpu.clear();
        if self.query.is_none() {
            self.query = Query::open();
        }
        let Some(query) = &mut self.query else {
            return Default::default();
        };
        // Rate counters need two consecutive successful collections.
        if unsafe { PdhCollectQueryData(query.handle) } != 0 {
            query.primed = false;
            return Default::default();
        }
        if !std::mem::replace(&mut query.primed, true) {
            return Default::default();
        }

        let (gpus, process_gpu) = gpu_loads(values(query.gpu), &query.adapter_names);
        self.process_gpu = process_gpu;
        let mut disks = BTreeMap::new();
        for (counter, metric) in [(query.idle, 0), (query.read, 1), (query.write, 2)] {
            for (name, value) in values(counter) {
                if !name.eq_ignore_ascii_case("_Total") {
                    disks.entry(name).or_insert([None; 3])[metric] = value;
                }
            }
        }
        let disks = disks
            .into_iter()
            .map(|(name, [idle, read, write])| DiskLoad {
                name: format!("Disk {name}"),
                busy_percent: idle.map(|percent| (100.0 - percent).clamp(0.0, 100.0)),
                read_bytes_per_second: read,
                write_bytes_per_second: write,
            })
            .collect();
        (gpus, disks)
    }
}

struct Query {
    handle: PDH_HQUERY,
    gpu: PDH_HCOUNTER,
    idle: PDH_HCOUNTER,
    read: PDH_HCOUNTER,
    write: PDH_HCOUNTER,
    adapter_names: BTreeMap<u64, Option<String>>,
    primed: bool,
}

// The OS query and its counter handles are not thread-affine. Sampling and
// destruction require exclusive ownership, even if the sampler changes threads.
unsafe impl Send for Query {}

impl Query {
    fn open() -> Option<Self> {
        let mut handle = PDH_HQUERY::default();
        if unsafe { PdhOpenQueryW(None, 0, &mut handle) } != 0 {
            return None;
        }
        let add = |path: PCWSTR| {
            let mut counter = PDH_HCOUNTER::default();
            if unsafe { PdhAddEnglishCounterW(handle, path, 0, &mut counter) } == 0 {
                counter
            } else {
                PDH_HCOUNTER::default()
            }
        };
        Some(Self {
            handle,
            gpu: add(w!(r"\GPU Engine(*)\Utilization Percentage")),
            idle: add(w!(r"\PhysicalDisk(*)\% Idle Time")),
            read: add(w!(r"\PhysicalDisk(*)\Disk Read Bytes/sec")),
            write: add(w!(r"\PhysicalDisk(*)\Disk Write Bytes/sec")),
            adapter_names: adapter_names(),
            primed: false,
        })
    }
}

impl Drop for Query {
    fn drop(&mut self) {
        // Closing the query also releases all counters added to it.
        unsafe { PdhCloseQuery(self.handle) };
    }
}

fn values(counter: PDH_HCOUNTER) -> Vec<(String, Option<f64>)> {
    if counter.is_invalid() {
        return Vec::new();
    }
    let mut bytes = 0;
    let mut count = 0;
    let read = |size: &mut u32, count: &mut u32, buffer| unsafe {
        PdhGetFormattedCounterArrayW(counter, PDH_FMT_DOUBLE, size, count, buffer)
    };
    if read(&mut bytes, &mut count, None) != PDH_MORE_DATA {
        return Vec::new();
    }
    // PDH writes item structures followed by their UTF-16 instance names into
    // this single buffer. Allocating in items provides the alignment it expects.
    let len = (bytes as usize).div_ceil(size_of::<PDH_FMT_COUNTERVALUE_ITEM_W>());
    let mut buffer = vec![PDH_FMT_COUNTERVALUE_ITEM_W::default(); len];
    if read(&mut bytes, &mut count, Some(buffer.as_mut_ptr())) != 0 {
        return Vec::new();
    }

    buffer
        .iter()
        .take(count as usize)
        .filter_map(|item| {
            if item.szName.is_null() {
                return None;
            }
            // A successful PDH call returns terminated names inside the buffer.
            let name = String::from_utf16_lossy(unsafe { item.szName.as_wide() });
            let value = match item.FmtValue.CStatus {
                PDH_CSTATUS_NEW_DATA | PDH_CSTATUS_VALID_DATA => {
                    let value = unsafe { item.FmtValue.Anonymous.doubleValue };
                    (value.is_finite() && value >= 0.0).then_some(value)
                }
                _ => None,
            };
            Some((name, value))
        })
        .collect()
}

fn adapter_names() -> BTreeMap<u64, Option<String>> {
    let mut names = BTreeMap::new();
    let Ok(factory) = (unsafe { CreateDXGIFactory1::<IDXGIFactory1>() }) else {
        return names;
    };
    for index in 0.. {
        let Ok(adapter) = (unsafe { factory.EnumAdapters1(index) }) else {
            break;
        };
        if let Ok(desc) = unsafe { adapter.GetDesc1() } {
            let end = desc
                .Description
                .iter()
                .position(|&ch| ch == 0)
                .unwrap_or(desc.Description.len());
            let description = String::from_utf16_lossy(&desc.Description[..end]);
            let luid = ((desc.AdapterLuid.HighPart as u64) << 32) | desc.AdapterLuid.LowPart as u64;
            // Software rasterizers run on the CPU and also expose GPU Engine counters.
            let hardware = desc.Flags & DXGI_ADAPTER_FLAG_SOFTWARE.0 as u32 == 0;
            names.insert(
                luid,
                hardware.then(|| format!("GPU {index} · {description}")),
            );
        }
    }
    names
}

// GPU Engine exposes one instance per process per engine. Processes share an
// engine's time, while independent engines can run concurrently. Like Task
// Manager, report the busiest engine on each physical GPU.
fn gpu_loads(
    counters: Vec<(String, Option<f64>)>,
    names: &BTreeMap<u64, Option<String>>,
) -> (Vec<GpuLoad>, HashMap<u32, f64>) {
    let mut processes = HashMap::<u32, f64>::new();
    let mut adapters = BTreeMap::<_, BTreeMap<u32, f64>>::new();
    for (name, value) in counters {
        if let Some((pid, luid, physical, engine)) = engine_id(&name) {
            if matches!(names.get(&luid), Some(None)) {
                continue;
            }
            let engines = adapters.entry((luid, physical)).or_default();
            if let Some(value) = value {
                *engines.entry(engine).or_default() += value;
                let busy = processes.entry(pid).or_default();
                *busy = busy.max(value.min(100.0));
            }
        }
    }
    let gpus = adapters
        .into_iter()
        .map(|((luid, physical), engines)| {
            let mut name = names
                .get(&luid)
                .and_then(Clone::clone)
                .unwrap_or_else(|| format!("GPU {luid:x}"));
            if physical != 0 {
                name.push_str(&format!(" · device {physical}"));
            }
            GpuLoad {
                name,
                busy_percent: engines.into_values().reduce(f64::max).map(|p| p.min(100.0)),
            }
        })
        .collect();
    (gpus, processes)
}

fn engine_id(instance: &str) -> Option<(u32, u64, u32, u32)> {
    let (pid, adapter) = instance.split_once("_luid_")?;
    let (luid, rest) = adapter.split_once("_phys_")?;
    let (physical, rest) = rest.split_once("_eng_")?;
    let (engine, _) = rest.split_once("_engtype_")?;
    let (high, low) = luid.split_once('_')?;
    let hex = |s: &str| u32::from_str_radix(s.strip_prefix("0x")?, 16).ok();
    Some((
        pid.strip_prefix("pid_")?.parse().ok()?,
        ((hex(high)? as u64) << 32) | hex(low)? as u64,
        physical.parse().ok()?,
        engine.parse().ok()?,
    ))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn sums_processes_per_engine_then_uses_the_busiest_engine_of_each_gpu() {
        let instance = |pid, adapter, engine| {
            format!("pid_{pid}_luid_0x00000000_0x{adapter:08x}_phys_0_eng_{engine}_engtype_3D")
        };
        let (gpus, processes) = gpu_loads(
            vec![
                (instance(1, 10, 0), Some(55.0)),
                (instance(2, 10, 0), Some(30.0)),
                (instance(1, 10, 1), Some(40.0)),
                (instance(1, 11, 0), None),
                (instance(1, 12, 0), Some(100.0)),
                ("unrecognized".into(), Some(99.0)),
            ],
            &BTreeMap::from([(10, Some("GPU 0 · Test".into())), (12, None)]),
        );
        assert_eq!(processes.get(&1), Some(&55.0));
        assert_eq!(processes.get(&2), Some(&30.0));
        assert_eq!(gpus.len(), 2);
        assert_eq!(gpus[0].name, "GPU 0 · Test");
        assert_eq!(gpus[0].busy_percent, Some(85.0));
        assert_eq!(gpus[1].busy_percent, None);
    }
}
