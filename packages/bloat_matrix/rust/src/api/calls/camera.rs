//! The Mac's camera, through AVFoundation, and the app's microphone and
//! camera access. Captured frames reach WebRTC as the camera made them:
//! IOSurface-backed NV12 `CVPixelBuffer`s that VideoToolbox can encode
//! without a copy.

use block2::RcBlock;
use livekit::webrtc::{
    prelude::{VideoFrame, VideoRotation},
    video_frame::native::NativeBuffer,
    video_source::native::NativeVideoSource,
};
use objc2::{
    AllocAnyThread, DefinedClass, define_class, msg_send,
    rc::Retained,
    runtime::{AnyObject, Bool, NSObject, NSObjectProtocol, ProtocolObject},
};
use objc2_av_foundation::{
    AVAuthorizationStatus, AVCaptureConnection, AVCaptureDevice, AVCaptureDeviceInput,
    AVCaptureOutput, AVCaptureSession, AVCaptureSessionPreset1280x720, AVCaptureVideoDataOutput,
    AVCaptureVideoDataOutputSampleBufferDelegate, AVMediaType, AVMediaTypeAudio, AVMediaTypeVideo,
};
use objc2_core_foundation::CFRetained;
use objc2_core_media::CMSampleBuffer;
use objc2_core_video::{
    kCVPixelBufferPixelFormatTypeKey, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
};
use objc2_foundation::{NSDictionary, NSNumber, NSString};
use tokio::sync::oneshot;

use std::sync::{
    Arc,
    atomic::{AtomicU64, Ordering},
};

use dispatch2::{DispatchQueue, DispatchRetained};

use crate::api::types::{CoreError, CoreErrorKind};

/// The size the camera captures at, and the call's camera source is made
/// for.
pub const WIDTH: u32 = 1280;
pub const HEIGHT: u32 = 720;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum Device {
    Microphone,
    Camera,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum Access {
    /// Not asked yet: capturing asks.
    Undecided,
    Refused,
    Granted,
}

/// Asks for `device` if macOS has not asked yet, and returns the answer.
/// Only call this from something the user did.
pub(super) async fn ask(device: Device) -> Access {
    let decided = access(device);
    if decided != Access::Undecided {
        return decided;
    }
    let Some(media) = media(device) else {
        return Access::Refused;
    };
    let (answer, answered) = oneshot::channel();
    {
        let answer = std::sync::Mutex::new(Some(answer));
        let handler = RcBlock::new(move |granted: Bool| {
            if let Some(answer) = answer.lock().unwrap().take() {
                let _ = answer.send(granted.as_bool());
            }
        });
        // AVFoundation copies the handler; this reference goes before the
        // wait, so the future stays sendable.
        unsafe { AVCaptureDevice::requestAccessForMediaType_completionHandler(media, &handler) };
    }
    match answered.await {
        Ok(true) => Access::Granted,
        _ => Access::Refused,
    }
}

fn media(device: Device) -> Option<&'static AVMediaType> {
    unsafe {
        match device {
            Device::Microphone => AVMediaTypeAudio,
            Device::Camera => AVMediaTypeVideo,
        }
    }
}

/// Whether macOS lets this app use `device`, without asking.
pub(super) fn access(device: Device) -> Access {
    let Some(media) = media(device) else {
        return Access::Undecided;
    };
    match unsafe { AVCaptureDevice::authorizationStatusForMediaType(media) } {
        AVAuthorizationStatus::NotDetermined => Access::Undecided,
        AVAuthorizationStatus::Authorized => Access::Granted,
        _ => Access::Refused,
    }
}

pub(super) fn camera_refused() -> CoreError {
    CoreError::new(
        CoreErrorKind::InvalidInput,
        "Bloat cannot use your camera. Allow it in System Settings, under Privacy & Security, Camera, then turn the camera on again.",
        false,
    )
}

/// The iOS camera is not tested yet (the simulator has none), so turning it
/// on fails with this before anything is asked.
#[cfg(target_os = "ios")]
pub(super) fn unsupported() -> CoreError {
    CoreError::new(
        CoreErrorKind::InvalidInput,
        "Camera video is not available on iOS yet.",
        false,
    )
}

fn unavailable() -> CoreError {
    CoreError::new(
        CoreErrorKind::InvalidInput,
        "No camera is available. It may be in use by another app.",
        true,
    )
}

struct Output {
    source: NativeVideoSource,
    /// Frames captured so far, so a camera that stops can be noticed.
    frames: Arc<AtomicU64>,
}

