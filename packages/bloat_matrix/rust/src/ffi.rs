//! Small desktop C ABI. Wire schema is explicit; no SDK pointer crosses it.
use crate::{
    api::{
        auth::BrowserSignIn, benchmark, devices::DeviceRemovalAttempt,
        security::DeviceVerification, session::ChatSession, types::*,
    },
    wire::Wire,
};
use futures_util::FutureExt;
use std::{
    collections::HashMap,
    ffi::c_void,
    panic::AssertUnwindSafe,
    sync::{
        Arc, Mutex, OnceLock,
        atomic::{AtomicU64, Ordering},
    },
};
use tokio::sync::{OwnedSemaphorePermit, Semaphore};
use tokio_util::sync::CancellationToken;
use zeroize::Zeroize;

#[cfg(not(target_pointer_width = "64"))]
compile_error!("The Matrix desktop ABI currently supports 64-bit targets.");

// Dart native API major 2, dart_native_api.h. Int64, array and external typed
// data variants are used. The VM finalizer frees undelivered reply buffers,
// including messages queued when an isolate is hot-restarted.
#[repr(C)]
struct CArray {
    length: isize,
    values: *mut *mut CObject,
}
#[repr(C)]
struct CExternal {
    kind: i32,
    length: isize,
    data: *mut u8,
    peer: *mut c_void,
    finalizer: extern "C" fn(*mut c_void, *mut c_void),
}
#[repr(C)]
union CValue {
    integer: i64,
    array: std::mem::ManuallyDrop<CArray>,
    external: std::mem::ManuallyDrop<CExternal>,
    padding: [usize; 5],
}
#[repr(C)]
struct CObject {
    kind: i32,
    value: CValue,
}
type Post = unsafe extern "C" fn(i64, *mut CObject) -> bool;
const RESULT: i64 = 0;
const DATA: i64 = 1;
const DONE: i64 = 2;
const ERROR: i64 = 3;
static NEXT: AtomicU64 = AtomicU64::new(1);
static RUNTIME: OnceLock<tokio::runtime::Runtime> = OnceLock::new();
fn runtime() -> &'static tokio::runtime::Runtime {
    RUNTIME.get_or_init(|| {
        tokio::runtime::Builder::new_multi_thread()
            .enable_all()
            .build()
            .expect("Matrix runtime")
    })
}
const ABI_VERSION: u32 = 20;

static HANDLES: OnceLock<Mutex<HashMap<u64, Resource>>> = OnceLock::new();
static JOBS: OnceLock<Mutex<HashMap<u64, CancellationToken>>> = OnceLock::new();
fn handles() -> &'static Mutex<HashMap<u64, Resource>> {
    HANDLES.get_or_init(Default::default)
}
fn jobs() -> &'static Mutex<HashMap<u64, CancellationToken>> {
    JOBS.get_or_init(Default::default)
}
#[derive(Clone)]
enum Resource {
    Session(Arc<ChatSession>),
    Browser(Arc<BrowserSignIn>),
    Verification(Arc<DeviceVerification>),
    DeviceRemoval(Arc<DeviceRemovalAttempt>),
}
fn error(message: &str) -> CoreError {
    CoreError::new(CoreErrorKind::InvalidInput, message, false)
}
fn closed() -> CoreError {
    CoreError::new(
        CoreErrorKind::Closed,
        "This Matrix resource has been released.",
        false,
    )
}
fn insert(value: Resource) -> u64 {
    let id = NEXT.fetch_add(1, Ordering::Relaxed);
    handles().lock().unwrap().insert(id, value);
    id
}
fn resource(id: u64) -> Result<Resource, CoreError> {
    handles()
        .lock()
        .unwrap()
        .get(&id)
        .cloned()
        .ok_or_else(closed)
}
fn session(id: u64) -> Result<Arc<ChatSession>, CoreError> {
    match resource(id)? {
        Resource::Session(v) => Ok(v),
        _ => Err(closed()),
    }
}
fn browser(id: u64) -> Result<Arc<BrowserSignIn>, CoreError> {
    match resource(id)? {
        Resource::Browser(v) => Ok(v),
        _ => Err(closed()),
    }
}
fn verification(id: u64) -> Result<Arc<DeviceVerification>, CoreError> {
    match resource(id)? {
        Resource::Verification(v) => Ok(v),
        _ => Err(closed()),
    }
}
fn device_removal(id: u64) -> Result<Arc<DeviceRemovalAttempt>, CoreError> {
    match resource(id)? {
        Resource::DeviceRemoval(value) => Ok(value),
        _ => Err(closed()),
    }
}

