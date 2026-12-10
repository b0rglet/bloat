//! Video frames from the call to the app's textures, as `CVPixelBuffer`s.
//!
//! Frames VideoToolbox decoded, and this device's own camera frames, already
//! are `CVPixelBuffer`s and go to the app as they are. Frames a software
//! decoder made (VP8, VP9, AV1) are converted once into NV12 buffers from a
//! pool, backed by IOSurfaces so the app's renderer can use them directly.

use std::{ffi::c_void, ptr::NonNull};

use futures_util::StreamExt;
use livekit::webrtc::{
    native::yuv_helper,
    prelude::{VideoBuffer, VideoBufferType},
    video_frame::{I420Buffer, native::VideoFrameBufferExt},
    video_stream::native::NativeVideoStream,
    video_track::RtcVideoTrack,
};
use objc2::rc::autoreleasepool;
use objc2_core_foundation::{CFBoolean, CFDictionary, CFNumber, CFRetained, CFString, CFType};
use objc2_core_video::{
    CVPixelBuffer, CVPixelBufferGetBaseAddressOfPlane, CVPixelBufferGetBytesPerRowOfPlane,
    CVPixelBufferLockBaseAddress, CVPixelBufferLockFlags, CVPixelBufferPool,
    CVPixelBufferUnlockBaseAddress, kCVPixelBufferHeightKey, kCVPixelBufferIOSurfacePropertiesKey,
    kCVPixelBufferMetalCompatibilityKey, kCVPixelBufferPixelFormatTypeKey, kCVPixelBufferWidthKey,
    kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, kCVReturnSuccess,
};
use tokio_util::sync::CancellationToken;

use super::state::VideoSize;
use crate::{
    api::types::{CoreError, CoreErrorKind},
    ffi::StreamSink,
};

/// The version of [`SinkBlock`] this library reads.
const SINK_VERSION: u64 = 1;

/// The app's frame consumer, as the app lays it out: 40 bytes, 8-byte
/// aligned. `push` borrows the buffer for the call only; the app retains it
/// if it keeps it. See docs/native-ffi.md.
#[repr(C)]
struct SinkBlock {
    version: u64,
    context: *mut c_void,
    retain: Option<unsafe extern "C" fn(*mut c_void)>,
    release: Option<unsafe extern "C" fn(*mut c_void)>,
    push: Option<unsafe extern "C" fn(*mut c_void, *mut c_void)>,
}

/// A frame consumer the app handed over, kept alive until dropped.
pub struct VideoSink {
    context: *mut c_void,
    release: unsafe extern "C" fn(*mut c_void),
    push: unsafe extern "C" fn(*mut c_void, *mut c_void),
}

// The app's consumer takes frames on any thread, and retain and release are
// atomic.
unsafe impl Send for VideoSink {}

fn invalid_sink() -> CoreError {
    CoreError::new(
        CoreErrorKind::InvalidInput,
        "This video view cannot show frames.",
        false,
    )
}

impl VideoSink {
    /// Takes a reference to the consumer at `address`.
    ///
    /// # Safety
    ///
    /// `address` is 0 or the address of a live sink block the app made, which
    /// stays valid for this call.
    pub unsafe fn attach(address: u64) -> Result<Self, CoreError> {
        if address == 0 || !address.is_multiple_of(8) {
            return Err(invalid_sink());
        }
        let block = unsafe { &*(address as usize as *const SinkBlock) };
        let (SINK_VERSION, Some(retain), Some(release), Some(push)) =
            (block.version, block.retain, block.release, block.push)
        else {
            return Err(invalid_sink());
        };
        if block.context.is_null() {
            return Err(invalid_sink());
        }
        unsafe { retain(block.context) };
        Ok(Self {
            context: block.context,
            release,
            push,
        })
    }

    fn push(&self, buffer: &CVPixelBuffer) {
        let buffer = buffer as *const CVPixelBuffer as *mut c_void;
        unsafe { (self.push)(self.context, buffer) }
    }
}

impl Drop for VideoSink {
    fn drop(&mut self) {
        unsafe { (self.release)(self.context) }
    }
}

/// Shows `track` in `sink` until the track ends, `stop` is cancelled or the
/// app stops listening. Reports each new frame size first. Nothing reaches
/// the sink after this returns.
pub async fn render(
    track: RtcVideoTrack,
    sink: VideoSink,
    sizes: StreamSink<VideoSize>,
    stop: CancellationToken,
) {
    // One queued frame: a slow consumer skips frames instead of lagging.
    let mut frames = NativeVideoStream::new(track);
    let mut pool = Nv12Pool::default();
    let mut shown = None;
    loop {
        let frame = tokio::select! {
            _ = stop.cancelled() => break,
            frame = frames.next() => match frame {
                Some(frame) => frame,
                None => break,
            },
        };
        let buffer = frame.buffer.as_ref();
        let size = VideoSize {
            width: buffer.width(),
            height: buffer.height(),
            rotation: frame.rotation as u32,
        };
        if shown != Some(size) {
            if sizes.add(size).await.is_err() {
                break;
            }
            shown = Some(size);
        }
        // WebRTC's Objective-C wrappers autorelease what they hand back, and
        // this thread has no pool of its own: drain one per frame.
        autoreleasepool(|_| {
            if let Some(native) = buffer.as_native() {
                let pixels = native.get_cv_pixel_buffer();
                if let Some(pixels) = NonNull::new(pixels.cast::<CVPixelBuffer>()) {
                    // Borrowed from the frame, which outlives the push.
                    sink.push(unsafe { pixels.as_ref() });
                    return;
                }
            }
            if let Some(pixels) = to_i420(buffer).and_then(|i420| pool.convert(&i420)) {
                sink.push(&pixels);
            }
        });
    }
    frames.close();
}

