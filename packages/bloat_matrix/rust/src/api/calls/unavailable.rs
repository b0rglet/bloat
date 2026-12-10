//! Calls where there is no source-built WebRTC yet: joining fails with a
//! reason, and no `CallSession` can exist. Others' calls are still shown.

use std::convert::Infallible;

use matrix_sdk::{Client, Room};
use tokio::sync::watch;
use tokio_util::sync::CancellationToken;

use super::{
    CallIntent,
    state::{CallState, VideoSize, VideoSource},
};
use crate::{
    api::types::{CoreError, CoreErrorKind},
    ffi::StreamSink,
};

/// Where this device's audio comes from and goes to.
pub enum CallAudio {
    Platform,
}

/// Where this device's camera and shared screen come from.
pub enum CallVideo {
    Platform,
}

/// A frame consumer the app handed over; none can be made here.
pub struct VideoSink(Infallible);

impl VideoSink {
    /// # Safety
    ///
    /// Nothing is read from `address`.
    pub unsafe fn attach(_address: u64) -> Result<Self, CoreError> {
        Err(CoreError::new(
            CoreErrorKind::InvalidInput,
            "Video is not available on this platform yet.",
            false,
        ))
    }
}

pub struct CallSession(Infallible);

impl CallSession {
    pub async fn join(
        _client: Client,
        _room: Room,
        _intent: CallIntent,
        _audio: CallAudio,
        _video: CallVideo,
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

    pub async fn set_camera(&self, _on: bool) -> Result<(), CoreError> {
        match self.0 {}
    }

    pub async fn preview_screen(&self) -> Result<bool, CoreError> {
        match self.0 {}
    }

    pub async fn share_screen(&self) -> Result<(), CoreError> {
        match self.0 {}
    }

    pub async fn stop_screen(&self) -> Result<(), CoreError> {
        match self.0 {}
    }

    pub async fn show_video(
        &self,
        _user_id: String,
        _device_id: String,
        _source: VideoSource,
        _sink: VideoSink,
        _sizes: StreamSink<VideoSize>,
    ) -> Result<(), CoreError> {
        match self.0 {}
    }

    pub async fn leave(&self) {
        match self.0 {}
    }
}
