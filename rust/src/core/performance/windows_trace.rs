use std::io;
use std::os::windows::io::{FromRawHandle, OwnedHandle};
use std::sync::{Arc, Mutex, MutexGuard};
use std::thread::{self, JoinHandle};

use ::windows::core::{GUID, PCWSTR, PWSTR};
use ::windows::Win32::Foundation::{GetLastError, ERROR_ALREADY_EXISTS, ERROR_SUCCESS};
use ::windows::Win32::System::Diagnostics::Etw::*;
use ::windows::Win32::System::Threading::CreateMutexW;

/// Each event source owns an independent, explicitly named trace. System
/// logger flags for CPU scheduling must not replace the network provider.
pub(super) trait Source: Default + Send + 'static {
    const ID: GUID;
    const NAME: PCWSTR;
    const OWNER: PCWSTR;

    fn configure(_properties: &mut EVENT_TRACE_PROPERTIES) {}

    fn enable(_control: CONTROLTRACE_HANDLE) -> bool {
        true
    }

    fn record(&mut self, header: &EVENT_HEADER, cpu: usize, payload: &[u8]);
}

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
    fn start<T: Source>() -> io::Result<Self> {
        // The global named object disappears even on abnormal process exit.
        // Only its exclusive creator may reclaim a trace left by a crashed app.
        let owner = unsafe { CreateMutexW(None, false, T::OWNER) }.map_err(io::Error::other)?;
        let already_owned = unsafe { GetLastError() } == ERROR_ALREADY_EXISTS;
        let owner = unsafe { OwnedHandle::from_raw_handle(owner.0) };
        if already_owned {
            return Err(io::ErrorKind::AlreadyExists.into());
        }
        let mut props = Properties::new();
        props.header.Wnode.Guid = T::ID;
        T::configure(&mut props.header);
        let mut control = CONTROLTRACE_HANDLE::default();
        let mut status = unsafe { StartTraceW(&mut control, T::NAME, &mut props.header) };
        if status == ERROR_ALREADY_EXISTS {
            // A name collision is not proof this is a crashed SpaceMan trace.
            // Query into a separate blank buffer and verify the session GUID.
            let mut existing = Properties::new();
            let query = unsafe {
                ControlTraceW(
                    CONTROLTRACE_HANDLE::default(),
                    T::NAME,
                    &mut existing.header,
                    EVENT_TRACE_CONTROL_QUERY,
                )
            };
            if query != ERROR_SUCCESS || existing.header.Wnode.Guid != T::ID {
                return Err(io::ErrorKind::AlreadyExists.into());
            }
            let _ = unsafe {
                ControlTraceW(
                    CONTROLTRACE_HANDLE::default(),
                    T::NAME,
                    &mut existing.header,
                    EVENT_TRACE_CONTROL_STOP,
                )
            };
            props = Properties::new();
            props.header.Wnode.Guid = T::ID;
            T::configure(&mut props.header);
            status = unsafe { StartTraceW(&mut control, T::NAME, &mut props.header) };
        }
        if status != ERROR_SUCCESS {
            return Err(io::Error::from_raw_os_error(status.0 as i32));
        }
        let session = Self {
            control,
            _owner: owner,
        };
        T::enable(control)
            .then_some(session)
            .ok_or_else(io::Error::last_os_error)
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

pub(super) struct Trace<T> {
    session: Option<Session>,
    consumer: PROCESSTRACE_HANDLE,
    thread: Option<JoinHandle<()>>,
    counters: Arc<Mutex<T>>,
    lost: (u32, u32),
}

impl<T: Source> Trace<T> {
    pub(super) fn start() -> io::Result<Self> {
        let session = Session::start::<T>()?;
        let counters = Arc::new(Mutex::new(T::default()));
        let mut log = EVENT_TRACE_LOGFILEW {
            LoggerName: PWSTR(T::NAME.0 as _),
            Anonymous1: EVENT_TRACE_LOGFILEW_0 {
                ProcessTraceMode: PROCESS_TRACE_MODE_EVENT_RECORD | PROCESS_TRACE_MODE_REAL_TIME,
            },
            Anonymous2: EVENT_TRACE_LOGFILEW_1 {
                EventRecordCallback: Some(event::<T>),
            },
            Context: Arc::as_ptr(&counters) as _,
            ..Default::default()
        };
        let consumer = unsafe { OpenTraceW(&mut log) };
        if consumer.Value == usize::MAX as u64 {
            return Err(io::Error::last_os_error());
        }
        let mut trace = Self {
            session: Some(session),
            consumer,
            thread: None,
            counters,
            lost: (0, 0),
        };
        trace.thread = Some(thread::Builder::new().name("spaceman-etw".into()).spawn(
            move || {
                let _ = unsafe { ProcessTrace(&[consumer], None, None) };
            },
        )?);
        Ok(trace)
    }

    pub(super) fn read(&mut self, action: EVENT_TRACE_CONTROL) -> Option<MutexGuard<'_, T>> {
        if self.thread.as_ref()?.is_finished() {
            return None;
        }
        let mut props = Properties::new();
        let status = unsafe {
            ControlTraceW(
                self.session.as_ref()?.control,
                None,
                &mut props.header,
                action,
            )
        };
        let lost = (props.header.EventsLost, props.header.RealTimeBuffersLost);
        let mut counters = self.counters.lock().ok()?;
        // Never bridge a missing buffer with a made-up CPU interval or network rate.
        if status != ERROR_SUCCESS
            || (action == EVENT_TRACE_CONTROL_QUERY
                && std::mem::replace(&mut self.lost, lost) != lost)
        {
            *counters = T::default();
            return None;
        }
        Some(counters)
    }
}

impl<T> Drop for Trace<T> {
    fn drop(&mut self) {
        // End the session and interrupt the blocking reader before releasing the callback context.
        drop(self.session.take());
        let _ = unsafe { CloseTrace(self.consumer) };
        if let Some(thread) = self.thread.take() {
            let _ = thread.join();
        }
    }
}

unsafe extern "system" fn event<T: Source>(record: *mut EVENT_RECORD) {
    // ETW owns the record and its user data for the duration of this callback.
    let record = unsafe { &*record };
    if record.UserData.is_null() || record.UserContext.is_null() {
        return;
    }
    let cpu = unsafe {
        if u32::from(record.EventHeader.Flags) & EVENT_HEADER_FLAG_PROCESSOR_INDEX != 0 {
            usize::from(record.BufferContext.Anonymous.ProcessorIndex)
        } else {
            usize::from(record.BufferContext.Anonymous.Anonymous.ProcessorNumber)
        }
    };
    let payload = unsafe {
        std::slice::from_raw_parts(record.UserData.cast::<u8>(), record.UserDataLength.into())
    };
    let counters = unsafe { &*record.UserContext.cast::<Mutex<T>>() };
    if let Ok(mut counters) = counters.lock() {
        counters.record(&record.EventHeader, cpu, payload);
    }
}
