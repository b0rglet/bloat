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
}

/// Everything the interface shows about a joined call.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct CallState {
    pub phase: CallPhase,
    /// This device's microphone is on.
    pub microphone: bool,
    /// This device is speaking.
    pub speaking: bool,
    /// The other devices in the call, oldest membership first.
    pub members: Vec<CallMemberState>,
    /// Why the call ended without being left.
    pub ended_reason: Option<String>,
}
