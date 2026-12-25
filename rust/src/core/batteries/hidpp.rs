//! Logitech HID++ 2.0: the protocol of Logitech's Unifying, Bolt and
//! Lightspeed receivers, and of their wired and receiver-less devices.
//! Windows learns no battery level from these; the device reports it when
//! asked over the receiver's vendor HID collections.
//!
//! References: Logitech's HID++ 2.0 feature specifications and Solaar
//! (<https://github.com/pwr-Solaar/Solaar>, `logitech_receiver`).

use std::time::{Duration, Instant};

use super::{DeviceBattery, DeviceKind};

/// Short reports are 7 bytes, long ones 20. Requests go out long; errors
/// about a receiver slot come back short.
pub const SHORT: u8 = 0x10;
pub const LONG: u8 = 0x11;
pub const LONG_LEN: usize = 20;

/// Our software id, so replies to Logitech Options or G HUB are not taken
/// for ours.
const SOFTWARE_ID: u8 = 0x0b;
/// The device itself, for wired and receiver-less devices.
const DIRECT: u8 = 0xff;
/// Receivers pair up to six devices.
const SLOTS: std::ops::RangeInclusive<u8> = 1..=6;
const TIMEOUT: Duration = Duration::from_millis(400);

const ROOT: u8 = 0x00;
const DEVICE_NAME: u16 = 0x0005;
const BATTERY_STATUS: u16 = 0x1000;
const BATTERY_VOLTAGE: u16 = 0x1001;
const UNIFIED_BATTERY: u16 = 0x1004;

/// One open HID++ device or receiver.
pub trait Link {
    fn send(&mut self, report: &[u8; LONG_LEN]) -> bool;
    /// The next input report from either collection, report id first.
    fn receive(&mut self, timeout: Duration) -> Option<Vec<u8>>;
}

#[derive(Debug, PartialEq, Eq)]
enum Failure {
    /// The slot is empty, the device is off or answers an error.
    Refused,
    /// No answer in time.
    Silent,
}

fn call(
    link: &mut dyn Link,
    device: u8,
    feature: u8,
    function: u8,
    params: &[u8],
) -> Result<[u8; 16], Failure> {
    let mut request = [0u8; LONG_LEN];
    request[0] = LONG;
    request[1] = device;
    request[2] = feature;
    request[3] = (function << 4) | SOFTWARE_ID;
    request[4..4 + params.len()].copy_from_slice(params);
    if !link.send(&request) {
        return Err(Failure::Silent);
    }
    let deadline = Instant::now() + TIMEOUT;
    loop {
        let left = deadline.saturating_duration_since(Instant::now());
        if left.is_zero() {
            return Err(Failure::Silent);
        }
        let Some(reply) = link.receive(left) else {
            return Err(Failure::Silent);
        };
        match answer(&request, &reply) {
            Some(Ok(params)) => return Ok(params),
            Some(Err(())) => return Err(Failure::Refused),
            None => {}
        }
    }
}

/// Whether `reply` answers `request`: Ok with its parameters, Err for an
/// error report, None for unrelated traffic such as notifications.
fn answer(request: &[u8; LONG_LEN], reply: &[u8]) -> Option<Result<[u8; 16], ()>> {
    let [id, device, feature, function, rest @ ..] = reply else {
        return None;
    };
    if *device != request[1] {
        return None;
    }
    // HID++ 1.0 error (from a receiver about its slot) or 2.0 error: the
    // feature index and function of the request follow the error marker.
    if matches!((*id, *feature), (SHORT, 0x8f) | (LONG, 0xff)) {
        return (*function == request[2] && rest.first() == Some(&request[3])).then_some(Err(()));
    }
    if *id != LONG || *feature != request[2] || *function != request[3] {
        return None;
    }
    let mut params = [0u8; 16];
    let n = rest.len().min(16);
    params[..n].copy_from_slice(&rest[..n]);
    Some(Ok(params))
}

fn feature_index(link: &mut dyn Link, device: u8, feature: u16) -> Result<Option<u8>, Failure> {
    let params = call(link, device, ROOT, 0, &feature.to_be_bytes())?;
    Ok((params[0] != 0).then_some(params[0]))
}

/// Battery levels of every device behind one HID++ interface.
pub fn read(link: &mut dyn Link) -> Vec<DeviceBattery> {
    match battery(link, DIRECT) {
        Ok(found) => return found.into_iter().collect(),
        // A receiver refuses HID++ 2.0 for itself; its devices are in slots.
        Err(Failure::Refused) => {}
        Err(Failure::Silent) => return Vec::new(),
    }
    SLOTS
        .filter_map(|slot| battery(link, slot).ok().flatten())
        .collect()
}

