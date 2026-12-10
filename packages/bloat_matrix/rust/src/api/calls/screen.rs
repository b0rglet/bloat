//! Sharing a window, an app or a display through ScreenCaptureKit, picked in
//! the system's own picker (macOS 14 and later). The picker grants capture of
//! only what the user picked, without the Screen Recording permission, and
//! macOS shows that the screen is being shared. Frames reach WebRTC as
//! IOSurface-backed NV12 `CVPixelBuffer`s, without a copy.

use std::{
    sync::{
        Arc, Mutex,
        atomic::{AtomicIsize, Ordering},
    },
    time::{Duration, Instant},
};

use block2::RcBlock;
use dispatch2::{DispatchQueue, DispatchRetained};
use livekit::webrtc::{
    prelude::{VideoFrame, VideoRotation},
    video_frame::native::NativeBuffer,
    video_source::native::NativeVideoSource,
};
use objc2::{
    AllocAnyThread, DefinedClass, Message, available, define_class, msg_send,
    rc::Retained,
    runtime::{NSObject, NSObjectProtocol, ProtocolObject},
};
use objc2_core_foundation::CFRetained;
use objc2_core_media::{CMSampleBuffer, CMTime, CMTimeFlags};
use objc2_core_video::{CVPixelBuffer, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange};
use objc2_foundation::NSError;
use objc2_screen_capture_kit::{
    SCContentFilter, SCContentSharingPicker, SCContentSharingPickerMode,
    SCContentSharingPickerObserver, SCStream, SCStreamConfiguration, SCStreamDelegate,
    SCStreamOutput, SCStreamOutputType,
};
use tokio::sync::{mpsc, oneshot};
use tokio_util::sync::CancellationToken;

use crate::api::types::{CoreError, CoreErrorKind};

/// The largest frames shared, keeping the shape of what is shared: 1080p
/// while every client gets software-encoded VP8 (docs/calls-plan.md).
const MAX_WIDTH: f64 = 1920.0;
const MAX_HEIGHT: f64 = 1080.0;
/// Frames per second while sharing.
const FRAME_RATE: i32 = 30;
/// ScreenCaptureKit makes no frames while nothing changes; the last one is
/// sent again this often, so new viewers and a recovering encoder get one.
const IDLE_REPEAT: Duration = Duration::from_millis(250);

pub(super) fn unsupported() -> CoreError {
    CoreError::new(
        CoreErrorKind::InvalidInput,
        "Screen sharing needs macOS 14 or later.",
        false,
    )
}

fn failed() -> CoreError {
    CoreError::new(
        CoreErrorKind::InvalidInput,
        "Could not share your screen.",
        true,
    )
}

/// The picker is active, so macOS offers this app as a place to share to,
/// while any of these exist: one for each pick under way, each picked
/// filter, and each capture. Changes are made in order on the main queue.
struct PickerActive(());

static PICKER_USERS: AtomicIsize = AtomicIsize::new(0);

fn picker_users(change: isize) {
    DispatchQueue::main().exec_async(move || {
        let users = PICKER_USERS.fetch_add(change, Ordering::SeqCst) + change;
        unsafe { SCContentSharingPicker::sharedPicker().setActive(users > 0) };
    });
}

impl PickerActive {
    fn new() -> Self {
        picker_users(1);
        Self(())
    }
}

impl Drop for PickerActive {
    fn drop(&mut self) {
        picker_users(-1);
    }
}

/// A content filter, which is immutable once the picker made it.
struct Filter(Retained<SCContentFilter>);
unsafe impl Send for Filter {}

/// A picked window, app or display, and the size its frames are captured at.
pub(super) struct Picked {
    filter: Filter,
    pub width: u32,
    pub height: u32,
    _active: PickerActive,
}

type Answer = Result<Option<Filter>, CoreError>;

struct PickerIvars {
    answer: Mutex<Option<oneshot::Sender<Answer>>>,
}

