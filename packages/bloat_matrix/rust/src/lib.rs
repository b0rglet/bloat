#![recursion_limit = "256"]

pub mod api;
pub mod ffi;

mod wire;

#[cfg(target_os = "android")]
mod android;
