//! The public contract of `trv`: exit codes, error kinds, enums, payloads,
//! the settings catalog and the `watch` line format. Only this crate knows
//! exit numbers.

mod enums;
mod error;
mod payload;
mod settings;
mod time;

pub use enums::*;
pub use error::*;
pub use payload::*;
pub use settings::*;
pub use time::rfc3339;

/// Bumped on any breaking change of payloads, commands or exit codes.
pub const CONTRACT_VERSION: u32 = 1;