fn release(id: u64) {
    let value = handles().lock().unwrap().remove(&id);
    if let Some(value) = value {
        // Releasing ownership is immediate even if asynchronous SDK teardown
        // subsequently waits for an in-flight session refresh.
        match &value {
            Resource::Session(session) => session.stop.cancel(),
            Resource::DeviceRemoval(attempt) => attempt.cancel(),
            _ => {}
        }
        runtime().spawn(async move {
            match &value {
                Resource::Session(s) => s.shutdown().await,
                Resource::Browser(b) => b.cancel().await,
                Resource::Verification(v) => {
                    v.stop.cancel();
                    let _ = v.cancel(false).await;
                }
                Resource::DeviceRemoval(_) => {}
            }
            drop(value);
        });
    }
}

pub struct Buffer {
    bytes: Vec<u8>,
    handle: Mutex<Option<u64>>,
    permit: Mutex<Option<OwnedSemaphorePermit>>,
    cancel: Option<CancellationToken>,
    acknowledged: std::sync::atomic::AtomicBool,
}
impl Drop for Buffer {
    fn drop(&mut self) {
        self.bytes.zeroize();
        if !self.acknowledged.load(Ordering::Acquire)
            && let Some(cancel) = &self.cancel
        {
            cancel.cancel();
        }
        if let Some(id) = self.handle.get_mut().unwrap().take() {
            release(id);
        }
    }
}
impl Buffer {
    fn new(bytes: Vec<u8>) -> Self {
        Self {
            bytes,
            handle: Mutex::new(None),
            permit: Mutex::new(None),
            cancel: None,
            acknowledged: std::sync::atomic::AtomicBool::new(false),
        }
    }
}
extern "C" fn reclaim(_: *mut c_void, peer: *mut c_void) {
    if !peer.is_null() {
        drop(unsafe { Arc::from_raw(peer.cast::<Buffer>()) });
    }
}
struct Flow {
    id: u64,
    port: i64,
    post: Post,
    cancel: CancellationToken,
    capacity: Arc<Semaphore>,
}
impl Flow {
    fn post(&self, kind: i64, packet: Option<Buffer>) -> bool {
        let packet = packet.map(|mut b| {
            b.cancel = Some(self.cancel.clone());
            Arc::into_raw(Arc::new(b))
        });
        let mut id = CObject {
            kind: 3,
            value: CValue {
                integer: self.id as i64,
            },
        };
        let mut action = CObject {
            kind: 3,
            value: CValue { integer: kind },
        };
        let mut pointer = CObject {
            kind: 3,
            value: CValue {
                integer: packet.map_or(0, |p| p as i64),
            },
        };
        let mut data = if let Some(ptr) = packet {
            let buffer = unsafe { &*ptr };
            CObject {
                kind: 8,
                value: CValue {
                    external: std::mem::ManuallyDrop::new(CExternal {
                        kind: 2,
                        length: buffer.bytes.len() as isize,
                        data: buffer.bytes.as_ptr() as *mut u8,
                        peer: ptr as *mut c_void,
                        finalizer: reclaim,
                    }),
                },
            }
        } else {
            CObject {
                kind: 0,
                value: CValue { integer: 0 },
            }
        };
        let mut values = [
            &mut id as *mut _,
            &mut action as *mut _,
            &mut pointer as *mut _,
            &mut data as *mut _,
        ];
        let mut message = CObject {
            kind: 6,
            value: CValue {
                array: std::mem::ManuallyDrop::new(CArray {
                    length: 4,
                    values: values.as_mut_ptr(),
                }),
            },
        };
        let sent = unsafe { (self.post)(self.port, &mut message) };
        if !sent {
            self.cancel.cancel();
            if let Some(ptr) = packet {
                drop(unsafe { Arc::from_raw(ptr) });
            }
        }
        sent
    }
    fn result<T: Wire>(&self, value: T) {
        let mut bytes = vec![ABI_VERSION as u8];
        value.write(&mut bytes);
        self.post(RESULT, Some(Buffer::new(bytes)));
    }
    fn handle(&self, value: Resource) {
        let id = insert(value);
        let mut bytes = vec![ABI_VERSION as u8];
        id.write(&mut bytes);
        let mut b = Buffer::new(bytes);
        *b.handle.get_mut().unwrap() = Some(id);
        self.post(RESULT, Some(b));
    }
    fn fail(&self, error: CoreError) {
        let mut bytes = vec![ABI_VERSION as u8];
        error.write(&mut bytes);
        self.post(ERROR, Some(Buffer::new(bytes)));
    }
    fn sink<T: Wire + Send>(self: &Arc<Self>) -> StreamSink<T> {
        StreamSink {
            flow: self.clone(),
            marker: std::marker::PhantomData,
        }
    }
}
#[derive(Debug)]
pub struct SinkClosed;
pub struct StreamSink<T> {
    flow: Arc<Flow>,
    marker: std::marker::PhantomData<T>,
}
impl<T: Wire + Send> StreamSink<T> {
    pub async fn add(&self, value: T) -> Result<(), SinkClosed> {
        let permit = tokio::select! {_=self.flow.cancel.cancelled()=>return Err(SinkClosed), p=self.flow.capacity.clone().acquire_owned()=>p.map_err(|_|SinkClosed)?};
        if self.flow.cancel.is_cancelled() {
            return Err(SinkClosed);
        }
        let mut bytes = vec![ABI_VERSION as u8];
        value.write(&mut bytes);
        let mut b = Buffer::new(bytes);
        *b.permit.get_mut().unwrap() = Some(permit);
        self.flow
            .post(DATA, Some(b))
            .then_some(())
            .ok_or(SinkClosed)
    }
}
struct Reader {
    bytes: Vec<u8>,
    offset: usize,
}
impl Drop for Reader {
    fn drop(&mut self) {
        self.bytes.zeroize();
    }
}
impl Reader {
    fn u32(&mut self) -> Result<u32, CoreError> {
        let b = self.take(4)?;
        Ok(u32::from_le_bytes(b.try_into().unwrap()))
    }
    fn take(&mut self, n: usize) -> Result<&[u8], CoreError> {
        let end = self
            .offset
            .checked_add(n)
            .filter(|&n| n <= self.bytes.len())
            .ok_or_else(|| error("Truncated native arguments."))?;
        let start = self.offset;
        self.offset = end;
        Ok(&self.bytes[start..end])
    }
    fn string(&mut self) -> Result<String, CoreError> {
        let n = self.u32()? as usize;
        String::from_utf8(self.take(n)?.to_vec())
            .map_err(|_| error("Invalid native text argument."))
    }
    fn boolean(&mut self) -> Result<bool, CoreError> {
        match self.u32()? {
            0 => Ok(false),
            1 => Ok(true),
            _ => Err(error("Invalid native boolean.")),
        }
    }
    fn optional(&mut self) -> Result<Option<String>, CoreError> {
        match self.u32()? {
            0 => Ok(None),
            1 => Ok(Some(self.string()?)),
            _ => Err(error("Invalid optional argument.")),
        }
    }
    fn end(&self) -> Result<(), CoreError> {
        if self.offset == self.bytes.len() {
            Ok(())
        } else {
            Err(error("Unexpected native arguments."))
        }
    }
    fn poll_answers(&mut self) -> Result<Vec<String>, CoreError> {
        let count = self.u32()?;
        if count > 20 {
            return Err(error("Polls allow at most 20 answers."));
        }
        (0..count).map(|_| self.string()).collect()
    }
}

