//! Screen sharing on iOS needs a ReplayKit broadcast extension, which Bloat
//! does not have yet; picking fails with that reason. The types match the
//! macOS module's, so the call session is the same on both.

use std::convert::Infallible;

use livekit::webrtc::video_source::native::NativeVideoSource;
use tokio::sync::mpsc;

use crate::api::types::{CoreError, CoreErrorKind};

pub(super) fn unsupported() -> CoreError {
    CoreError::new(
        CoreErrorKind::InvalidInput,
        "Screen sharing is not available on iOS yet.",
        false,
    )
}

/// Never made: nothing can be picked.
pub(super) struct Picked {
    pub width: u32,
    pub height: u32,
    never: Infallible,
}

pub(super) async fn pick() -> Result<Option<Picked>, CoreError> {
    Err(unsupported())
}

/// Never made: nothing is captured.
pub(super) struct ScreenCapture(Infallible);

impl ScreenCapture {
    pub async fn start(
        picked: Picked,
        _source: NativeVideoSource,
        _stopped: mpsc::UnboundedSender<String>,
    ) -> Result<Self, CoreError> {
        match picked.never {}
    }

    pub async fn stop(self) {
        match self.0 {}
    }
}
