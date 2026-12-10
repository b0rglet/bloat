//! What the interface shows about a joined call. Shared by every platform so
//! the wire schema is the same where calls are unavailable.

/// Where the call is.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[repr(u32)]
pub enum CallPhase {
    Connecting = 0,
    Connected = 1,
    Reconnecting = 2,
    Ended = 3,
}

/// Another device in the call.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct CallMemberState {
    pub user_id: String,
    pub device_id: String,
    /// Runs Bloat, so the faster Bloat-only media options may be used.
    pub bloat: bool,
    /// Connected to the call's media, not only a member of the call.
    pub connected: bool,
    pub speaking: bool,
    /// Sends unmuted microphone audio.
    pub microphone: bool,
    /// Sends camera video this device receives.
    pub camera: bool,
    /// Shares a screen this device receives.
    pub screen: bool,
}

/// Everything the interface shows about a joined call.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct CallState {
    pub phase: CallPhase,
    /// This device's microphone is on.
    pub microphone: bool,
    /// This device's camera is on.
    pub camera: bool,
    /// Where this device's screen sharing is.
    pub screen: ScreenShare,
    /// This device is speaking.
    pub speaking: bool,
    /// The other devices in the call, oldest membership first.
    pub members: Vec<CallMemberState>,
    /// Something the user should know that did not end the call, such as
    /// the camera stopping on its own.
    pub notice: Option<String>,
    /// Why the call ended without being left.
    pub ended_reason: Option<String>,
}

/// This device's screen sharing.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[repr(u32)]
pub enum ScreenShare {
    Off = 0,
    /// Captured and shown only on this device, until shared.
    Preview = 1,
    Sharing = 2,
}

/// Which of a participant's videos a view shows.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[repr(u32)]
pub enum VideoSource {
    Camera = 0,
    Screen = 1,
}

/// The size of the frames a video view receives, and the clockwise rotation
/// in degrees (0, 90, 180 or 270) to show them upright.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct VideoSize {
    pub width: u32,
    pub height: u32,
    pub rotation: u32,
}