async fn dispatch(op: u32, handle: u64, mut r: Reader, flow: &Arc<Flow>) -> Result<(), CoreError> {
    if let Ok(Resource::Session(owner)) = resource(handle)
        && !owner.allows_operation(op)
    {
        return Err(error(
            "This timeline view cannot perform account or sync operations.",
        ));
    }
    macro_rules! reply {
        ($e:expr) => {{
            r.end()?;
            flow.result($e);
        }};
    }
    match op {
        0 => reply!(crate::api::core_version()),
        1 => {
            let a = r.string()?;
            let b = r.string()?;
            let c = r.string()?;
            let d = r.string()?;
            let e = r.string()?;
            r.end()?;
            flow.handle(Resource::Session(Arc::new(
                ChatSession::login(a, b, c, d, e).await?,
            )));
        }
        2 => {
            let a = r.string()?;
            let b = r.string()?;
            let c = r.string()?;
            let d = r.string()?;
            r.end()?;
            flow.handle(Resource::Session(Arc::new(
                ChatSession::restore(a, b, c, d).await?,
            )));
        }
        3 => reply!(session(handle)?.session_record().await?),
        4 => {
            r.end()?;
            session(handle)?.watch_rooms(flow.sink()).await?;
        }
        5 => {
            let room = r.string()?;
            let sub = r.u32()?;
            let event = r.optional()?;
            let thread = r.optional()?;
            r.end()?;
            if let Some(root) = thread {
                session(handle)?
                    .watch_thread(room, sub, root, event, flow.sink())
                    .await?;
            } else {
                session(handle)?
                    .watch_timeline(room, sub, event, flow.sink())
                    .await?;
            }
        }
        6 => {
            let sub = r.u32()?;
            reply!(session(handle)?.close_timeline(sub).await);
        }
        7 => {
            let sub = r.u32()?;
            reply!(session(handle)?.load_earlier(sub).await?);
        }
        8 => {
            let a = r.string()?;
            let b = r.string()?;
            reply!(session(handle)?.send_text(a, b).await?);
        }
        94 => {
            let room = r.string()?;
            let question = r.string()?;
            let answers = r.poll_answers()?;
            let max_selections = r.u32()?;
            let hide_results = r.boolean()?;
            let thread = r.optional()?;
            reply!(
                session(handle)?
                    .create_poll(
                        room,
                        question,
                        answers,
                        max_selections,
                        hide_results,
                        thread
                    )
                    .await?
            );
        }
        95 => {
            let room = r.string()?;
            let row = r.string()?;
            let answers = r.poll_answers()?;
            reply!(session(handle)?.vote_poll(room, row, answers).await?);
        }
        96 => {
            let room = r.string()?;
            let row = r.string()?;
            reply!(session(handle)?.end_poll(room, row).await?);
        }
        9 => {
            let a = r.string()?;
            let b = r.string()?;
            reply!(session(handle)?.retry_message(a, b).await?);
        }
        10 => reply!(session(handle)?.shutdown().await),
        90 => reply!(session(handle)?.prepare_shutdown().await?),
        91 => reply!(session(handle)?.cancel_shutdown().await),
        11 => reply!(session(handle)?.logout().await?),
        12 => {
            r.end()?;
            session(handle)?.watch_notifications(flow.sink()).await;
        }
        13 => {
            let a = r.string()?;
            let b = r.string()?;
            reply!(session(handle)?.mark_room_read(a, b).await?);
        }
        14 => reply!(session(handle)?.security_status().await?),
        15 => {
            r.end()?;
            flow.handle(Resource::Verification(Arc::new(
                session(handle)?.request_device_verification().await?,
            )));
        }
        97 => {
            let user = r.string()?;
            r.end()?;
            flow.handle(Resource::Verification(Arc::new(
                session(handle)?.request_user_verification(user).await?,
            )));
        }
        16 => {
            let a = r.string()?;
            reply!(session(handle)?.recover_keys(a).await?);
        }
        17 => reply!(session(handle)?.enable_key_recovery().await?),
        18 => {
            r.end()?;
            session(handle)?.watch_session_records(flow.sink()).await?;
        }
        19 => {
            let a = r.string()?;
            reply!(session(handle)?.start_direct_message(a).await?);
        }
        20 => {
            let a = r.string()?;
            reply!(session(handle)?.join_room(a).await?);
        }
        21 => {
            let a = r.string()?;
            reply!(session(handle)?.accept_invitation(a).await?);
        }
        22 => {
            let a = r.string()?;
            reply!(session(handle)?.decline_invitation(a).await?);
        }
        23 => {
            let a = r.string()?;
            reply!(session(handle)?.leave_room(a).await?);
        }
        24 => {
            let room = r.string()?;
            let seen = r.string()?;
            let fully = r.optional()?;
            let share = r.boolean()?;
            reply!(
                session(handle)?
                    .advance_read_state(room, seen, fully, share)
                    .await?
            );
        }
        25 => {
            let room = r.string()?;
            let unread = r.boolean()?;
            reply!(session(handle)?.set_room_unread(room, unread).await?);
        }
        26..=28 => {
            let room = r.string()?;
            let row = r.string()?;
            let value = r.string()?;
            r.end()?;
            let owner = session(handle)?;
            match op {
                26 => owner.reply_message(room, row, value).await?,
                27 => owner.edit_message(room, row, value).await?,
                _ => owner.toggle_reaction(room, row, value).await?,
            }
            flow.result(());
        }
        29 => {
            let room = r.string()?;
            let row = r.string()?;
            reply!(session(handle)?.redact_message(room, row).await?);
        }
        34 => {
            let room = r.string()?;
            let transaction = r.string()?;
            reply!(session(handle)?.cancel_message(room, transaction).await?);
        }
        35 => {
            let room = r.string()?;
            let row = r.string()?;
            reply!(session(handle)?.fetch_reply_details(room, row).await?);
        }
        30 => {
            let a = r.string()?;
            let b = r.string()?;
            let c = r.string()?;
            let d = r.optional()?;
            r.end()?;
            flow.handle(Resource::Browser(Arc::new(
                BrowserSignIn::begin(a, b, c, d).await?,
            )));
        }
        31 => reply!(browser(handle)?.authorization_url()),
        32 => {
            let a = r.string()?;
            r.end()?;
            flow.handle(Resource::Session(Arc::new(
                browser(handle)?.finish(a).await?,
            )));
        }
        33 => reply!(browser(handle)?.cancel().await),
        36 => {
            let room = r.string()?;
            let name = r.string()?;
            let mime = r.string()?;
            let length = r.u32()? as usize;
            if length > crate::api::media::MAX_MEDIA_BYTES {
                return Err(error("Attachment exceeds 16 MiB."));
            }
            let bytes = r.take(length)?.to_vec();
            reply!(
                session(handle)?
                    .send_attachment(room, name, mime, bytes)
                    .await?
            );
        }
        88 => {
            let room = r.string()?;
            let root = r.string()?;
            let name = r.string()?;
            let mime = r.string()?;
            let length = r.u32()? as usize;
            if length > crate::api::media::MAX_MEDIA_BYTES {
                return Err(error("Attachment exceeds 16 MiB."));
            }
            let bytes = r.take(length)?.to_vec();
            reply!(
                session(handle)?
                    .send_thread_attachment(room, root, name, mime, bytes)
                    .await?
            );
        }
        37 => {
            let room = r.string()?;
            let row = r.string()?;
            let revision = r.optional()?;
            reply!(
                session(handle)?
                    .download_attachment_at_revision(room, row, revision)
                    .await?
            );
        }
        40 => {
            r.end()?;
            verification(handle)?.watch(flow.sink()).await?;
        }
        41 => reply!(verification(handle)?.confirm().await?),
        42 => {
            let a = r.boolean()?;
            reply!(verification(handle)?.cancel(a).await?);
        }
        43 => {
            let sub = r.u32()?;
            reply!(session(handle)?.load_newer(sub).await?);
        }
        44 => {
            let link = r.string()?;
            reply!(session(handle)?.resolve_message_link(link).await?);
        }
        75 => reply!(session(handle)?.media_storage_usage().await?),
        76 => reply!(session(handle)?.clear_downloaded_media().await?),
        77 => reply!(session(handle)?.account_devices().await?),
        78 => {
            let id = r.string()?;
            r.end()?;
            match session(handle)?.begin_device_removal(id).await? {
                Some(attempt) => flow.handle(Resource::DeviceRemoval(Arc::new(attempt))),
                None => flow.result(0u64),
            }
        }
        92 => {
            let password = r.string()?;
            reply!(device_removal(handle)?.submit_password(password).await?);
        }
        93 => {
            let room = r.string()?;
            let muted = r.boolean()?;
            reply!(session(handle)?.set_room_muted(room, muted).await?);
        }
        81 => {
            let room = r.string()?;
            let query = r.string()?;
            reply!(session(handle)?.room_directory(room, query).await?);
        }
        82 => {
            let name = r.string()?;
            let topic = r.string()?;
            reply!(session(handle)?.create_private_room(name, topic).await?);
        }
        83 => {
            let room = r.string()?;
            let user = r.string()?;
            reply!(session(handle)?.invite_room_member(room, user).await?);
        }
        84 | 85 => {
            let room = r.string()?;
            let value = r.string()?;
            reply!(
                session(handle)?
                    .set_room_metadata(room, value, op == 85)
                    .await?
            );
        }
        87 => {
            let room = r.string()?;
            let from = r.optional()?;
            reply!(session(handle)?.list_threads(room, from).await?);
        }
        89 => {
            let room = r.string()?;
            let from = r.optional()?;
            reply!(session(handle)?.room_media(room, from).await?);
        }
        86 => {
            r.end()?;
            flow.handle(Resource::Session(Arc::new(
                session(handle)?.timeline_view()?,
            )));
        }
        80 => {
            let query = r.string()?;
            let room = r.optional()?;
            r.end()?;
            session(handle)?
                .search_cached_messages(query, room, flow.sink())
                .await?;
        }
        60 => {
            let a = r.u32()?;
            let b = r.u32()?;
            let c = r.u32()?;
            reply!(benchmark::benchmark_bytes(a, b, c).await?);
        }
        61 => {
            let a = r.u32()?;
            let b = r.u32()?;
            let c = r.u32()?;
            reply!(benchmark::benchmark_timeline(a, b, c).await?);
        }
        62 => {
            let a = r.u32()?;
            reply!(benchmark::benchmark_rooms(a).await?);
        }
        63 => {
            let a = r.u32()?;
            let b = r.u32()?;
            let c = r.u32()?;
            r.end()?;
            benchmark::benchmark_stream(a, b, c, flow.sink()).await?;
        }
        64 => reply!(()),
        72 => {
            r.end()?;
            session(handle)?
                .watch_verification_offers(flow.sink())
                .await?;
        }
        73 => {
            let id = r.string()?;
            r.end()?;
            flow.handle(Resource::Verification(Arc::new(
                session(handle)?.accept_verification_offer(id).await?,
            )));
        }
        74 => {
            let id = r.string()?;
            reply!(session(handle)?.reject_verification_offer(id).await?);
        }
        70 => {
            let room = r.string()?;
            let root = r.string()?;
            let body = r.string()?;
            reply!(session(handle)?.send_thread_text(room, root, body).await?);
        }
        71 => {
            let room = r.string()?;
            let root = r.string()?;
            let event = r.string()?;
            let public = r.boolean()?;
            reply!(
                session(handle)?
                    .mark_thread_read(room, root, event, public)
                    .await?
            );
        }
        _ => return Err(error("Unknown native operation.")),
    }
    Ok(())
}

