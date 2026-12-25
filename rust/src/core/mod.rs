//! Platform-independent core: scanning, suggestions and the protect list.
//! Nothing in here knows about Flutter; see `crate::api` for the bridge.

pub mod batteries;
pub mod cache;
pub mod journal;
pub mod live;
pub mod performance;
pub mod privacy;
pub mod protect;
pub mod rules;
pub mod scan;
pub mod startup;
pub mod tree;
