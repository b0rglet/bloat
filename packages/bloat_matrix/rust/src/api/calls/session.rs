//! A joined call as the app sees it: the MatrixRTC membership, the encrypted
//! LiveKit room, this device's microphone and speakers, and one state the
//! interface follows. macOS only for now; see docs/calls-plan.md.

use std::{
    sync::{Arc, LazyLock},
    time::Duration,
};

use livekit::{
    ConnectionState, DisconnectReason, RoomEvent,
    id::ParticipantIdentity,
    track::{LocalAudioTrack, TrackSource},
    webrtc::audio_source::RtcAudioSource,
};
use matrix_sdk::{Client, Room};
use tokio::sync::{Mutex, OwnedMutexGuard, mpsc, oneshot, watch};
use tokio_util::sync::CancellationToken;

use super::{
    CallIntent, CallParticipant, CallUpdate, RtcCall,
    media::CallMedia,
    state::{CallMemberState, CallPhase, CallState},
};
use crate::api::types::{CoreError, CoreErrorKind};

/// Where this device's audio comes from and goes to.
pub enum CallAudio {
    /// The platform microphone and speakers through WebRTC's device module,
    /// with its echo cancellation, noise suppression and gain control.
    Platform,
    /// Frames pushed by the caller; received audio is not played. Tests use
    /// this so that nothing opens the microphone.
    #[cfg(test)]
    Pushed(livekit::webrtc::audio_source::native::NativeAudioSource),
}

enum Command {
    Microphone(bool, oneshot::Sender<Result<(), CoreError>>),
}

/// WebRTC's device module, and so the microphone, is one per process: two
/// calls would stop each other's capture. A call with platform audio holds
/// this until it has left.
static PLATFORM_AUDIO: LazyLock<Arc<Mutex<()>>> = LazyLock::new(Default::default);

/// How long a join waits for another call to finish leaving.
const AUDIO_WAIT: Duration = Duration::from_secs(10);

/// How often a call whose microphone access is still undecided looks again.
const ACCESS_CHECK: Duration = Duration::from_secs(1);

fn microphone_refused() -> CoreError {
    CoreError::new(
        CoreErrorKind::InvalidInput,
        "Bloat cannot use your microphone. Allow it in System Settings, under Privacy & Security, Microphone, then join again.",
        false,
    )
}

/// This app's microphone access, as macOS reports it.
mod microphone {
    use objc2::{
        msg_send,
        runtime::{AnyClass, AnyObject},
    };

    #[link(name = "AVFoundation", kind = "framework")]
    unsafe extern "C" {
        static AVMediaTypeAudio: &'static AnyObject;
    }

    #[derive(Clone, Copy, Debug, PartialEq, Eq)]
    pub(super) enum Access {
        /// Not asked yet: capturing asks.
        Undecided,
        Refused,
        Granted,
    }

    pub(super) fn access() -> Access {
        let Some(class) = AnyClass::get(c"AVCaptureDevice") else {
            return Access::Undecided;
        };
        // AVAuthorizationStatus: not determined 0, restricted 1, denied 2,
        // authorized 3.
        let status: isize =
            unsafe { msg_send![class, authorizationStatusForMediaType: AVMediaTypeAudio] };
        match status {
            0 => Access::Undecided,
            3 => Access::Granted,
            _ => Access::Refused,
        }
    }
}

/// A joined call. Dropping it leaves the call in the background; `leave`
/// waits until the membership has ended.
pub struct CallSession {
    state: watch::Receiver<CallState>,
    commands: mpsc::UnboundedSender<Command>,
    stop: CancellationToken,
}