define_class!(
    // SAFETY: NSObject has no subclassing requirements, and the class does
    // not implement Drop.
    #[unsafe(super(NSObject))]
    #[name = "BloatCallScreenPickerObserver"]
    #[ivars = PickerIvars]
    struct PickerObserver;

    unsafe impl NSObjectProtocol for PickerObserver {}

    unsafe impl SCContentSharingPickerObserver for PickerObserver {
        #[unsafe(method(contentSharingPicker:didCancelForStream:))]
        fn cancelled(&self, picker: &SCContentSharingPicker, _stream: Option<&SCStream>) {
            self.answer(picker, Ok(None));
        }

        #[unsafe(method(contentSharingPicker:didUpdateWithFilter:forStream:))]
        fn picked(
            &self,
            picker: &SCContentSharingPicker,
            filter: &SCContentFilter,
            _stream: Option<&SCStream>,
        ) {
            self.answer(picker, Ok(Some(Filter(filter.retain()))));
        }

        #[unsafe(method(contentSharingPickerStartDidFailWithError:))]
        fn start_failed(&self, _error: &NSError) {
            let picker = unsafe { SCContentSharingPicker::sharedPicker() };
            self.answer(&picker, Err(failed()));
        }
    }
);

impl PickerObserver {
    fn new(answer: oneshot::Sender<Answer>) -> Retained<Self> {
        let this = Self::alloc().set_ivars(PickerIvars {
            answer: Mutex::new(Some(answer)),
        });
        unsafe { msg_send![super(this), init] }
    }

    /// Answers once, then stops observing the picker and lets this observer
    /// go. Every observer hears the picker; only the first answer counts.
    fn answer(&self, picker: &SCContentSharingPicker, answer: Answer) {
        let Some(reply) = self.ivars().answer.lock().unwrap().take() else {
            return;
        };
        unsafe { picker.removeObserver(ProtocolObject::from_ref(self)) };
        WAITING
            .lock()
            .unwrap()
            .retain(|waiting| !std::ptr::eq(&*waiting.0, self));
        // An answer nobody waits for any more drops its filter here.
        let _ = reply.send(answer);
    }
}

/// Observers waiting for the picker, kept alive until each answers (the
/// picker does not keep its observers).
struct Waiting(Retained<PickerObserver>);
// Only kept and dropped, never used from here.
unsafe impl Send for Waiting {}
static WAITING: Mutex<Vec<Waiting>> = Mutex::new(Vec::new());

/// The capture size for `filter`: its content in pixels, within the limit,
/// with even sides as encoders want.
fn capture_size(filter: &SCContentFilter) -> (u32, u32) {
    let (rect, scale) = unsafe { (filter.contentRect(), filter.pointPixelScale()) };
    let scale = if scale > 0.0 { f64::from(scale) } else { 1.0 };
    let width = (rect.size.width * scale).max(2.0);
    let height = (rect.size.height * scale).max(2.0);
    let fit = (MAX_WIDTH / width).min(MAX_HEIGHT / height).min(1.0);
    let even = |side: f64| ((side * fit) as u32 & !1).max(2);
    (even(width), even(height))
}

/// Shows the system's picker and waits for the user's choice: none when they
/// cancel. Only call this from something the user did. The picker stays
/// active (macOS offers this app for sharing) while the pick, and then what
/// was picked and its capture, are kept.
pub(super) async fn pick() -> Result<Option<Picked>, CoreError> {
    if !available!(macos = 14.0) {
        return Err(unsupported());
    }
    let active = PickerActive::new();
    let (answer, answered) = oneshot::channel();
    DispatchQueue::main().exec_async(move || {
        let observer = PickerObserver::new(answer);
        unsafe {
            let picker = SCContentSharingPicker::sharedPicker();
            let configuration = picker.defaultConfiguration();
            configuration.setAllowedPickerModes(
                SCContentSharingPickerMode::SingleWindow
                    | SCContentSharingPickerMode::SingleApplication
                    | SCContentSharingPickerMode::SingleDisplay,
            );
            configuration.setAllowsChangingSelectedContent(false);
            picker.setDefaultConfiguration(&configuration);
            picker.addObserver(ProtocolObject::from_ref(&*observer));
            WAITING.lock().unwrap().push(Waiting(observer));
            picker.present();
        }
    });
    let Some(filter) = answered.await.unwrap_or(Ok(None))? else {
        return Ok(None);
    };
    let (width, height) = capture_size(&filter.0);
    Ok(Some(Picked {
        filter,
        width,
        height,
        _active: active,
    }))
}

