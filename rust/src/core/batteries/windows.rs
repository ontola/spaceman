//! Windows keeps the level of a Bluetooth accessory as a device property,
//! the same one Settings shows. Accessories on their own 2.4 GHz dongle are
//! unknown to Windows; for those we ask the dongle in the vendor's protocol:
//! Cooler Master's for the MM712, and Logitech HID++ (see `hidpp`).

use std::collections::HashSet;

use windows::core::{GUID, PCWSTR};
use windows::Win32::Devices::DeviceAndDriverInstallation::{
    CM_Get_Device_Interface_ListW, CM_Get_Device_Interface_List_SizeW,
    SetupDiDestroyDeviceInfoList, SetupDiEnumDeviceInfo, SetupDiGetClassDevsW,
    SetupDiGetDevicePropertyW, CM_GET_DEVICE_INTERFACE_LIST_PRESENT, CR_SUCCESS, DIGCF_ALLCLASSES,
    DIGCF_PRESENT, HDEVINFO, SP_DEVINFO_DATA,
};
use windows::Win32::Devices::HumanInterfaceDevice::{
    HidD_FreePreparsedData, HidD_GetHidGuid, HidD_GetPreparsedData, HidP_GetCaps, HIDP_CAPS,
    PHIDP_PREPARSED_DATA,
};
use windows::Win32::Devices::Properties::{DEVPROPTYPE, DEVPROP_TYPE_BOOLEAN, DEVPROP_TYPE_BYTE};
use windows::Win32::Foundation::{
    CloseHandle, DEVPROPKEY, ERROR_IO_PENDING, GENERIC_READ, GENERIC_WRITE, HANDLE, WAIT_OBJECT_0,
};
use windows::Win32::Storage::FileSystem::{
    CreateFileW, ReadFile, WriteFile, FILE_FLAG_OVERLAPPED, FILE_SHARE_READ, FILE_SHARE_WRITE,
    OPEN_EXISTING,
};
use windows::Win32::System::Power::{GetSystemPowerStatus, SYSTEM_POWER_STATUS};
use windows::Win32::System::Threading::{CreateEventW, WaitForMultipleObjects};
use windows::Win32::System::IO::{
    CancelIoEx, GetOverlappedResult, GetOverlappedResultEx, OVERLAPPED,
};

use super::{hidpp, kind_from_name, parse_mm712, DeviceBattery, DeviceKind};

pub fn read() -> Vec<DeviceBattery> {
    let mut found: Vec<DeviceBattery> = this_pc().into_iter().collect();
    let paths = hid_paths();
    found.extend(mm712(&paths));
    found.extend(logitech(&paths));
    let mut names: HashSet<String> = found.iter().map(|b| b.name.clone()).collect();
    for battery in bluetooth() {
        if names.insert(battery.name.clone()) {
            found.push(battery);
        }
    }
    found
}

fn this_pc() -> Option<DeviceBattery> {
    let mut status = SYSTEM_POWER_STATUS::default();
    unsafe { GetSystemPowerStatus(&mut status) }.ok()?;
    // 128: no battery, 255: unknown.
    if status.BatteryFlag & 128 != 0 || status.BatteryFlag == 255 || status.BatteryLifePercent > 100
    {
        return None;
    }
    let charging = status.BatteryFlag & 8 != 0;
    let seconds = status.BatteryLifeTime;
    Some(DeviceBattery {
        name: "This PC".into(),
        kind: DeviceKind::Laptop,
        percent: status.BatteryLifePercent,
        charging: Some(charging),
        remaining_minutes: (!charging && seconds != u32::MAX && seconds > 0)
            .then_some(seconds / 60),
    })
}

const fn key(guid: GUID, pid: u32) -> DEVPROPKEY {
    DEVPROPKEY { fmtid: guid, pid }
}

/// DEVPKEY_Bluetooth_Battery, the level Settings shows.
const BATTERY: DEVPROPKEY = key(GUID::from_u128(0x104ea319_6ee2_4701_bd47_8ddbf425bbe5), 2);
/// Whether the accessory is connected now. The level stays behind after it
/// disconnects, so without this a controller from months ago would show.
const CONNECTED: DEVPROPKEY = key(GUID::from_u128(0x83da6326_97a6_4088_9453_a1923f573b29), 15);
const FRIENDLY_NAME: DEVPROPKEY = key(GUID::from_u128(0xa45c254e_df1c_4efd_8020_67d146a850e0), 14);
const DEVICE_DESC: DEVPROPKEY = key(GUID::from_u128(0xa45c254e_df1c_4efd_8020_67d146a850e0), 2);