#[unsafe(no_mangle)]
pub extern "C" fn bloat_abi_version() -> u32 {
    ABI_VERSION
}
#[unsafe(no_mangle)]
pub extern "C" fn bloat_scalar(value: u32) -> u32 {
    value.wrapping_add(1)
}
#[unsafe(no_mangle)]
pub extern "C" fn bloat_buffer_new(length: usize) -> *const Buffer {
    if length > 17 * 1024 * 1024 {
        return std::ptr::null();
    }
    Arc::into_raw(Arc::new(Buffer::new(vec![0; length])))
}
/// # Safety
/// buffer must be an exclusive input buffer allocated by this ABI.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn bloat_buffer_data(buffer: *const Buffer) -> *mut u8 {
    unsafe { (*buffer).bytes.as_ptr() as *mut u8 }
}
/// # Safety
/// Free an input buffer exactly once, only before transferring it to request.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn bloat_buffer_free(buffer: *const Buffer) {
    if !buffer.is_null() {
        drop(unsafe { Arc::from_raw(buffer) });
    }
}
/// # Safety
/// The VM-owned reply must be kept reachable by the Dart Handle parameter.
/// An acknowledgment releases backpressure; its bytes remain VM-owned until GC.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn bloat_buffer_ack(
    buffer: *const Buffer,
    claim: u64,
    _keep_alive: *mut c_void,
) -> bool {
    let b = unsafe { &*buffer };
    let mut owned = b.handle.lock().unwrap();
    let ok = claim == 0 || *owned == Some(claim);
    if ok
        && let Some(id) = owned.take()
        && claim == 0
    {
        release(id);
    }
    b.permit.lock().unwrap().take();
    b.acknowledged.store(true, Ordering::Release);
    ok
}
#[unsafe(no_mangle)]
pub extern "C" fn bloat_handle_release(id: u64) {
    release(id);
}
#[unsafe(no_mangle)]
pub extern "C" fn bloat_handle_finalize(token: *mut c_void) {
    release(token as u64);
}
#[unsafe(no_mangle)]
pub extern "C" fn bloat_cancel(token: u64) {
    if let Some(cancel) = jobs().lock().unwrap().get(&token) {
        cancel.cancel();
    }
}
/// # Safety
/// Takes ownership of input. post must be Dart NativeApi.postCObject (major 2),
/// valid for the lifetime of the VM. No isolate-local callback pointer is stored.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn bloat_request(
    op: u32,
    handle: u64,
    input: *const Buffer,
    id: u64,
    port: i64,
    post: *const c_void,
) -> u64 {
    if input.is_null() {
        return 0;
    }
    let input = unsafe { Arc::from_raw(input) };
    let Ok(mut input) = Arc::try_unwrap(input) else {
        return 0;
    };
    if post.is_null() {
        return 0;
    }
    let cancel = CancellationToken::new();
    let token = NEXT.fetch_add(1, Ordering::Relaxed);
    {
        let mut jobs = jobs().lock().unwrap();
        if jobs.len() >= 1024 {
            return 0;
        }
        jobs.insert(token, cancel.clone());
    }
    let flow = Arc::new(Flow {
        id,
        port,
        post: unsafe { std::mem::transmute::<*const c_void, Post>(post) },
        cancel: cancel.clone(),
        capacity: Arc::new(Semaphore::new(4)),
    });
    let bytes = std::mem::take(&mut input.bytes);
    // Capture only the subscription ID for cleanup after a cancelled open.
    let cleanup = if op == 5 {
        let mut r = Reader {
            bytes: bytes.clone(),
            offset: 0,
        };
        r.string().and_then(|_| r.u32()).ok()
    } else {
        None
    };
    runtime().spawn(async move {
        let future=AssertUnwindSafe(dispatch(op,handle,Reader{bytes,offset:0},&flow)).catch_unwind();
        let outcome=tokio::select! {
            _=cancel.cancelled()=>Some(None),
            result=future=>match result {Ok(Ok(()))=>None,Ok(Err(e))=>Some(Some(e)),Err(_)=>Some(Some(CoreError::new(CoreErrorKind::Storage,"A native Matrix operation failed.",true)))},
        };
        if let Some(sub)=cleanup && let Ok(session)=session(handle){session.close_timeline(sub).await;}
        jobs().lock().unwrap().remove(&token);
        match outcome { Some(Some(e))=>{e.record_operation(op);flow.fail(e)}, Some(None)=>{flow.post(DONE,None);}, None=>{if matches!(op,4|5|12|18|40|63|72|80){flow.post(DONE,None);}} }

    });
    token
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::api::devices::tests::{fixture_session, has_pending_challenge};

    async fn wait_for_resource_drop<T>(weak: std::sync::Weak<T>) {
        tokio::time::timeout(std::time::Duration::from_secs(3), async {
            while weak.upgrade().is_some() {
                tokio::time::sleep(std::time::Duration::from_millis(1)).await;
            }
        })
        .await
        .expect("released resource was retained after asynchronous teardown");
    }

    #[tokio::test]
    async fn session_release_cancels_children_before_waiting_for_refresh() {
        let (_fixture, session, client) = fixture_session().await;
        let session = Arc::new(session);
        let attempt = session
            .begin_device_removal("OTHER".into())
            .await
            .unwrap()
            .unwrap();
        let refresh = client.lock_session_refresh().await;
        let weak = Arc::downgrade(&session);
        let id = insert(Resource::Session(session.clone()));

        release(id);

        assert!(resource(id).is_err());
        assert!(session.stop.is_cancelled());
        assert_eq!(
            attempt
                .submit_password("synthetic-password".into())
                .await
                .unwrap_err()
                .kind,
            CoreErrorKind::Closed
        );
        assert!(!has_pending_challenge(&attempt));
        drop(refresh);
        drop(session);
        wait_for_resource_drop(weak).await;
    }

    #[tokio::test]
    async fn device_removal_release_and_unclaimed_replies_clear_owned_challenges() {
        unsafe extern "C" fn closed_port(_: i64, _: *mut CObject) -> bool {
            false
        }
        let (_fixture, session, _client) = fixture_session().await;
        for route in ["release", "unclaimed", "closed port"] {
            let attempt = Arc::new(
                session
                    .begin_device_removal("OTHER".into())
                    .await
                    .unwrap()
                    .unwrap(),
            );
            let weak = Arc::downgrade(&attempt);
            assert!(has_pending_challenge(&attempt));
            if route == "closed port" {
                let flow = Flow {
                    id: 1,
                    port: 1,
                    post: closed_port,
                    cancel: CancellationToken::new(),
                    capacity: Arc::new(Semaphore::new(1)),
                };
                flow.handle(Resource::DeviceRemoval(attempt.clone()));
                assert!(flow.cancel.is_cancelled());
            } else {
                let id = insert(Resource::DeviceRemoval(attempt.clone()));
                if route == "unclaimed" {
                    let mut buffer = Buffer::new(vec![ABI_VERSION as u8]);
                    *buffer.handle.get_mut().unwrap() = Some(id);
                    drop(buffer);
                } else {
                    release(id);
                }
                assert!(resource(id).is_err());
            }
            assert!(!has_pending_challenge(&attempt), "{route}");
            assert_eq!(
                attempt
                    .submit_password("synthetic-password".into())
                    .await
                    .unwrap_err()
                    .kind,
                CoreErrorKind::Closed,
                "{route}"
            );
            drop(attempt);
            wait_for_resource_drop(weak).await;
        }
        session.shutdown().await;
    }

    #[test]
    fn exported_abi_matches_the_current_header() {
        assert_eq!(bloat_abi_version(), 20);
        assert!(include_str!("../include/bloat_matrix.h").contains("Desktop ABI v20;"));
    }

    #[test]
    fn dart_major_two_layout_matches_64_bit_headers() {
        assert_eq!(std::mem::size_of::<CExternal>(), 40);
        assert_eq!(std::mem::size_of::<CObject>(), 48);
        assert_eq!(std::mem::offset_of!(CObject, value), 8);
    }

    #[tokio::test]
    async fn failed_port_post_reclaims_buffer_and_backpressure() {
        unsafe extern "C" fn closed_port(_: i64, _: *mut CObject) -> bool {
            false
        }
        let capacity = Arc::new(Semaphore::new(1));
        let cancel = CancellationToken::new();
        let flow = Flow {
            id: 1,
            port: 1,
            post: closed_port,
            cancel: cancel.clone(),
            capacity: capacity.clone(),
        };
        let mut buffer = Buffer::new(vec![1]);
        *buffer.permit.get_mut().unwrap() = Some(capacity.clone().acquire_owned().await.unwrap());
        assert_eq!(capacity.available_permits(), 0);
        assert!(!flow.post(DATA, Some(buffer)));
        assert!(cancel.is_cancelled());
        assert_eq!(capacity.available_permits(), 1);
    }

    #[test]
    fn arguments_reject_bad_utf8_tags_and_truncation() {
        for bytes in [vec![2, 0, 0, 0], vec![1, 0, 0, 0, 255], vec![4, 0, 0, 0]] {
            let mut reader = Reader { bytes, offset: 0 };
            assert!(reader.string().is_err());
        }
        let mut reader = Reader {
            bytes: vec![2, 0, 0, 0],
            offset: 0,
        };
        assert!(reader.optional().is_err());
        reader.offset = 0;
        assert!(reader.boolean().is_err());
    }
}
