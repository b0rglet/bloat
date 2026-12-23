pub mod account_profile;
pub mod archive;
pub mod auth;
pub mod calls;
mod client_setup;
mod errors;
pub mod history;
pub mod message_actions;
mod message_history;
pub mod notifications;
mod polls;
pub mod read_state;
pub mod room_admin;
pub mod room_discovery;
mod room_notifications;
pub mod rooms;
mod runtime_value;
pub mod security;
mod send_recovery;
pub mod session;
mod stickers;
mod thread_names;
pub mod threads;
mod time_command;
mod timeline_cache;
pub mod types;
mod widget_stickers;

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
pub mod media_transfer;

mod verification_inbox;

mod conversation_tools;
pub mod devices;
pub mod storage;

pub mod search;

pub mod room_directory;

mod presentation;
