//! A joined call as the app sees it: the MatrixRTC membership, the encrypted
//! LiveKit room, this device's microphone, speakers and camera, the videos
//! the app shows, and one state the interface follows. macOS only for now;
//! see docs/calls-plan.md.

use std::{
    sync::{Arc, LazyLock},
    time::Duration,
};

use livekit::{
    ConnectionState, DisconnectReason, RoomEvent,
    id::{ParticipantIdentity, TrackSid},
    track::{LocalAudioTrack, LocalVideoTrack, RemoteTrack, TrackSource},
    webrtc::{
        audio_source::RtcAudioSource,
        video_source::RtcVideoSource,
        video_source::{VideoResolution, native::NativeVideoSource},
        video_track::RtcVideoTrack,
    },
};
use matrix_sdk::{Client, Room};
use tokio::sync::{Mutex, OwnedMutexGuard, mpsc, oneshot, watch};
use tokio_util::sync::CancellationToken;

use super::{
    CallIntent, CallParticipant, CallUpdate, RtcCall,
    camera::{self, Access, Device},
    media::CallMedia,
    screen,
    state::{CallMemberState, CallPhase, CallState, ScreenShare, VideoSize, VideoSource},
    video::{self, VideoSink},
};
use crate::{
    api::types::{CoreError, CoreErrorKind},
    ffi::StreamSink,
};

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

/// Where this device's camera and shared screen come from.
pub enum CallVideo {
    /// The Mac's default camera through AVFoundation, and a window or
    /// display picked in ScreenCaptureKit's picker.
    Platform,
    /// Frames pushed by the caller. Tests use this so that nothing opens the
    /// camera or the picker.
    #[cfg(test)]
    Pushed {
        camera: NativeVideoSource,
        screen: NativeVideoSource,
    },
}

/// A change to this device's screen sharing.
enum ScreenCommand {
    /// Capture what was picked (always the pushed source in tests), shown
    /// only here until shared.
    Preview(Option<screen::Picked>),
    Share,
    Stop,
}

/// A video a view shows: its track, and what ends the view.
type Shown = (RtcVideoTrack, CancellationToken);

enum Command {
    Microphone(bool, oneshot::Sender<Result<(), CoreError>>),
    Camera(bool, oneshot::Sender<Result<(), CoreError>>),
    Screen(ScreenCommand, oneshot::Sender<Result<(), CoreError>>),
    Show {
        user_id: String,
        device_id: String,
        source: VideoSource,
        reply: oneshot::Sender<Option<Shown>>,
    },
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

/// A joined call. Dropping it leaves the call in the background; `leave`
/// waits until the membership has ended.
pub struct CallSession {
    state: watch::Receiver<CallState>,
    commands: mpsc::UnboundedSender<Command>,
    stop: CancellationToken,
    /// The camera and screen are the Mac's, so the camera may need access
    /// and the screen is picked in the system's picker.
    platform_video: bool,
}

impl CallSession {
    /// Joins `room`'s call with this device's microphone on and its camera
    /// off. The call is returned at once, connecting; a join that fails ends
    /// it with the reason. Leaving, or cancelling `parent`, ends it at any
    /// point, including while it connects, without leaving a membership
    /// behind.
    pub async fn join(
        client: Client,
        room: Room,
        intent: CallIntent,
        audio: CallAudio,
        video: CallVideo,
        parent: &CancellationToken,
    ) -> Result<Self, CoreError> {
        let stop = parent.child_token();
        let platform_video = matches!(video, CallVideo::Platform);
        let (state, receiver) = watch::channel(CallState {
            phase: CallPhase::Connecting,
            camera: false,
            screen: ScreenShare::Off,
            notice: None,
            microphone: true,
            speaking: false,
            members: Vec::new(),
            ended_reason: None,
        });
        let (commands, commands_out) = mpsc::unbounded_channel();
        let joining = Joining {
            client,
            room,
            intent,
            audio,
            video,
        };
        tokio::spawn(run(joining, commands_out, state, stop.clone()));
        Ok(Self {
            state: receiver,
            commands,
            stop,
            platform_video,
        })
    }

    /// The call's state now and as it changes. It ends with phase `Ended`.
    /// A change made through this call (microphone, camera, screen) shows in
    /// it before the change returns.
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