struct DeviceSet(HDEVINFO);

impl Drop for DeviceSet {
    fn drop(&mut self) {
        let _ = unsafe { SetupDiDestroyDeviceInfoList(self.0) };
    }
}

fn property(
    set: &DeviceSet,
    device: &SP_DEVINFO_DATA,
    key: &DEVPROPKEY,
) -> Option<(DEVPROPTYPE, Vec<u8>)> {
    let mut kind = DEVPROPTYPE::default();
    let mut size = 0u32;
    let _ = unsafe {
        SetupDiGetDevicePropertyW(set.0, device, key, &mut kind, None, Some(&mut size), 0)
    };
    if size == 0 {
        return None;
    }
    let mut data = vec![0u8; size as usize];
    unsafe { SetupDiGetDevicePropertyW(set.0, device, key, &mut kind, Some(&mut data), None, 0) }
        .ok()?;
    Some((kind, data))
}

fn text(set: &DeviceSet, device: &SP_DEVINFO_DATA, key: &DEVPROPKEY) -> Option<String> {
    let (_, data) = property(set, device, key)?;
    let wide: Vec<u16> = data
        .as_chunks::<2>()
        .0
        .iter()
        .map(|&c| u16::from_le_bytes(c))
        .collect();
    let text = String::from_utf16_lossy(&wide)
        .trim_end_matches('\0')
        .trim()
        .to_string();
    (!text.is_empty()).then_some(text)
}

fn bluetooth() -> Vec<DeviceBattery> {
    let mut found = Vec::new();
    // LE accessories, then classic ones such as headsets.
    for enumerator in [windows::core::w!("BTHLE"), windows::core::w!("BTHENUM")] {
        let Ok(set) = (unsafe {
            SetupDiGetClassDevsW(None, enumerator, None, DIGCF_ALLCLASSES | DIGCF_PRESENT)
        }) else {
            continue;
        };
        let set = DeviceSet(set);
        for index in 0.. {
            let mut device = SP_DEVINFO_DATA {
                cbSize: size_of::<SP_DEVINFO_DATA>() as u32,
                ..Default::default()
            };
            if unsafe { SetupDiEnumDeviceInfo(set.0, index, &mut device) }.is_err() {
                break;
            }
            let Some((DEVPROP_TYPE_BYTE, level)) = property(&set, &device, &BATTERY) else {
                continue;
            };
            let Some(&percent @ 0..=100) = level.first() else {
                continue;
            };
            // A property of false is a disconnected device; service nodes
            // without it only exist while connected.
            if let Some((DEVPROP_TYPE_BOOLEAN, connected)) = property(&set, &device, &CONNECTED) {
                if connected.first() == Some(&0) {
                    continue;
                }
            }
            let Some(name) =
                text(&set, &device, &FRIENDLY_NAME).or_else(|| text(&set, &device, &DEVICE_DESC))
            else {
                continue;
            };
            found.push(DeviceBattery {
                kind: kind_from_name(&name),
                name,
                percent,
                charging: None,
                remaining_minutes: None,
            });
        }
    }
    found
}

struct Handle(HANDLE);

impl Drop for Handle {
    fn drop(&mut self) {
        let _ = unsafe { CloseHandle(self.0) };
    }
}

fn hid_paths() -> Vec<Vec<u16>> {
    let guid = unsafe { HidD_GetHidGuid() };
    let mut len = 0u32;
    if unsafe {
        CM_Get_Device_Interface_List_SizeW(
            &mut len,
            &guid,
            PCWSTR::null(),
            CM_GET_DEVICE_INTERFACE_LIST_PRESENT,
        )
    } != CR_SUCCESS
    {
        return Vec::new();
    }
    let mut buffer = vec![0u16; len as usize];
    if unsafe {
        CM_Get_Device_Interface_ListW(
            &guid,
            PCWSTR::null(),
            &mut buffer,
            CM_GET_DEVICE_INTERFACE_LIST_PRESENT,
        )
    } != CR_SUCCESS
    {
        return Vec::new();
    }
    buffer
        .split(|&c| c == 0)
        .filter(|p| !p.is_empty())
        .map(|p| p.iter().copied().chain([0]).collect())
        .collect()
}

/// A sleeping MM712 does not answer, so its last level stays this long
/// while its dongle or cable is still plugged in.
const MM712_KEEP: std::time::Duration = std::time::Duration::from_secs(30 * 60);
static MM712_LAST: std::sync::Mutex<Option<(DeviceBattery, std::time::Instant)>> =
    std::sync::Mutex::new(None);

