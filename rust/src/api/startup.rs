pub use crate::core::startup::{
    StartupFlag, StartupItem, StartupKind, StartupScope, StartupTrigger,
};

/// Programs that start by themselves at login, most memory first.
pub fn startup_items() -> Vec<StartupItem> {
    crate::core::startup::list()
}

/// Switches a startup item on or off from the next login. May show the
/// system's administrator prompt for items of all users.
pub fn set_startup_item_enabled(id: String, enabled: bool) -> anyhow::Result<()> {
    crate::core::startup::set_enabled(&id, enabled)
}

pub use crate::core::startup::{ItemImpact, LoginImpact};

/// When the current login session started, in Unix seconds.
pub fn startup_login_at() -> i64 {
    crate::core::startup::login_at()
}

/// What startup items used since the login; see `core::startup`.
pub fn startup_login_impact() -> LoginImpact {
    crate::core::startup::login_impact()
}