    /// Turns this device's camera on or off. On asks for camera access first
    /// if macOS never has; off stops capture, so the camera light goes out.
    /// iOS cannot turn it on yet.
    pub async fn set_camera(&self, on: bool) -> Result<(), CoreError> {
        #[cfg(target_os = "ios")]
        if on && self.platform_video {
            return Err(camera::unsupported());
        }
        if on && self.platform_video && camera::ask(Device::Camera).await == Access::Refused {
            return Err(camera::camera_refused());
        }
        let (reply, result) = oneshot::channel();
        self.commands
            .send(Command::Camera(on, reply))
            .map_err(|_| ended())?;
        result.await.map_err(|_| ended())?
    }

    /// Shows the system's picker, then captures what the user picked and
    /// shows it only on this device (its own screen view) until
    /// [`CallSession::share_screen`]. False when the user cancelled. Picking
    /// again replaces what is captured.
    pub async fn preview_screen(&self) -> Result<bool, CoreError> {
        let picked = if self.platform_video {
            match screen::pick().await? {
                Some(picked) => Some(picked),
                None => return Ok(false),
            }
        } else {
            None
        };
        self.screen(ScreenCommand::Preview(picked)).await?;
        Ok(true)
    }

    /// Sends the previewed screen to the call.
    pub async fn share_screen(&self) -> Result<(), CoreError> {
        self.screen(ScreenCommand::Share).await
    }

    /// Stops sharing or previewing the screen, and stops capture.
    pub async fn stop_screen(&self) -> Result<(), CoreError> {
        self.screen(ScreenCommand::Stop).await
    }

    async fn screen(&self, command: ScreenCommand) -> Result<(), CoreError> {
        let (reply, result) = oneshot::channel();
        self.commands
            .send(Command::Screen(command, reply))
            .map_err(|_| ended())?;
        result.await.map_err(|_| ended())?
    }