fn mm712(paths: &[Vec<u16>]) -> Option<DeviceBattery> {
    let plugged = paths.iter().any(|p| {
        let p = String::from_utf16_lossy(p).to_lowercase();
        MM712_IDS.iter().any(|id| p.contains(id))
    });
    let mut last = MM712_LAST.lock().unwrap_or_else(|e| e.into_inner());
    if !plugged {
        *last = None;
        return None;
    }
    if let Some(now) = ask_any_mm712(paths) {
        *last = Some((now.clone(), std::time::Instant::now()));
        return Some(now);
    }
    match &*last {
        Some((battery, at)) if at.elapsed() < MM712_KEEP => Some(battery.clone()),
        _ => None,
    }
}

/// The cable first, as the dongle may still hold an older reading then.
const MM712_IDS: [&str; 2] = ["vid_2516&pid_0169&mi_03", "vid_2516&pid_01b7&mi_03"];

fn ask_any_mm712(paths: &[Vec<u16>]) -> Option<DeviceBattery> {
    for id in MM712_IDS {
        for path in paths {
            if !String::from_utf16_lossy(path).to_lowercase().contains(id) {
                continue;
            }
            if let Some((percent, charging)) = ask_mm712(path) {
                return Some(DeviceBattery {
                    name: "Cooler Master MM712".into(),
                    kind: DeviceKind::Mouse,
                    percent,
                    charging: Some(charging),
                    remaining_minutes: None,
                });
            }
        }
    }
    None
}

fn open(path: &[u16]) -> Option<(Handle, HIDP_CAPS)> {
    let file = unsafe {
        CreateFileW(
            PCWSTR(path.as_ptr()),
            (GENERIC_READ | GENERIC_WRITE).0,
            FILE_SHARE_READ | FILE_SHARE_WRITE,
            None,
            OPEN_EXISTING,
            FILE_FLAG_OVERLAPPED,
            None,
        )
    }
    .ok()?;
    let file = Handle(file);
    let mut caps = HIDP_CAPS::default();
    let mut parsed = PHIDP_PREPARSED_DATA::default();
    if !unsafe { HidD_GetPreparsedData(file.0, &mut parsed) } {
        return None;
    }
    unsafe {
        let _ = HidP_GetCaps(parsed, &mut caps);
        let _ = HidD_FreePreparsedData(parsed);
    }
    Some((file, caps))
}

fn ask_mm712(path: &[u16]) -> Option<(u8, bool)> {
    let (file, caps) = open(path)?;
    if caps.UsagePage != 0xff0a
        || caps.OutputReportByteLength < 4
        || caps.InputReportByteLength < 14
    {
        return None;
    }
    let mut request = vec![0u8; caps.OutputReportByteLength as usize];
    request[1] = 0x46;
    request[2] = 0x81;
    let mut io = Io::new(file, caps.InputReportByteLength as usize)?;
    // Listen before asking, so the answer cannot slip past.
    if !io.start_read() || !io.write(&request, 500) {
        return None;
    }
    let deadline = std::time::Instant::now() + std::time::Duration::from_millis(700);
    loop {
        let left = deadline.saturating_duration_since(std::time::Instant::now());
        if left.is_zero() {
            return None;
        }
        if let Some(answer) = parse_mm712(io.finish_read(left.as_millis() as u32)?) {
            return Some(answer);
        }
        if !io.start_read() {
            return None;
        }
    }
}

/// Every Logitech HID++ interface: a receiver, or a wired or receiver-less
/// device. Windows splits one interface into collections (`&col01`, ...);
/// the long one takes requests, and the short one carries slot errors.
fn logitech(paths: &[Vec<u16>]) -> Vec<DeviceBattery> {
    let mut interfaces: std::collections::BTreeMap<String, Vec<&Vec<u16>>> = Default::default();
    for path in paths {
        let lower = String::from_utf16_lossy(path).to_lowercase();
        if !lower.contains("vid_046d") {
            continue;
        }
        let key = match lower.find("&col") {
            Some(at) => format!("{}{}", &lower[..at], lower.get(at + 6..).unwrap_or("")),
            None => lower.clone(),
        };
        interfaces.entry(key).or_default().push(path);
    }
    let mut found = Vec::new();
    for collections in interfaces.values() {
        let mut long = None;
        let mut short = None;
        for path in collections {
            let Some((file, caps)) = open(path) else {
                continue;
            };
            if caps.UsagePage != 0xff00 {
                continue;
            }
            let length = caps.InputReportByteLength as usize;
            match caps.Usage {
                2 if length >= hidpp::LONG_LEN => long = Io::new(file, length),
                1 if length >= 7 => short = Io::new(file, length),
                _ => {}
            }
        }
        if let Some(long) = long {
            found.extend(hidpp::read(&mut HidppLink { long, short }));
        }
    }
    found
}