fn battery(link: &mut dyn Link, device: u8) -> Result<Option<DeviceBattery>, Failure> {
    let (percent, charging) = if let Some(index) = feature_index(link, device, UNIFIED_BATTERY)? {
        let p = call(link, device, index, 1, &[])?;
        // Some devices only report a coarse level.
        let percent = match (p[0], p[1]) {
            (soc @ 1..=100, _) => soc,
            (_, level) if level & 8 != 0 => 100,
            (_, level) if level & 4 != 0 => 50,
            (_, level) if level & 2 != 0 => 20,
            (_, level) if level & 1 != 0 => 5,
            _ => return Ok(None),
        };
        (percent, matches!(p[2], 1..=3))
    } else if let Some(index) = feature_index(link, device, BATTERY_STATUS)? {
        let p = call(link, device, index, 0, &[])?;
        if !(1..=100).contains(&p[0]) {
            return Ok(None);
        }
        (p[0], matches!(p[2], 1..=4))
    } else if let Some(index) = feature_index(link, device, BATTERY_VOLTAGE)? {
        let p = call(link, device, index, 0, &[])?;
        let millivolts = u16::from_be_bytes([p[0], p[1]]);
        (percent_from_voltage(millivolts), p[2] & 0x80 != 0)
    } else {
        return Ok(None);
    };
    let (name, kind) = describe(link, device);
    Ok(Some(DeviceBattery {
        name,
        kind,
        percent,
        charging: Some(charging),
        remaining_minutes: None,
    }))
}

fn describe(link: &mut dyn Link, device: u8) -> (String, DeviceKind) {
    let fallback = || ("Logitech device".to_string(), DeviceKind::Accessory);
    let Ok(Some(index)) = feature_index(link, device, DEVICE_NAME) else {
        return fallback();
    };
    let Ok(count) = call(link, device, index, 0, &[]) else {
        return fallback();
    };
    let count = count[0] as usize;
    let mut name = Vec::with_capacity(count);
    while name.len() < count {
        let Ok(part) = call(link, device, index, 1, &[name.len() as u8]) else {
            break;
        };
        let take = (count - name.len()).min(16);
        let part = &part[..take];
        let end = part.iter().position(|&b| b == 0).unwrap_or(take);
        name.extend_from_slice(&part[..end]);
        if end < take {
            break;
        }
    }
    let name = String::from_utf8_lossy(&name).trim().to_string();
    let kind = match call(link, device, index, 2, &[]).map(|p| p[0]) {
        Ok(0 | 2) => DeviceKind::Keyboard,
        Ok(3..=5) => DeviceKind::Mouse,
        Ok(8) => DeviceKind::Headphones,
        _ => super::kind_from_name(&name),
    };
    if name.is_empty() {
        return ("Logitech device".into(), kind);
    }
    let name = if name.to_lowercase().starts_with("logitech") {
        name
    } else {
        format!("Logitech {name}")
    };
    (name, kind)
}