    /// Shows a device's video in `sink` until that video ends, the call
    /// ends, or the caller stops listening to `sizes`, which first receives
    /// each new frame size. This device's own camera shows what it sends.
    /// A video that is not being received ends at once. Nothing reaches the
    /// sink after this returns.
    pub async fn show_video(
        &self,
        user_id: String,
        device_id: String,
        source: VideoSource,
        sink: VideoSink,
        sizes: StreamSink<VideoSize>,
    ) -> Result<(), CoreError> {
        let (reply, found) = oneshot::channel();
        self.commands
            .send(Command::Show {
                user_id,
                device_id,
                source,
                reply,
            })
            .map_err(|_| ended())?;
        if let Some((track, stop)) = found.await.map_err(|_| ended())? {
            // However the view ends (or is dropped), the driver forgets it.
            let _forget = stop.clone().drop_guard();
            video::render(track, sink, sizes, stop).await;
        }
        Ok(())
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

/// What a call joins with.
struct Joining {
    client: Client,
    room: Room,
    intent: CallIntent,
    audio: CallAudio,
    video: CallVideo,
}

/// Connects the call, then follows it until it ends. Commands sent while it
/// connects wait until it has.
async fn run(
    joining: Joining,
    commands: mpsc::UnboundedReceiver<Command>,
    state: watch::Sender<CallState>,
    stop: CancellationToken,
) {
    match connect(joining, &stop).await {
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
    joining: Joining,
    stop: &CancellationToken,
) -> Result<Connected, Option<CoreError>> {
    let Joining {
        client,
        room,
        intent,
        audio,
        video,
    } = joining;
    let own = (
        client
            .user_id()
            .map(ToString::to_string)
            .unwrap_or_default(),
        client
            .device_id()
            .map(ToString::to_string)
            .unwrap_or_default(),
    );
    // Before joining, so others never see a device that cannot be heard.
    let (audio_owner, asking) = match &audio {
        CallAudio::Platform => {
            let access = camera::access(Device::Microphone);
            if access == Access::Refused {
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
            (Some(owner), access == Access::Undecided)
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
        own,
        device,
        audio_owner,
        asking,
        track,
        video,
        camera: None,
        screen: None,
        screen_stops: mpsc::unbounded_channel(),
        shown: Vec::new(),
        stray: Vec::new(),
        notice: None,
        members: Vec::new(),
        microphone: true,
        phase: CallPhase::Connected,
        ended_reason: None,
    };
    Ok((call, rtc, updates, events))
}

fn nothing_picked() -> CoreError {
    CoreError::new(
        CoreErrorKind::InvalidInput,
        "Pick a window or display to share first.",
        false,
    )
}

/// Whether `participant` sends unmuted video from `source` that this
/// device receives.
fn sends(participant: &livekit::prelude::RemoteParticipant, source: TrackSource) -> bool {
    participant
        .track_publications()
        .values()
        .any(|publication| {
            publication.source() == source
                && !publication.is_muted()
                && publication.track().is_some()
        })
}

fn camera_failed() -> CoreError {
    CoreError::new(
        CoreErrorKind::InvalidInput,
        "Could not turn on the camera.",
        true,
    )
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

/// What a view shows.
#[derive(Clone, Debug, PartialEq, Eq)]
enum Viewed {
    /// This device's camera, whatever its publication is called after a
    /// reconnect republished it.
    OwnCamera,
    /// This device's shared or previewed screen.
    OwnScreen,
    /// A track received from another device.
    Remote(TrackSid),
}

/// How long the Mac camera may send nothing before it counts as stopped.
const CAMERA_STALL: Duration = Duration::from_secs(5);

fn camera_stopped() -> String {
    "Your camera stopped sending video. Another app may be using it, or it was disconnected."
        .to_owned()
}

/// This device's screen while it is previewed or shared.
struct OwnScreen {
    track: LocalVideoTrack,
    /// The running capture; none for pushed frames.
    capture: Option<screen::ScreenCapture>,
    /// Sent to the call, not only previewed.
    shared: bool,
}

/// This device's camera while it is on.
struct OwnCamera {
    track: LocalVideoTrack,
    /// The running Mac camera; none for pushed frames.
    capture: Option<camera::Camera>,
    /// Frames captured when last looked at, and when that changed.
    seen: (u64, std::time::Instant),
}

struct Driver {
    media: CallMedia,
    /// This device's user and device IDs.
    own: (String, String),
    device: Option<livekit::PlatformAudio>,
    /// Kept until the call has left; see `PLATFORM_AUDIO`.
    audio_owner: Option<OwnedMutexGuard<()>>,
    /// Microphone access was undecided at join: the system is asking.
    asking: bool,
    track: LocalAudioTrack,
    video: CallVideo,
    camera: Option<OwnCamera>,
    screen: Option<OwnScreen>,
    /// Why screen capture stopped without being asked to.
    screen_stops: (
        mpsc::UnboundedSender<String>,
        mpsc::UnboundedReceiver<String>,
    ),
    /// The videos views show, until each ends.
    shown: Vec<(Viewed, CancellationToken)>,
    /// Camera publications a reconnect brought back after the camera went
    /// off, to unpublish.
    stray: Vec<TrackSid>,
    /// Something the user should know that did not end the call.
    notice: Option<String>,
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
                    camera: participant.is_some_and(|p| sends(p, TrackSource::Camera)),
                    screen: participant.is_some_and(|p| sends(p, TrackSource::Screenshare)),
                }
            })
            .collect();
        CallState {
            phase: self.phase,
            microphone: self.microphone,
            camera: self.camera.is_some(),
            screen: match &self.screen {
                None => ScreenShare::Off,
                Some(OwnScreen { shared: false, .. }) => ScreenShare::Preview,
                Some(OwnScreen { shared: true, .. }) => ScreenShare::Sharing,
            },
            speaking: self.microphone && room.local_participant().is_speaking(),
            members,
            notice: self.notice.clone(),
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

    async fn set_camera(&mut self, on: bool, stop: &CancellationToken) -> Result<(), CoreError> {
        if on == self.camera.is_some() {
            return Ok(());
        }
        self.notice = None;
        if !on {
            self.stop_camera().await;
            return Ok(());
        }
        let source = match &self.video {
            CallVideo::Platform => NativeVideoSource::new(
                VideoResolution {
                    width: camera::WIDTH,
                    height: camera::HEIGHT,
                },
                false,
            ),
            #[cfg(test)]
            CallVideo::Pushed { camera, .. } => camera.clone(),
        };
        let capture = match &self.video {
            CallVideo::Platform => {
                let source = source.clone();
                let started = tokio::task::spawn_blocking(move || camera::Camera::start(source))
                    .await
                    .map_err(|_| camera_failed())??;
                Some(started)
            }
            #[cfg(test)]
            CallVideo::Pushed { .. } => None,
        };
        // Leaving does not wait for a slow publish.
        let published = tokio::select! {
            _ = stop.cancelled() => Err(ended()),
            published = self.media.publish_camera(source) => published,
        };
        match published {
            Ok(track) => {
                let seen = (
                    capture.as_ref().map_or(0, camera::Camera::frames),
                    std::time::Instant::now(),
                );
                self.camera = Some(OwnCamera {
                    track,
                    capture,
                    seen,
                });
                Ok(())
            }
            Err(error) => {
                if let Some(capture) = capture {
                    let _ = tokio::task::spawn_blocking(move || capture.stop()).await;
                }
                Err(error)
            }
        }
    }

    /// Stops sending camera video and stops capture, which turns the camera
    /// light off. Views of it end.
    async fn stop_camera(&mut self) {
        let Some(OwnCamera { track, capture, .. }) = self.camera.take() else {
            return;
        };
        self.end_shown(|viewed| *viewed == Viewed::OwnCamera);
        self.media.unpublish(&track.sid()).await;
        if let Some(capture) = capture {
            let _ = tokio::task::spawn_blocking(move || capture.stop()).await;
        }
    }

    async fn change_screen(
        &mut self,
        command: ScreenCommand,
        stop: &CancellationToken,
    ) -> Result<(), CoreError> {
        match command {
            ScreenCommand::Preview(picked) => {
                self.stop_screen().await;
                self.notice = None;
                let (source, capture) = match (&self.video, picked) {
                    (CallVideo::Platform, Some(picked)) => {
                        let source = NativeVideoSource::new(
                            VideoResolution {
                                width: picked.width,
                                height: picked.height,
                            },
                            true,
                        );
                        let capture = screen::ScreenCapture::start(
                            picked,
                            source.clone(),
                            self.screen_stops.0.clone(),
                        )
                        .await?;
                        (source, Some(capture))
                    }
                    #[cfg(test)]
                    (CallVideo::Pushed { screen, .. }, _) => (screen.clone(), None),
                    (CallVideo::Platform, None) => return Err(nothing_picked()),
                };
                let track =
                    LocalVideoTrack::create_video_track("screen", RtcVideoSource::Native(source));
                self.screen = Some(OwnScreen {
                    track,
                    capture,
                    shared: false,
                });
                Ok(())
            }
            ScreenCommand::Share => {
                let Some(own) = &self.screen else {
                    return Err(nothing_picked());
                };
                if own.shared {
                    return Ok(());
                }
                let track = own.track.clone();
                tokio::select! {
                    _ = stop.cancelled() => return Err(ended()),
                    published = self.media.publish_screen(track) => published?,
                }
                if let Some(own) = &mut self.screen {
                    own.shared = true;
                }
                Ok(())
            }
            ScreenCommand::Stop => {
                self.stop_screen().await;
                Ok(())
            }
        }
    }

    /// Stops sharing and capturing the screen. Views of it end.
    async fn stop_screen(&mut self) {
        let Some(OwnScreen {
            track,
            capture,
            shared,
        }) = self.screen.take()
        else {
            return;
        };
        self.end_shown(|viewed| *viewed == Viewed::OwnScreen);
        if shared {
            self.media.unpublish(&track.sid()).await;
        }
        if let Some(capture) = capture {
            capture.stop().await;
        }
    }

    /// Turns the Mac camera off, saying why, once it has sent nothing for a
    /// while: it was taken by another app, or disconnected.
    async fn check_camera(&mut self) {
        let Some(camera) = &mut self.camera else {
            return;
        };
        let Some(capture) = &camera.capture else {
            return;
        };
        let frames = capture.frames();
        if frames != camera.seen.0 {
            camera.seen = (frames, std::time::Instant::now());
        } else if camera.seen.1.elapsed() >= CAMERA_STALL {
            self.stop_camera().await;
            self.notice = Some(camera_stopped());
        }
    }

    /// The track a view of this device's or another's video shows.
    fn video(
        &self,
        user_id: &str,
        device_id: &str,
        source: VideoSource,
    ) -> Option<(Viewed, RtcVideoTrack)> {
        let wanted = match source {
            VideoSource::Camera => TrackSource::Camera,
            VideoSource::Screen => TrackSource::Screenshare,
        };
        if (user_id, device_id) == (self.own.0.as_str(), self.own.1.as_str()) {
            return match (source, &self.camera, &self.screen) {
                (VideoSource::Camera, Some(camera), _) => {
                    Some((Viewed::OwnCamera, camera.track.rtc_track()))
                }
                (VideoSource::Screen, _, Some(screen)) => {
                    Some((Viewed::OwnScreen, screen.track.rtc_track()))
                }
                _ => None,
            };
        }
        let member = self
            .members
            .iter()
            .find(|member| member.user_id == user_id && member.device_id == device_id)?;
        let participant = self
            .media
            .room()
            .remote_participants()
            .get(&ParticipantIdentity(member.identity.clone()))?
            .clone();
        participant
            .track_publications()
            .into_values()
            .filter(|publication| publication.source() == wanted)
            .find_map(|publication| match publication.track()? {
                RemoteTrack::Video(track) => {
                    Some((Viewed::Remote(publication.sid()), track.rtc_track()))
                }
                RemoteTrack::Audio(_) => None,
            })
    }

    fn show(
        &mut self,
        user_id: &str,
        device_id: &str,
        source: VideoSource,
        stop: &CancellationToken,
    ) -> Option<Shown> {
        let (viewed, track) = self.video(user_id, device_id, source)?;
        let ends = stop.child_token();
        self.shown.push((viewed, ends.clone()));
        Some((track, ends))
    }

    /// Ends the views `gone` matches, and forgets views that have ended.
    fn end_shown(&mut self, gone: impl Fn(&Viewed) -> bool) {
        self.shown.retain(|(viewed, ends)| {
            let keep = !gone(viewed) && !ends.is_cancelled();
            if !keep {
                ends.cancel();
            }
            keep
        });
    }

    /// Ends the views whose track is no longer received or sent.
    fn end_lost_videos(&mut self) {
        if self.shown.is_empty() {
            return;
        }
        let (camera, screen) = (self.camera.is_some(), self.screen.is_some());
        let remote: Vec<TrackSid> = self
            .media
            .room()
            .remote_participants()
            .values()
            .flat_map(|participant| participant.track_publications().into_values())
            .filter(|publication| publication.track().is_some())
            .map(|publication| publication.sid())
            .collect();
        self.end_shown(|viewed| match viewed {
            Viewed::OwnCamera => !camera,
            Viewed::OwnScreen => !screen,
            Viewed::Remote(sid) => !remote.contains(sid),
        });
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
            RoomEvent::LocalTrackPublished { publication, .. } => {
                self.media.encrypt_local_tracks();
                // The camera or screen went off while a reconnect was
                // republishing it.
                let gone = match publication.source() {
                    TrackSource::Camera => self.camera.is_none(),
                    TrackSource::Screenshare => !self.screen.as_ref().is_some_and(|own| own.shared),
                    _ => false,
                };
                if gone {
                    self.stray.push(publication.sid());
                }
            }
            // A new subscription is a new track: views of the old one end,
            // and the app shows the new one.
            RoomEvent::TrackSubscribed { publication, .. } => {
                let sid = publication.sid();
                self.end_shown(|viewed| *viewed == Viewed::Remote(sid.clone()));
            }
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
    let mut camera_check = tokio::time::interval(ACCESS_CHECK);
    loop {
        tokio::select! {
            _ = stop.cancelled() => break,
            _ = access.tick(), if call.asking => match camera::access(Device::Microphone) {
                Access::Undecided => {}
                Access::Granted => call.asking = false,
                Access::Refused => {
                    call.ended_reason = Some(microphone_refused().message);
                    break;
                }
            },
            _ = camera_check.tick(), if call.camera.as_ref().is_some_and(|camera| camera.capture.is_some()) => {
                call.check_camera().await;
            }
            Some(reason) = call.screen_stops.1.recv() => {
                if call.screen.is_some() {
                    call.stop_screen().await;
                    call.notice = Some(reason);
                }
            }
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
            // A change shows in the state before its caller hears it is done.
            command = commands.recv() => match command {
                Some(Command::Microphone(on, reply)) => {
                    let changed = call.set_microphone(on);
                    publish(&call);
                    let _ = reply.send(changed);
                }
                Some(Command::Camera(on, reply)) => {
                    let changed = call.set_camera(on, &stop).await;
                    publish(&call);
                    let _ = reply.send(changed);
                }
                Some(Command::Screen(command, reply)) => {
                    let changed = call.change_screen(command, &stop).await;
                    publish(&call);
                    let _ = reply.send(changed);
                }
                Some(Command::Show { user_id, device_id, source, reply }) => {
                    let _ = reply.send(call.show(&user_id, &device_id, source, &stop));
                }
                None => break,
            },
        }
        for sid in std::mem::take(&mut call.stray) {
            call.media.unpublish(&sid).await;
        }
        call.end_lost_videos();
        publish(&call);
    }
    // Stop sending before leaving, so nothing is heard or seen after the
    // leave.
    call.end_shown(|_| true);
    call.track.mute();
    call.stop_capture();
    call.stop_camera().await;
    call.stop_screen().await;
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
        current.camera = false;
        current.screen = ScreenShare::Off;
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