struct HidppLink {
    long: Io,
    short: Option<Io>,
}

impl hidpp::Link for HidppLink {
    fn send(&mut self, report: &[u8; hidpp::LONG_LEN]) -> bool {
        // Listen before asking, so the answer cannot slip past.
        if !self.long.reading && !self.long.start_read() {
            return false;
        }
        if let Some(short) = &mut self.short {
            if !short.reading && !short.start_read() {
                self.short = None;
            }
        }
        self.long.write(report, 500)
    }

    fn receive(&mut self, timeout: std::time::Duration) -> Option<Vec<u8>> {
        for io in std::iter::once(&mut self.long).chain(self.short.as_mut()) {
            if !io.reading && !io.start_read() {
                return None;
            }
        }
        let events: Vec<HANDLE> = std::iter::once(&self.long)
            .chain(self.short.as_ref())
            .map(|io| io.event.0)
            .collect();
        let woke = unsafe { WaitForMultipleObjects(&events, false, timeout.as_millis() as u32) };
        let io = match woke.0.wrapping_sub(WAIT_OBJECT_0.0) {
            0 => &mut self.long,
            1 => self.short.as_mut()?,
            _ => return None,
        };
        io.finish_read(0).map(<[u8]>::to_vec)
    }
}

/// Overlapped reads and writes on one handle. A read that is still running
/// is cancelled and waited for before its buffer can be dropped.
struct Io {
    file: Handle,
    read: Box<OVERLAPPED>,
    event: Handle,
    buffer: Vec<u8>,
    reading: bool,
}

impl Io {
    fn new(file: Handle, input_length: usize) -> Option<Self> {
        let event = unsafe { CreateEventW(None, true, false, PCWSTR::null()) }.ok()?;
        Some(Io {
            file,
            read: Box::new(OVERLAPPED::default()),
            event: Handle(event),
            buffer: vec![0; input_length],
            reading: false,
        })
    }

    fn start_read(&mut self) -> bool {
        *self.read = OVERLAPPED {
            hEvent: self.event.0,
            ..Default::default()
        };
        let result = unsafe {
            ReadFile(
                self.file.0,
                Some(&mut self.buffer),
                None,
                Some(&mut *self.read),
            )
        };
        self.reading = match result {
            Ok(()) => true,
            Err(e) => e.code() == ERROR_IO_PENDING.to_hresult(),
        };
        self.reading
    }

    /// The report the running read received, once it is in.
    fn finish_read(&mut self, timeout_ms: u32) -> Option<&[u8]> {
        let mut done = 0u32;
        unsafe { GetOverlappedResultEx(self.file.0, &*self.read, &mut done, timeout_ms, false) }
            .ok()?;
        self.reading = false;
        Some(&self.buffer[..(done as usize).min(self.buffer.len())])
    }

    fn write(&self, data: &[u8], timeout_ms: u32) -> bool {
        let Some(event) = (unsafe { CreateEventW(None, true, false, PCWSTR::null()) }).ok() else {
            return false;
        };
        let event = Handle(event);
        let mut io = OVERLAPPED {
            hEvent: event.0,
            ..Default::default()
        };
        let result = unsafe { WriteFile(self.file.0, Some(data), None, Some(&mut io)) };
        if let Err(e) = result {
            if e.code() != ERROR_IO_PENDING.to_hresult() {
                return false;
            }
        }
        let mut done = 0u32;
        if unsafe { GetOverlappedResultEx(self.file.0, &io, &mut done, timeout_ms, false) }.is_ok()
        {
            return true;
        }
        unsafe {
            let _ = CancelIoEx(self.file.0, Some(&io));
            let _ = GetOverlappedResult(self.file.0, &io, &mut done, true);
        }
        false
    }
}

impl Drop for Io {
    fn drop(&mut self) {
        if self.reading {
            let mut done = 0u32;
            unsafe {
                let _ = CancelIoEx(self.file.0, Some(&*self.read));
                let _ = GetOverlappedResult(self.file.0, &*self.read, &mut done, true);
            }
        }
    }
}