/// Lithium cell voltage to charge, as Solaar estimates it.
fn percent_from_voltage(millivolts: u16) -> u8 {
    const CURVE: [(u16, u8); 13] = [
        (4186, 100),
        (4067, 90),
        (3989, 80),
        (3922, 70),
        (3859, 60),
        (3811, 50),
        (3778, 40),
        (3751, 30),
        (3717, 20),
        (3671, 10),
        (3646, 5),
        (3579, 2),
        (3500, 0),
    ];
    if millivolts >= CURVE[0].0 {
        return 100;
    }
    for pair in CURVE.windows(2) {
        let (high_v, high_p) = pair[0];
        let (low_v, low_p) = pair[1];
        if millivolts >= low_v {
            let span = (high_v - low_v) as u32;
            let above = (millivolts - low_v) as u32;
            return low_p + (((high_p - low_p) as u32 * above + span / 2) / span) as u8;
        }
    }
    0
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::collections::VecDeque;

    /// Index, features in order, battery reply, name and type.
    type FakeDevice = (u8, Vec<u16>, [u8; 3], &'static str, u8);

    /// A fake receiver or device answering like real hardware.
    struct Fake {
        /// device index → (features in order, battery reply, name, type)
        devices: Vec<FakeDevice>,
        receiver: bool,
        inbox: VecDeque<Vec<u8>>,
        sent: usize,
    }

    impl Fake {
        fn reply(&mut self, request: &[u8; LONG_LEN]) {
            let device = request[1];
            let (feature, function) = (request[2], request[3] >> 4);
            let error_short = |d| vec![SHORT, d, 0x8f, request[2], request[3], 0x09, 0];
            let Some((_, features, battery, name, kind)) =
                self.devices.iter().find(|d| d.0 == device).cloned()
            else {
                if device == DIRECT && !self.receiver {
                    return; // nothing answers
                }
                self.inbox.push_back(error_short(device));
                return;
            };
            // A stray notification first, as receivers send them any time.
            self.inbox.push_back(vec![SHORT, device, 0x41, 0, 0, 0, 0]);
            let mut out = vec![LONG, device, feature, request[3]];
            let mut params = [0u8; 16];
            if feature == ROOT {
                let wanted = u16::from_be_bytes([request[4], request[5]]);
                if let Some(i) = features.iter().position(|&f| f == wanted) {
                    params[0] = i as u8 + 1;
                }
            } else {
                match features[feature as usize - 1] {
                    DEVICE_NAME => match function {
                        0 => params[0] = name.len() as u8,
                        1 => {
                            let from = request[4] as usize;
                            let part = &name.as_bytes()[from..name.len().min(from + 16)];
                            params[..part.len()].copy_from_slice(part);
                        }
                        _ => params[0] = kind,
                    },
                    _ => params[..3].copy_from_slice(&battery),
                }
            }
            out.extend_from_slice(&params);
            self.inbox.push_back(out);
        }
    }

    impl Link for Fake {
        fn send(&mut self, report: &[u8; LONG_LEN]) -> bool {
            self.sent += 1;
            self.reply(report);
            true
        }
        fn receive(&mut self, _: Duration) -> Option<Vec<u8>> {
            self.inbox.pop_front()
        }
    }

    fn fake(receiver: bool, devices: Vec<FakeDevice>) -> Fake {
        Fake {
            devices,
            receiver,
            inbox: VecDeque::new(),
            sent: 0,
        }
    }

    #[test]
    fn reads_devices_behind_a_receiver() {
        let mut link = fake(
            true,
            vec![
                (
                    1,
                    vec![DEVICE_NAME, UNIFIED_BATTERY],
                    [64, 4, 0],
                    "MX Master 3S",
                    3,
                ),
                (
                    3,
                    vec![BATTERY_STATUS, DEVICE_NAME],
                    [30, 20, 1],
                    "K780 Multi-Device Keyboard",
                    0,
                ),
            ],
        );
        let found = read(&mut link);
        assert_eq!(
            found,
            vec![
                DeviceBattery {
                    name: "Logitech MX Master 3S".into(),
                    kind: DeviceKind::Mouse,
                    percent: 64,
                    charging: Some(false),
                    remaining_minutes: None,
                },
                DeviceBattery {
                    name: "Logitech K780 Multi-Device Keyboard".into(),
                    kind: DeviceKind::Keyboard,
                    percent: 30,
                    charging: Some(true),
                    remaining_minutes: None,
                },
            ]
        );
    }

    #[test]
    fn reads_a_wired_device_without_slots() {
        let mut link = fake(
            false,
            vec![(DIRECT, vec![BATTERY_VOLTAGE], [0x0e, 0xe3, 0x80], "", 3)],
        );
        let found = read(&mut link);
        assert_eq!(found.len(), 1);
        assert_eq!(found[0].name, "Logitech device");
        assert_eq!(found[0].percent, 50, "3811 mV");
        assert_eq!(found[0].charging, Some(true));
        let sent = link.sent;
        assert!(sent < 10, "no slot scan for a direct device: {sent}");
    }

    #[test]
    fn a_silent_interface_is_left_alone() {
        let mut link = fake(false, vec![]);
        assert!(read(&mut link).is_empty());
        assert_eq!(link.sent, 1);
    }

    #[test]
    fn coarse_levels_and_full_names() {
        let mut link = fake(
            true,
            vec![(
                2,
                vec![UNIFIED_BATTERY, DEVICE_NAME],
                [0, 2, 0],
                "Logitech G502 X",
                3,
            )],
        );
        let found = read(&mut link);
        assert_eq!(found[0].percent, 20);
        assert_eq!(found[0].name, "Logitech G502 X");
    }

    #[test]
    fn voltage_curve() {
        assert_eq!(percent_from_voltage(4200), 100);
        assert_eq!(percent_from_voltage(3811), 50);
        assert_eq!(percent_from_voltage(3400), 0);
        assert_eq!(percent_from_voltage(3700), 16);
    }

    #[test]
    fn ignores_replies_to_others() {
        let mut request = [0u8; LONG_LEN];
        request[..4].copy_from_slice(&[LONG, 1, 4, 0x1b]);
        assert_eq!(
            answer(&request, &[LONG, 1, 4, 0x1a, 9]),
            None,
            "other software id"
        );
        assert_eq!(
            answer(&request, &[LONG, 2, 4, 0x1b, 9]),
            None,
            "other device"
        );
        assert_eq!(
            answer(&request, &[SHORT, 1, 0x8f, 4, 0x1b, 9, 0]),
            Some(Err(()))
        );
        assert_eq!(
            answer(&request, &[LONG, 1, 0xff, 4, 0x1b, 5]),
            Some(Err(()))
        );
        assert_eq!(
            answer(&request, &[LONG, 1, 4, 0x1b, 9]).unwrap().unwrap()[0],
            9
        );
    }
}