define_class!(
    // SAFETY: NSObject has no subclassing requirements, and the class does
    // not implement Drop.
    #[unsafe(super(NSObject))]
    #[name = "BloatCallCameraOutput"]
    #[ivars = Output]
    struct CameraOutput;

    unsafe impl NSObjectProtocol for CameraOutput {}

    unsafe impl AVCaptureVideoDataOutputSampleBufferDelegate for CameraOutput {
        #[unsafe(method(captureOutput:didOutputSampleBuffer:fromConnection:))]
        fn captured(
            &self,
            _output: &AVCaptureOutput,
            sample: &CMSampleBuffer,
            _connection: &AVCaptureConnection,
        ) {
            let Some(image) = (unsafe { sample.image_buffer() }) else {
                return;
            };
            // WebRTC takes over this reference.
            let image = CFRetained::into_raw(image);
            let buffer = unsafe { NativeBuffer::from_cv_pixel_buffer(image.as_ptr().cast()) };
            self.ivars().frames.fetch_add(1, Ordering::Relaxed);
            self.ivars().source.capture_frame(&VideoFrame {
                rotation: VideoRotation::VideoRotation0,
                timestamp_us: 0,
                frame_metadata: None,
                buffer,
            });
        }
    }
);

impl CameraOutput {
    fn new(source: NativeVideoSource, frames: Arc<AtomicU64>) -> Retained<Self> {
        let this = Self::alloc().set_ivars(Output { source, frames });
        unsafe { msg_send![super(this), init] }
    }
}

/// The running camera. Dropping it does not stop capture; call `stop`.
pub struct Camera {
    session: Retained<AVCaptureSession>,
    output: Retained<AVCaptureVideoDataOutput>,
    _delegate: Retained<CameraOutput>,
    _queue: DispatchRetained<DispatchQueue>,
    frames: Arc<AtomicU64>,
}

// AVCaptureSession may be started and stopped from any thread; the delegate
// and its queue are only touched by AVFoundation.
unsafe impl Send for Camera {}

impl Camera {
    /// Opens the default camera and sends its frames to `source`. Blocks
    /// while the camera starts; asks for access if it was never asked.
    pub fn start(source: NativeVideoSource) -> Result<Self, CoreError> {
        let media = unsafe { AVMediaTypeVideo }.ok_or_else(unavailable)?;
        let device = unsafe { AVCaptureDevice::defaultDeviceWithMediaType(media) }
            .ok_or_else(unavailable)?;
        let input = unsafe { AVCaptureDeviceInput::deviceInputWithDevice_error(&device) }.map_err(
            |_| match access(Device::Camera) {
                Access::Refused => camera_refused(),
                _ => unavailable(),
            },
        )?;
        let session = unsafe { AVCaptureSession::new() };
        let output = unsafe { AVCaptureVideoDataOutput::new() };
        let frames = Arc::new(AtomicU64::new(0));
        let delegate = CameraOutput::new(source, frames.clone());
        let queue = DispatchQueue::new("dev.slopbot.bloat.call-camera", None);
        unsafe {
            session.beginConfiguration();
            let preset = AVCaptureSessionPreset1280x720;
            if session.canSetSessionPreset(preset) {
                session.setSessionPreset(preset);
            }
            if !session.canAddInput(&input) {
                session.commitConfiguration();
                return Err(unavailable());
            }
            session.addInput(&input);
            output.setAlwaysDiscardsLateVideoFrames(true);
            // The key is toll-free bridged to NSString.
            let key = &*(kCVPixelBufferPixelFormatTypeKey as *const _ as *const NSString);
            let format = NSNumber::new_u32(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange);
            let settings =
                NSDictionary::<NSString, AnyObject>::from_slices(&[key], &[format.as_ref()]);
            output.setVideoSettings(Some(&settings));
            output.setSampleBufferDelegate_queue(
                Some(ProtocolObject::from_ref(&*delegate)),
                Some(&queue),
            );
            if !session.canAddOutput(&output) {
                session.commitConfiguration();
                return Err(unavailable());
            }
            session.addOutput(&output);
            session.commitConfiguration();
            session.startRunning();
            // A camera another app holds, or one gone since it was found,
            // does not start.
            if !session.isRunning() {
                return Err(unavailable());
            }
        }
        Ok(Self {
            session,
            output,
            _delegate: delegate,
            _queue: queue,
            frames,
        })
    }

    /// Frames captured so far.
    pub fn frames(&self) -> u64 {
        self.frames.load(Ordering::Relaxed)
    }

    /// Stops capture, which turns the camera light off. Blocks until it has.
    pub fn stop(self) {
        unsafe {
            self.session.stopRunning();
            self.output.setSampleBufferDelegate_queue(None, None);
        }
    }
}
