//! Calls where there is no source-built WebRTC yet: joining fails with a
//! reason, and no `CallSession` can exist. Others' calls are still shown.

use std::convert::Infallible;

use matrix_sdk::{Client, Room};
use tokio::sync::watch;
use tokio_util::sync::CancellationToken;

use super::{CallIntent, state::CallState};
use crate::api::types::{CoreError, CoreErrorKind};

/// Where this device's audio comes from and goes to.
pub enum CallAudio {
    Platform,
}

pub struct CallSession(Infallible);

impl CallSession {
    pub async fn join(
        _client: Client,
        _room: Room,
        _intent: CallIntent,
        _audio: CallAudio,
        _parent: &CancellationToken,
    ) -> Result<Self, CoreError> {
        Err(CoreError::new(
            CoreErrorKind::InvalidInput,
            "Calls are not available on this platform yet.",
            false,
        ))
    }

    pub fn watch(&self) -> watch::Receiver<CallState> {
        match self.0 {}
    }

    pub async fn set_microphone(&self, _on: bool) -> Result<(), CoreError> {
        match self.0 {}
    }

    pub async fn leave(&self) {
        match self.0 {}
    }
}