impl CallSession {
    /// Joins `room`'s call with this device's microphone on. The call is
    /// returned at once, connecting; a join that fails ends it with the
    /// reason. Leaving, or cancelling `parent`, ends it at any point,
    /// including while it connects, without leaving a membership behind.
    pub async fn join(
        client: Client,
        room: Room,
        intent: CallIntent,
        audio: CallAudio,
        parent: &CancellationToken,
    ) -> Result<Self, CoreError> {
        let stop = parent.child_token();
        let (state, receiver) = watch::channel(CallState {
            phase: CallPhase::Connecting,
            microphone: true,
            speaking: false,
            members: Vec::new(),
            ended_reason: None,
        });
        let (commands, commands_out) = mpsc::unbounded_channel();
        tokio::spawn(run(
            client,
            room,
            intent,
            audio,
            commands_out,
            state,
            stop.clone(),
        ));
        Ok(Self {
            state: receiver,
            commands,
            stop,
        })
    }

    /// The call's state now and as it changes. It ends with phase `Ended`.
    pub fn watch(&self) -> watch::Receiver<CallState> {
        self.state.clone()
    }

    /// Turns this device's microphone on or off. Off stops capture, not
    /// only sending.
    pub async fn set_microphone(&self, on: bool) -> Result<(), CoreError> {
        let (reply, result) = oneshot::channel();
        self.commands
            .send(Command::Microphone(on, reply))
            .map_err(|_| ended())?;
        result.await.map_err(|_| ended())?
    }

    /// Leaves the call and waits until this device's membership has ended.
    pub async fn leave(&self) {
        self.stop.cancel();
        let mut state = self.state.clone();
        // An error means the driver is gone, which is the same.
        let _ = state
            .wait_for(|state| state.phase == CallPhase::Ended)
            .await;
    }
}

impl Drop for CallSession {
    fn drop(&mut self) {
        // The driver leaves on its own.
        self.stop.cancel();
    }
}

fn ended() -> CoreError {
    CoreError::new(CoreErrorKind::Closed, "This call has ended.", false)
}

/// Connects the call, then follows it until it ends. Commands sent while it
/// connects wait until it has.
async fn run(
    client: Client,
    room: Room,
    intent: CallIntent,
    audio: CallAudio,
    commands: mpsc::UnboundedReceiver<Command>,
    state: watch::Sender<CallState>,
    stop: CancellationToken,
) {
    match connect(client, room, intent, audio, &stop).await {
        Ok((call, rtc, updates, events)) => {
            state.send_replace(call.snapshot());
            call_driver(call, rtc, updates, events, commands, state, stop).await;
        }
        Err(failure) => state.send_modify(|current| {
            current.phase = CallPhase::Ended;
            current.ended_reason = failure.map(|error| error.message);
        }),
    }
}

/// A connected call's parts, for the driver.
type Connected = (
    Driver,
    RtcCall,
    mpsc::UnboundedReceiver<CallUpdate>,
    mpsc::UnboundedReceiver<RoomEvent>,
);

