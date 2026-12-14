//! One system-wide query gives private working set, CPU, and physical-disk
//! counters even for processes that don't permit opening a process handle.
use std::collections::HashMap;
use std::mem::{offset_of, size_of};

use ntapi::ntexapi::{
    NtQuerySystemInformation, SystemProcessInformation, PROCESS_DISK_COUNTERS,
    PROCESS_ENERGY_VALUES, SYSTEM_PROCESS_INFORMATION, SYSTEM_PROCESS_INFORMATION_EXTENSION,
    SYSTEM_THREAD_INFORMATION,
};
use ntapi::winapi::shared::ntstatus::STATUS_INFO_LENGTH_MISMATCH;

use super::ProcessCounters;

/// Live thread -> (owning process, creation time as Windows FILETIME).
/// Only build this index when a working scheduler trace needs it.
pub(super) type Threads = HashMap<u32, (u32, u64)>;

pub(super) fn read(threads: Option<&mut Threads>) -> HashMap<u32, ProcessCounters> {
    let mut buffer = vec![0_u64; 16384];
    loop {
        let mut bytes = 0;
        let capacity = buffer.len() * size_of::<u64>();
        let status = unsafe {
            NtQuerySystemInformation(
                SystemProcessInformation,
                buffer.as_mut_ptr().cast(),
                capacity as u32,
                &mut bytes,
            )
        };
        if status == STATUS_INFO_LENGTH_MISMATCH {
            let needed = (bytes as usize).max(capacity + capacity / 2);
            if needed > 128 * 1024 * 1024 {
                return HashMap::new();
            }
            buffer.resize(needed.div_ceil(size_of::<u64>()), 0);
            continue;
        }
        if status < 0 || bytes as usize > capacity {
            return HashMap::new();
        }
        let data =
            unsafe { std::slice::from_raw_parts(buffer.as_ptr().cast::<u8>(), bytes as usize) };
        return parse(data, threads);
    }
}

fn u32_at(row: &[u8], offset: usize) -> Option<u32> {
    Some(u32::from_ne_bytes(
        row.get(offset..offset + 4)?.try_into().ok()?,
    ))
}
fn u64_at(row: &[u8], offset: usize) -> Option<u64> {
    Some(u64::from_ne_bytes(
        row.get(offset..offset + 8)?.try_into().ok()?,
    ))
}

fn parse(mut data: &[u8], mut owners: Option<&mut Threads>) -> HashMap<u32, ProcessCounters> {
    type Record = SYSTEM_PROCESS_INFORMATION;
    type Extension = SYSTEM_PROCESS_INFORMATION_EXTENSION;
    let mut counters = HashMap::new();
    while data.len() >= offset_of!(Record, Threads) {
        let Some(next) = u32_at(data, offset_of!(Record, NextEntryOffset)) else {
            break;
        };
        let row_len = if next == 0 { data.len() } else { next as usize };
        let Some(row) = data.get(..row_len) else {
            break;
        };
        let Some(threads) = u32_at(row, offset_of!(Record, NumberOfThreads)) else {
            break;
        };
        let Some(ext_offset) = (threads as usize)
            .checked_mul(size_of::<SYSTEM_THREAD_INFORMATION>())
            .and_then(|n| n.checked_add(offset_of!(Record, Threads)))
        else {
            break;
        };
        let extension = row.get(ext_offset..).unwrap_or_default();
        let Some(pid) = u32_at(row, offset_of!(Record, UniqueProcessId)) else {
            break;
        };
        let Some(birth) = u64_at(row, offset_of!(Record, CreateTime)) else {
            break;
        };
        if let (Some(owners), Some(rows)) = (
            owners.as_deref_mut(),
            row.get(offset_of!(Record, Threads)..ext_offset),
        ) {
            type Thread = SYSTEM_THREAD_INFORMATION;
            for thread in rows.as_chunks::<{ size_of::<Thread>() }>().0 {
                let tid = u32_at(thread, offset_of!(Thread, ClientId.UniqueThread));
                let created = u64_at(thread, offset_of!(Thread, CreateTime));
                if let (Some(tid), Some(created)) = (tid, created) {
                    if tid != 0 && created > 0 && created >= birth {
                        owners.insert(tid, (pid, created));
                    }
                }
            }
        }
        let cpu_ms = u64_at(row, offset_of!(Record, KernelTime))
            .zip(u64_at(row, offset_of!(Record, UserTime)))
            .map(|(kernel, user)| kernel.saturating_add(user) / 10_000);
        // The extension's counters reflect I/O reaching a disk. The similarly
        // named transfer counters in Record also include sockets and pipes.
        let disk = offset_of!(Extension, DiskCounters);
        // Energy accounting is a combined, OS-attributed estimate. It can
        // cover fewer bytes than the network interface actually transferred.
        let network = offset_of!(Extension, EnergyValues)
            + offset_of!(PROCESS_ENERGY_VALUES, NetworkTxRxBytes);
        counters.insert(
            pid,
            ProcessCounters {
                birth,
                session_id: u32_at(row, offset_of!(Record, SessionId)).unwrap_or_default(),
                started_at: (birth / 10_000_000).saturating_sub(11_644_473_600) as i64,
                cpu_ms,
                memory: u64_at(row, offset_of!(Record, WorkingSetPrivateSize)),
                read: u64_at(
                    extension,
                    disk + offset_of!(PROCESS_DISK_COUNTERS, BytesRead),
                ),
                write: u64_at(
                    extension,
                    disk + offset_of!(PROCESS_DISK_COUNTERS, BytesWritten),
                ),
                network: u64_at(extension, network),
            },
        );
        if next == 0 {
            break;
        }
        data = &data[row_len..];
    }
    counters
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn reads_physical_disk_counters_after_the_thread_array() {
        type Record = SYSTEM_PROCESS_INFORMATION;
        let extension = offset_of!(Record, Threads) + size_of::<SYSTEM_THREAD_INFORMATION>();
        let mut row = vec![0_u8; extension + size_of::<SYSTEM_PROCESS_INFORMATION_EXTENSION>()];
        let put = |bytes: &mut [u8], offset: usize, value: &[u8]| {
            bytes[offset..offset + value.len()].copy_from_slice(value);
        };
        put(
            &mut row,
            offset_of!(Record, NumberOfThreads),
            &1_u32.to_ne_bytes(),
        );
        put(
            &mut row,
            offset_of!(Record, UniqueProcessId),
            &34_u32.to_ne_bytes(),
        );
        put(
            &mut row,
            offset_of!(Record, ReadTransferCount),
            &999_u64.to_ne_bytes(),
        );
        put(
            &mut row,
            extension + offset_of!(PROCESS_DISK_COUNTERS, BytesRead),
            &75_u64.to_ne_bytes(),
        );
        let thread = offset_of!(Record, Threads);
        let tid = thread + offset_of!(SYSTEM_THREAD_INFORMATION, ClientId.UniqueThread);
        put(&mut row, tid, &42_u32.to_ne_bytes());
        put(
            &mut row,
            thread + offset_of!(SYSTEM_THREAD_INFORMATION, CreateTime),
            &5678_u64.to_ne_bytes(),
        );
        let mut owners = Threads::new();
        let counters = parse(&row, Some(&mut owners));
        assert_eq!(owners[&42], (34, 5678));
        assert_eq!(counters[&34].read, Some(75));
        row.truncate(extension);
        assert_eq!(parse(&row, None)[&34].read, None);
        assert!(parse(&row[..6], None).is_empty());
    }
}