/// The last frame captured, and when.
struct Held(CFRetained<CVPixelBuffer>, Instant);
// A CVPixelBuffer's reference count is atomic; its pixels are not touched.
unsafe impl Send for Held {}

/// Sends `pixels` to WebRTC, which takes over a reference of its own.
fn send(source: &NativeVideoSource, pixels: &CFRetained<CVPixelBuffer>) {
    let pixels = CFRetained::into_raw(pixels.clone());
    let buffer = unsafe { NativeBuffer::from_cv_pixel_buffer(pixels.as_ptr().cast()) };
    source.capture_frame(&VideoFrame {
        rotation: VideoRotation::VideoRotation0,
        timestamp_us: 0,
        frame_metadata: None,
        buffer,
    });
}

struct OutputIvars {
    source: NativeVideoSource,
    last: Arc<Mutex<Option<Held>>>,
    /// Told why capture stopped without being asked to.
    stopped: mpsc::UnboundedSender<String>,
}

define_class!(
    // SAFETY: NSObject has no subclassing requirements, and the class does
    // not implement Drop.
    #[unsafe(super(NSObject))]
    #[name = "BloatCallScreenOutput"]
    #[ivars = OutputIvars]
    struct ScreenOutput;

    unsafe impl NSObjectProtocol for ScreenOutput {}

    unsafe impl SCStreamOutput for ScreenOutput {
        #[unsafe(method(stream:didOutputSampleBuffer:ofType:))]
        fn captured(&self, _stream: &SCStream, sample: &CMSampleBuffer, kind: SCStreamOutputType) {
            if kind != SCStreamOutputType::Screen {
                return;
            }
            // Idle and blank frames carry no image: the last one stays.
            let Some(image) = (unsafe { sample.image_buffer() }) else {
                return;
            };
            send(&self.ivars().source, &image);
            *self.ivars().last.lock().unwrap() = Some(Held(image, Instant::now()));
        }
    }

    unsafe impl SCStreamDelegate for ScreenOutput {
        #[unsafe(method(stream:didStopWithError:))]
        fn stopped(&self, _stream: &SCStream, _error: &NSError) {
            let _ = self
                .ivars()
                .stopped
                .send("Screen sharing stopped.".to_owned());
        }

        // macOS 15.2 and later: every shared window closed. The stream would
        // wait for one to open again; sharing ends instead.
        #[unsafe(method(streamDidBecomeInactive:))]
        fn inactive(&self, _stream: &SCStream) {
            let _ = self
                .ivars()
                .stopped
                .send("Screen sharing stopped: the shared window closed.".to_owned());
        }
    }
);

impl ScreenOutput {
    fn new(
        source: NativeVideoSource,
        last: Arc<Mutex<Option<Held>>>,
        stopped: mpsc::UnboundedSender<String>,
    ) -> Retained<Self> {
        let this = Self::alloc().set_ivars(OutputIvars {
            source,
            last,
            stopped,
        });
        unsafe { msg_send![super(this), init] }
    }
}

/// Sends the last frame again while ScreenCaptureKit makes none, until
/// `stop`.
fn repeat_idle(source: NativeVideoSource, last: Arc<Mutex<Option<Held>>>, stop: CancellationToken) {
    tokio::spawn(async move {
        let mut tick = tokio::time::interval(IDLE_REPEAT);
        loop {
            tokio::select! {
                _ = stop.cancelled() => return,
                _ = tick.tick() => {}
            }
            let idle = last
                .lock()
                .unwrap()
                .as_ref()
                .filter(|held| held.1.elapsed() >= IDLE_REPEAT)
                .map(|held| held.0.clone());
            if let Some(pixels) = idle {
                send(&source, &pixels);
            }
        }
    });
}