/// Joins the call's membership and media. Fails with the reason, or with
/// none when `stop` was cancelled first; either way nothing is left joined.
async fn connect(
    client: Client,
    room: Room,
    intent: CallIntent,
    audio: CallAudio,
    stop: &CancellationToken,
) -> Result<Connected, Option<CoreError>> {
    // Before joining, so others never see a device that cannot be heard.
    let (audio_owner, asking) = match &audio {
        CallAudio::Platform => {
            let access = microphone::access();
            if access == microphone::Access::Refused {
                return Err(Some(microphone_refused()));
            }
            let owner = tokio::select! {
                _ = stop.cancelled() => return Err(None),
                owner = tokio::time::timeout(AUDIO_WAIT, PLATFORM_AUDIO.clone().lock_owned()) => {
                    owner.map_err(|_| {
                        Some(CoreError::new(
                            CoreErrorKind::InvalidInput,
                            "Leave your other call first: one call at a time can use the microphone.",
                            true,
                        ))
                    })?
                }
            };
            (Some(owner), access == microphone::Access::Undecided)
        }
        #[cfg(test)]
        CallAudio::Pushed(_) => (None, false),
    };
    if stop.is_cancelled() {
        return Err(None);
    }
    let (rtc, updates) = RtcCall::join(client, room, intent).await.map_err(Some)?;
    // From here this device is a member: every way out leaves first, while
    // the audio lock is still held so a new join cannot overtake the leave.
    if stop.is_cancelled() {
        rtc.leave().await;
        return Err(None);
    }
    let identity = rtc.identity();
    let device = match open_audio(&audio) {
        Ok(device) => device,
        Err(error) => {
            rtc.leave().await;
            return Err(Some(error));
        }
    };
    let (url, jwt) = rtc.sfu();
    let connected = tokio::select! {
        _ = stop.cancelled() => None,
        connected = CallMedia::connect(url, jwt, &identity) => Some(connected),
    };
    let (media, events) = match connected {
        Some(Ok(connected)) => connected,
        Some(Err(error)) => {
            rtc.leave().await;
            return Err(Some(error));
        }
        None => {
            rtc.leave().await;
            return Err(None);
        }
    };
    let source = match &audio {
        CallAudio::Platform => RtcAudioSource::Device,
        #[cfg(test)]
        CallAudio::Pushed(source) => RtcAudioSource::Native(source.clone()),
    };
    let track = match media.publish_microphone(source).await {
        Ok(track) if !stop.is_cancelled() => track,
        published => {
            media.close().await;
            rtc.leave().await;
            return Err(published.err());
        }
    };
    let call = Driver {
        media,
        device,
        audio_owner,
        asking,
        track,
        members: Vec::new(),
        microphone: true,
        phase: CallPhase::Connected,
        ended_reason: None,
    };
    Ok((call, rtc, updates, events))
}

/// The platform audio device, kept open for the call; none for pushed audio.
fn open_audio(audio: &CallAudio) -> Result<Option<livekit::PlatformAudio>, CoreError> {
    match audio {
        CallAudio::Platform => livekit::PlatformAudio::new().map(Some).map_err(|_| {
            CoreError::new(
                CoreErrorKind::InvalidInput,
                "Could not open the microphone and speakers.",
                true,
            )
        }),
        #[cfg(test)]
        CallAudio::Pushed(_) => Ok(None),
    }
}

struct Driver {
    media: CallMedia,
    device: Option<livekit::PlatformAudio>,
    /// Kept until the call has left; see `PLATFORM_AUDIO`.
    audio_owner: Option<OwnedMutexGuard<()>>,
    /// Microphone access was undecided at join: the system is asking.
    asking: bool,
    track: LocalAudioTrack,
    members: Vec<CallParticipant>,
    microphone: bool,
    phase: CallPhase,
    ended_reason: Option<String>,
}

impl Driver {
    fn snapshot(&self) -> CallState {
        let room = self.media.room();
        let remote = room.remote_participants();
        let members = self
            .members
            .iter()
            .map(|member| {
                let participant = remote.get(&ParticipantIdentity(member.identity.clone()));
                CallMemberState {
                    user_id: member.user_id.clone(),
                    device_id: member.device_id.clone(),
                    bloat: member.bloat,
                    connected: participant.is_some(),
                    speaking: participant.is_some_and(|p| p.is_speaking()),
                    microphone: participant.is_some_and(|p| {
                        p.track_publications().values().any(|publication| {
                            publication.source() == TrackSource::Microphone
                                && !publication.is_muted()
                        })
                    }),
                }
            })
            .collect();
        CallState {
            phase: self.phase,
            microphone: self.microphone,
            speaking: self.microphone && room.local_participant().is_speaking(),
            members,
            ended_reason: self.ended_reason.clone(),
        }
    }

    fn set_microphone(&mut self, on: bool) -> Result<(), CoreError> {
        if on {
            if let Some(audio) = &self.device {
                audio.start_recording().map_err(|_| {
                    CoreError::new(
                        CoreErrorKind::InvalidInput,
                        "Could not turn on the microphone.",
                        true,
                    )
                })?;
            }
            self.track.unmute();
        } else {
            self.track.mute();
            self.stop_capture();
        }
        self.microphone = on;
        Ok(())
    }

    /// With the microphone off, nothing records: the system's microphone
    /// indicator goes out too.
    fn stop_capture(&self) {
        if let Some(audio) = &self.device {
            let _ = audio.stop_recording();
        }
    }

