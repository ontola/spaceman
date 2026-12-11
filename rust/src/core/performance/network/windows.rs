//! Receive/transmit bytes from the Windows Kernel-Network provider. Only PID,
//! direction and transfer size enter the sample history.
use std::collections::HashMap;
use std::os::windows::io::{FromRawHandle, OwnedHandle};
use std::sync::{Arc, Mutex};
use std::thread::{self, JoinHandle};

use ::windows::core::{w, GUID, PCWSTR, PWSTR};
use ::windows::Win32::Foundation::{GetLastError, ERROR_ALREADY_EXISTS, ERROR_SUCCESS};
use ::windows::Win32::System::Diagnostics::Etw::*;
use ::windows::Win32::System::Threading::CreateMutexW;

const PROVIDER: GUID = GUID::from_u128(0x7dd42a49_5329_4832_8dfd_43d979153a88);
const NAME: PCWSTR = w!("SpaceMan-Network-Activity");
type Counters = Mutex<HashMap<u32, (u64, u64)>>;

#[repr(C)]
struct Properties {
    header: EVENT_TRACE_PROPERTIES,
    // Output space for the session name when querying/stopping by handle.
    name: [u16; 128],
}

impl Properties {
    fn new() -> Self {
        let header = EVENT_TRACE_PROPERTIES {
            Wnode: WNODE_HEADER {
                BufferSize: size_of::<Self>() as u32,
                Flags: WNODE_FLAG_TRACED_GUID,
                ClientContext: 1,
                ..Default::default()
            },
            LogFileMode: EVENT_TRACE_REAL_TIME_MODE | EVENT_TRACE_NO_PER_PROCESSOR_BUFFERING,
            MinimumBuffers: 4,
            MaximumBuffers: 16,
            FlushTimer: 1,
            LoggerNameOffset: size_of::<EVENT_TRACE_PROPERTIES>() as u32,
            ..Default::default()
        };
        Self {
            header,
            name: [0; 128],
        }
    }
}

struct Session {
    control: CONTROLTRACE_HANDLE,
    _owner: OwnedHandle,
}

impl Session {
    fn start() -> Option<Self> {
        // The global named object disappears even on abnormal process exit.
        // Only its exclusive creator may reclaim a trace left by a crashed app.
        let owner =
            unsafe { CreateMutexW(None, false, w!("Global\\SpaceMan-Network-Activity-Owner")) }
                .ok()?;
        let already_owned = unsafe { GetLastError() } == ERROR_ALREADY_EXISTS;
        let owner = unsafe { OwnedHandle::from_raw_handle(owner.0) };
        if already_owned {
            return None;
        }
        let mut props = Properties::new();
        let mut control = CONTROLTRACE_HANDLE::default();
        let mut status = unsafe { StartTraceW(&mut control, NAME, &mut props.header) };
        if status == ERROR_ALREADY_EXISTS {
            let _ = unsafe {
                ControlTraceW(
                    CONTROLTRACE_HANDLE::default(),
                    NAME,
                    &mut props.header,
                    EVENT_TRACE_CONTROL_STOP,
                )
            };
            props = Properties::new();
            status = unsafe { StartTraceW(&mut control, NAME, &mut props.header) };
        }
        if status != ERROR_SUCCESS {
            return None;
        }
        let session = Self {
            control,
            _owner: owner,
        };
        let enabled = unsafe {
            EnableTraceEx2(
                control,
                &PROVIDER,
                EVENT_CONTROL_CODE_ENABLE_PROVIDER.0,
                TRACE_LEVEL_INFORMATION as u8,
                0x10 | 0x20,
                0,
                1000,
                None,
            )
        };
        (enabled == ERROR_SUCCESS).then_some(session)
    }
}

impl Drop for Session {
    fn drop(&mut self) {
        let _ = unsafe {
            ControlTraceW(
                self.control,
                None,
                &mut Properties::new().header,
                EVENT_TRACE_CONTROL_STOP,
            )
        };
    }
}

pub(super) struct Trace {
    session: Option<Session>,
    consumer: PROCESSTRACE_HANDLE,
    thread: Option<JoinHandle<()>>,
    counters: Arc<Counters>,
    lost: (u32, u32),
}

