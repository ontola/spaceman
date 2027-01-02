//! Battery levels of the computer and its accessories that the OS or a
//! known accessory protocol reports. macOS and Android are read from Dart.

#[cfg_attr(not(windows), allow(dead_code))]
mod hidpp;
#[cfg(windows)]
mod windows;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum DeviceKind {
    Laptop,
    Mouse,
    Keyboard,
    Headphones,
    Accessory,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DeviceBattery {
    pub name: String,
    pub kind: DeviceKind,
    pub percent: u8,
    /// None when the device does not say.
    pub charging: Option<bool>,
    pub remaining_minutes: Option<u32>,
}

pub fn read() -> Vec<DeviceBattery> {
    #[cfg(windows)]
    return windows::read();
    #[cfg(not(windows))]
    Vec::new()
}

/// Guesses the kind from the name Windows shows, as it gives no type for
/// Bluetooth accessories without opening each one.
#[cfg_attr(not(windows), allow(dead_code))]
fn kind_from_name(name: &str) -> DeviceKind {
    let name = name.to_lowercase();
    let has = |words: &[&str]| words.iter().any(|w| name.contains(w));
    if has(&["mouse", "trackball", "trackpad", "mx master", "mx anywhere"]) {
        DeviceKind::Mouse
    } else if has(&["keyboard", "keys"]) {
        DeviceKind::Keyboard
    } else if has(&[
        "headphone",
        "headset",
        "buds",
        "airpods",
        "earphone",
        "wh-",
        "wf-",
    ]) {
        DeviceKind::Headphones
    } else {
        DeviceKind::Accessory
    }
}

/// A Cooler Master MM712 answers `46 81` with `47 81`; byte 10 of the
/// report (after the report id) is the level, 11 is set while charging.
/// See <https://github.com/syntactic-spice/coolermaster-usb-protocol>.
#[cfg_attr(not(windows), allow(dead_code))]
fn parse_mm712(report: &[u8]) -> Option<(u8, bool)> {
    match report {
        [_, 0x47, 0x81, _, _, _, _, _, _, _, _, level @ 1..=100, charging, ..] => {
            Some((*level, *charging != 0))
        }
        _ => None,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn reads_mm712_reply() {
        let mut report = [0u8; 33];
        report[1] = 0x47;
        report[2] = 0x81;
        report[11] = 52;
        assert_eq!(parse_mm712(&report), Some((52, false)));
        report[12] = 1;
        assert_eq!(parse_mm712(&report), Some((52, true)));
    }

    #[test]
    fn ignores_other_reports() {
        let mut report = [0u8; 33];
        report[1] = 0x47;
        report[2] = 0x81;
        assert_eq!(parse_mm712(&report), None, "level 0 means no answer");
        report[11] = 101;
        assert_eq!(parse_mm712(&report), None);
        report[2] = 0x80;
        report[11] = 50;
        assert_eq!(parse_mm712(&report), None);
        assert_eq!(parse_mm712(&[0, 0x47, 0x81]), None);
    }

    #[test]
    fn guesses_kind_from_name() {
        assert_eq!(kind_from_name("MX Master 3S"), DeviceKind::Mouse);
        assert_eq!(kind_from_name("Magic Keyboard"), DeviceKind::Keyboard);
        assert_eq!(kind_from_name("WH-1000XM5"), DeviceKind::Headphones);
        assert_eq!(
            kind_from_name("Xbox Wireless Controller"),
            DeviceKind::Accessory
        );
    }
}

#[cfg(test)]
mod live {
    /// `cargo test print_batteries -- --ignored --nocapture` on a real machine.
    #[test]
    #[ignore]
    fn print_batteries() {
        let start = std::time::Instant::now();
        for battery in super::read() {
            println!("{battery:?}");
        }
        println!("took {:?}", start.elapsed());
    }
}