/// A ScreenCaptureKit completion handler, and whether it succeeded once it
/// has run. The handler is copied by the call it is given to, so it can go
/// before the wait.
fn completion() -> (RcBlock<dyn Fn(*mut NSError)>, oneshot::Receiver<bool>) {
    let (done, finished) = oneshot::channel();
    let done = Mutex::new(Some(done));
    let handler = RcBlock::new(move |error: *mut NSError| {
        if let Some(done) = done.lock().unwrap().take() {
            let _ = done.send(error.is_null());
        }
    });
    (handler, finished)
}

/// The running capture. Stop it with `stop`; dropping it stops sending the
/// last frame again and lets the picker go, but not capture itself.
pub(super) struct ScreenCapture {
    stream: Retained<SCStream>,
    _output: Retained<ScreenOutput>,
    _queue: DispatchRetained<DispatchQueue>,
    repeating: tokio_util::sync::DropGuard,
    _active: PickerActive,
}

// SCStream may be started and stopped from any thread; the output and its
// queue are only touched by ScreenCaptureKit.
unsafe impl Send for ScreenCapture {}

impl ScreenCapture {
    /// Captures `picked` into `source`. `stopped` hears why, if capture ends
    /// without `stop` (the user stopped sharing from the menu bar, or every
    /// shared window closed).
    pub async fn start(
        picked: Picked,
        source: NativeVideoSource,
        stopped: mpsc::UnboundedSender<String>,
    ) -> Result<Self, CoreError> {
        let Picked {
            filter,
            width,
            height,
            _active,
        } = picked;
        let last = Arc::new(Mutex::new(None));
        let capture = {
            let configuration = unsafe { SCStreamConfiguration::new() };
            unsafe {
                configuration.setWidth(width as usize);
                configuration.setHeight(height as usize);
                configuration.setMinimumFrameInterval(CMTime {
                    value: 1,
                    timescale: FRAME_RATE,
                    flags: CMTimeFlags::Valid,
                    epoch: 0,
                });
                configuration.setPixelFormat(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange);
                configuration.setShowsCursor(true);
                configuration.setQueueDepth(5);
            }
            let output = ScreenOutput::new(source.clone(), last.clone(), stopped);
            let delegate = ProtocolObject::from_ref(&*output);
            let stream = unsafe {
                SCStream::initWithFilter_configuration_delegate(
                    SCStream::alloc(),
                    &filter.0,
                    &configuration,
                    Some(delegate),
                )
            };
            let queue = DispatchQueue::new("dev.slopbot.bloat.call-screen", None);
            unsafe {
                stream.addStreamOutput_type_sampleHandlerQueue_error(
                    ProtocolObject::from_ref(&*output),
                    SCStreamOutputType::Screen,
                    Some(&queue),
                )
            }
            .map_err(|_| failed())?;
            let repeating = CancellationToken::new();
            repeat_idle(source, last, repeating.clone());
            Self {
                stream,
                _output: output,
                _queue: queue,
                repeating: repeating.drop_guard(),
                _active,
            }
        };
        let finished = {
            let (handler, finished) = completion();
            unsafe {
                capture
                    .stream
                    .startCaptureWithCompletionHandler(Some(&handler))
            };
            finished
        };
        if !finished.await.unwrap_or(false) {
            return Err(failed());
        }
        Ok(capture)
    }

    /// Stops capture; macOS stops showing that this app shares once nothing
    /// else holds the picker.
    pub async fn stop(self) {
        let finished = {
            let (handler, finished) = completion();
            unsafe { self.stream.stopCaptureWithCompletionHandler(Some(&handler)) };
            finished
        };
        let _ = finished.await;
        drop(self.repeating);
    }
}