    /// Follows a media event. Returns false once the media connection has
    /// ended for good.
    fn follow(&mut self, event: &RoomEvent) -> bool {
        match event {
            RoomEvent::Reconnecting => self.phase = CallPhase::Reconnecting,
            RoomEvent::Reconnected => {
                self.phase = CallPhase::Connected;
                // A new connection may restart capture and add encryptors.
                if !self.microphone {
                    self.stop_capture();
                }
                self.media.encrypt_local_tracks();
            }
            RoomEvent::LocalTrackPublished { .. } => self.media.encrypt_local_tracks(),
            RoomEvent::Disconnected { reason } => {
                self.ended_reason = disconnected(*reason).map(str::to_owned);
                return false;
            }
            // LiveKit sends this just before `Disconnected`, which says why.
            RoomEvent::ConnectionStateChanged(ConnectionState::Disconnected) => {}
            _ => {}
        }
        true
    }
}

async fn call_driver(
    mut call: Driver,
    rtc: RtcCall,
    mut updates: mpsc::UnboundedReceiver<CallUpdate>,
    mut events: mpsc::UnboundedReceiver<RoomEvent>,
    mut commands: mpsc::UnboundedReceiver<Command>,
    state: watch::Sender<CallState>,
    stop: CancellationToken,
) {
    let publish = |call: &Driver| {
        let next = call.snapshot();
        state.send_if_modified(|current| {
            let changed = *current != next;
            if changed {
                *current = next;
            }
            changed
        });
    };
    let mut access = tokio::time::interval(ACCESS_CHECK);
    loop {
        tokio::select! {
            _ = stop.cancelled() => break,
            _ = access.tick(), if call.asking => match microphone::access() {
                microphone::Access::Undecided => {}
                microphone::Access::Granted => call.asking = false,
                microphone::Access::Refused => {
                    call.ended_reason = Some(microphone_refused().message);
                    break;
                }
            },
            update = updates.recv() => match update {
                Some(CallUpdate::Ended(reason)) => {
                    call.ended_reason = Some(reason);
                    break;
                }
                Some(update) => {
                    call.media.apply(&update);
                    if let CallUpdate::Participants(members) = update {
                        call.members = members;
                    }
                }
                None => {
                    call.ended_reason = Some("The call ended.".to_owned());
                    break;
                }
            },
            event = events.recv() => match event {
                Some(event) => {
                    if !call.follow(&event) {
                        break;
                    }
                }
                None => {
                    call.ended_reason = Some("The connection to the call was lost.".to_owned());
                    break;
                }
            },
            command = commands.recv() => match command {
                Some(Command::Microphone(on, reply)) => {
                    let _ = reply.send(call.set_microphone(on));
                }
                None => break,
            },
        }
        publish(&call);
    }
    // Stop sending before leaving, so nothing is heard after the leave.
    call.track.mute();
    call.stop_capture();
    let Driver {
        media,
        device,
        audio_owner,
        ended_reason,
        ..
    } = call;
    media.close().await;
    drop(device);
    rtc.leave().await;
    // Only now may another call open the audio device and join: a new
    // membership in this room cannot be overwritten by this call's leave.
    drop(audio_owner);
    state.send_modify(|current| {
        current.phase = CallPhase::Ended;
        current.ended_reason = ended_reason;
        current.speaking = false;
        current.members.clear();
    });
}

/// Why the media connection ended, as the interface says it; none when this
/// device ended it.
fn disconnected(reason: DisconnectReason) -> Option<&'static str> {
    match reason {
        DisconnectReason::ClientInitiated => None,
        DisconnectReason::DuplicateIdentity => {
            Some("This device joined the call again from somewhere else.")
        }
        DisconnectReason::ParticipantRemoved => Some("You were removed from the call."),
        DisconnectReason::RoomDeleted | DisconnectReason::RoomClosed => Some("The call ended."),
        _ => Some("The connection to the call was lost."),
    }
}
