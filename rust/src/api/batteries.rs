pub use crate::core::batteries::{DeviceBattery, DeviceKind};

/// Batteries that the OS or a known accessory protocol reports. Empty where
/// Dart reads them itself (macOS, Android) and where nothing is found.
pub fn device_batteries() -> Vec<DeviceBattery> {
    crate::core::batteries::read()
}
