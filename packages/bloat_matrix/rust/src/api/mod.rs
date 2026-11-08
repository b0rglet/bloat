pub mod auth;
mod client_setup;
mod errors;
pub mod message_actions;
pub mod notifications;
mod polls;
pub mod read_state;
mod room_notifications;
pub mod rooms;
mod runtime_value;
pub mod security;
pub mod session;
pub mod threads;
mod timeline_cache;
pub mod types;

pub use session::*;
pub use types::*;

pub fn core_version() -> String {
    format!(
        "Bloat core {} · Matrix SDK 0.19.1",
        env!("CARGO_PKG_VERSION")
    )
}

pub mod benchmark;

pub mod media;

mod verification_inbox;

pub mod devices;
pub mod storage;

pub mod search;

pub mod room_directory;

mod presentation;