impl Trace {
    pub(super) fn start() -> Option<Self> {
        let session = Session::start()?;
        let counters = Arc::new(Counters::default());
        let mut log = EVENT_TRACE_LOGFILEW {
            LoggerName: PWSTR(NAME.0 as _),
            Anonymous1: EVENT_TRACE_LOGFILEW_0 {
                ProcessTraceMode: PROCESS_TRACE_MODE_EVENT_RECORD | PROCESS_TRACE_MODE_REAL_TIME,
            },
            Anonymous2: EVENT_TRACE_LOGFILEW_1 {
                EventRecordCallback: Some(event),
            },
            Context: Arc::as_ptr(&counters) as _,
            ..Default::default()
        };
        let consumer = unsafe { OpenTraceW(&mut log) };
        if consumer.Value == usize::MAX as u64 {
            return None;
        }
        let mut trace = Self {
            session: Some(session),
            consumer,
            thread: None,
            counters,
            lost: (0, 0),
        };
        trace.thread = Some(
            thread::Builder::new()
                .name("spaceman-network".into())
                .spawn(move || {
                    let _ = unsafe { ProcessTrace(&[consumer], None, None) };
                })
                .ok()?,
        );
        Some(trace)
    }

    pub(super) fn take_bytes(&mut self) -> Option<HashMap<u32, (u64, u64)>> {
        if self.thread.as_ref()?.is_finished() {
            return None;
        }
        let bytes = std::mem::take(&mut *self.counters.lock().ok()?);
        let mut props = Properties::new();
        if unsafe {
            ControlTraceW(
                self.session.as_ref()?.control,
                None,
                &mut props.header,
                EVENT_TRACE_CONTROL_QUERY,
            )
        } != ERROR_SUCCESS
        {
            return None;
        }
        // Missing events invalidate this interval, but the next interval can recover.
        let lost = (props.header.EventsLost, props.header.RealTimeBuffersLost);
        (std::mem::replace(&mut self.lost, lost) == lost).then_some(bytes)
    }
}

impl Drop for Trace {
    fn drop(&mut self) {
        // End the session and interrupt the blocking reader before releasing the callback context.
        drop(self.session.take());
        let _ = unsafe { CloseTrace(self.consumer) };
        if let Some(thread) = self.thread.take() {
            let _ = thread.join();
        }
    }
}

unsafe extern "system" fn event(record: *mut EVENT_RECORD) {
    // ETW owns the record and its user data for the duration of this callback.
    let record = unsafe { &*record };
    let descriptor = &record.EventHeader.EventDescriptor;
    if record.EventHeader.ProviderId != PROVIDER
        || descriptor.Version != 0
        || record.UserData.is_null()
        || record.UserContext.is_null()
        || record.UserDataLength < 8
    {
        return;
    }
    let payload = unsafe {
        std::slice::from_raw_parts(record.UserData.cast::<u8>(), record.UserDataLength.into())
    };
    let Some((pid, bytes, receive)) = transfer(descriptor.Id, payload) else {
        return;
    };
    let counters = unsafe { &*record.UserContext.cast::<Counters>() };
    if let Ok(mut counters) = counters.lock() {
        let (rx, tx) = counters.entry(pid).or_default();
        let value = if receive { rx } else { tx };
        *value = value.saturating_add(u64::from(bytes));
    }
}

// In the version-0 manifests for TCP/UDP IPv4/IPv6 the first two ULONGs
// are the owning PID and transfer size. The event header PID can be System.
fn transfer(id: u16, payload: &[u8]) -> Option<(u32, u32, bool)> {
    let receive = match id {
        10 | 26 | 42 | 58 => false,
        11 | 27 | 43 | 59 => true,
        _ => return None,
    };
    let pid = u32::from_le_bytes(payload.get(..4)?.try_into().ok()?);
    let bytes = u32::from_le_bytes(payload.get(4..8)?.try_into().ok()?);
    Some((pid, bytes, receive))
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn attributes_only_tcp_udp_send_and_receive_events() {
        let bytes = [42, 0, 0, 0, 0x40, 0x1f, 0, 0];
        for id in [10, 26, 42, 58] {
            assert_eq!(transfer(id, &bytes), Some((42, 8000, false)));
        }
        for id in [11, 27, 43, 59] {
            assert_eq!(transfer(id, &bytes), Some((42, 8000, true)));
        }
        assert!(transfer(12, &bytes).is_none());
        assert!(transfer(10, &bytes[..6]).is_none());
    }
}