/// The frame as I420, converting from the other layouts decoders produce.
fn to_i420(buffer: &dyn VideoBuffer) -> Option<I420Buffer> {
    match buffer.buffer_type() {
        VideoBufferType::Native => buffer.as_native().map(|b| b.to_i420()),
        VideoBufferType::I420 => buffer.as_i420().map(|b| b.to_i420()),
        VideoBufferType::I420A => buffer.as_i420a().map(|b| b.to_i420()),
        VideoBufferType::I422 => buffer.as_i422().map(|b| b.to_i420()),
        VideoBufferType::I444 => buffer.as_i444().map(|b| b.to_i420()),
        VideoBufferType::I010 => buffer.as_i010().map(|b| b.to_i420()),
        VideoBufferType::NV12 => buffer.as_nv12().map(|b| b.to_i420()),
        _ => None,
    }
}

/// IOSurface-backed NV12 buffers of one size, reused as the renderer
/// releases them.
#[derive(Default)]
struct Nv12Pool {
    pool: Option<(u32, u32, CFRetained<CVPixelBufferPool>)>,
}

// A CVPixelBufferPool may be used from any thread (CoreVideo locks it), and
// one render task owns this one.
unsafe impl Send for Nv12Pool {}

impl Nv12Pool {
    fn buffer(&mut self, width: u32, height: u32) -> Option<CFRetained<CVPixelBuffer>> {
        if !matches!(&self.pool, Some((w, h, _)) if (*w, *h) == (width, height)) {
            self.pool = Some((width, height, new_pool(width, height)?));
        }
        let (_, _, pool) = self.pool.as_ref()?;
        let mut out = std::ptr::null_mut();
        let status =
            unsafe { CVPixelBufferPool::create_pixel_buffer(None, pool, NonNull::from(&mut out)) };
        if status != kCVReturnSuccess {
            return None;
        }
        // Created, so owned.
        NonNull::new(out).map(|out| unsafe { CFRetained::from_raw(out) })
    }

    fn convert(&mut self, frame: &I420Buffer) -> Option<CFRetained<CVPixelBuffer>> {
        let (width, height) = (frame.width(), frame.height());
        let pixels = self.buffer(width, height)?;
        if unsafe { CVPixelBufferLockBaseAddress(&pixels, CVPixelBufferLockFlags(0)) }
            != kCVReturnSuccess
        {
            return None;
        }
        let rows = height as usize;
        let chroma_rows = rows.div_ceil(2);
        let y = CVPixelBufferGetBaseAddressOfPlane(&pixels, 0).cast::<u8>();
        let uv = CVPixelBufferGetBaseAddressOfPlane(&pixels, 1).cast::<u8>();
        let y_stride = CVPixelBufferGetBytesPerRowOfPlane(&pixels, 0);
        let uv_stride = CVPixelBufferGetBytesPerRowOfPlane(&pixels, 1);
        if !y.is_null() && !uv.is_null() {
            // The pool's buffers have both planes at these strides.
            let (dst_y, dst_uv) = unsafe {
                (
                    std::slice::from_raw_parts_mut(y, y_stride * rows),
                    std::slice::from_raw_parts_mut(uv, uv_stride * chroma_rows),
                )
            };
            let (src_y, src_u, src_v) = frame.data();
            let (stride_y, stride_u, stride_v) = frame.strides();
            yuv_helper::i420_to_nv12(
                src_y,
                stride_y,
                src_u,
                stride_u,
                src_v,
                stride_v,
                dst_y,
                y_stride as u32,
                dst_uv,
                uv_stride as u32,
                width as i32,
                height as i32,
            );
        }
        unsafe { CVPixelBufferUnlockBaseAddress(&pixels, CVPixelBufferLockFlags(0)) };
        (!y.is_null() && !uv.is_null()).then_some(pixels)
    }
}

fn new_pool(width: u32, height: u32) -> Option<CFRetained<CVPixelBufferPool>> {
    let format = CFNumber::new_i32(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange as i32);
    let width = CFNumber::new_i32(width as i32);
    let height = CFNumber::new_i32(height as i32);
    let surface = CFDictionary::<CFString, CFType>::empty();
    let keys: [&CFString; 5] = unsafe {
        [
            kCVPixelBufferPixelFormatTypeKey,
            kCVPixelBufferWidthKey,
            kCVPixelBufferHeightKey,
            kCVPixelBufferIOSurfacePropertiesKey,
            kCVPixelBufferMetalCompatibilityKey,
        ]
    };
    let values: [&CFType; 5] = [&format, &width, &height, &surface, CFBoolean::new(true)];
    let attributes = CFDictionary::<CFString, CFType>::from_slices(&keys, &values);
    let mut pool = std::ptr::null_mut();
    let status = unsafe {
        CVPixelBufferPool::create(
            None,
            None,
            Some(attributes.as_opaque()),
            NonNull::from(&mut pool),
        )
    };
    if status != kCVReturnSuccess {
        return None;
    }
    NonNull::new(pool).map(|pool| unsafe { CFRetained::from_raw(pool) })
}
