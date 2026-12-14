//! Receive/transmit bytes from the Windows Kernel-Network provider. Only PID,
//! direction and transfer size enter the sample history.
use super::super::windows_trace;
use ::windows::core::{w, GUID, PCWSTR};
use ::windows::Win32::Foundation::ERROR_SUCCESS;
use ::windows::Win32::System::Diagnostics::Etw::*;
use std::collections::HashMap;

const PROVIDER: GUID = GUID::from_u128(0x7dd42a49_5329_4832_8dfd_43d979153a88);
#[derive(Default)]
pub(super) struct Traffic(HashMap<u32, (u64, u64)>);

pub(super) type Trace = windows_trace::Trace<Traffic>;

impl windows_trace::Source for Traffic {
    const ID: GUID = GUID::from_u128(0x95150d59_e5c6_48fd_8c76_72059e3add7f);
    const NAME: PCWSTR = w!("SpaceMan-Network-Activity");
    const OWNER: PCWSTR = w!("Global\\SpaceMan-Network-Activity-Owner");

    fn enable(control: CONTROLTRACE_HANDLE) -> bool {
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
        enabled == ERROR_SUCCESS
    }

    fn record(&mut self, header: &EVENT_HEADER, _cpu: usize, payload: &[u8]) {
        let descriptor = &header.EventDescriptor;
        if header.ProviderId != PROVIDER || descriptor.Version != 0 {
            return;
        }
        let Some((pid, bytes, receive)) = transfer(descriptor.Id, payload) else {
            return;
        };
        let (rx, tx) = self.0.entry(pid).or_default();
        let value = if receive { rx } else { tx };
        *value = value.saturating_add(u64::from(bytes));
    }
}

impl Trace {
    pub(super) fn take_bytes(&mut self) -> Option<HashMap<u32, (u64, u64)>> {
        Some(std::mem::take(&mut self.read(EVENT_TRACE_CONTROL_QUERY)?.0))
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
