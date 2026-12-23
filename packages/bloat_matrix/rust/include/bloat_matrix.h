#ifndef BLOAT_MATRIX_H
#define BLOAT_MATRIX_H
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif

/* Desktop ABI v50; 64-bit only. See docs/native-ffi.md for the wire schema.
 * Replies end with optional image attachment metadata. 216 takes room, target event,
 * and image revision and returns optional thumbnail bytes.
 * Room summaries end with an optional activity timestamp (u64 ms), optional room avatar key,
 * at most 1,000 unread thread records, and the totals of all unread threads (u64 threads,
 * notifications, mentions). Spaces list at most 4,096 children, joined rooms first.
 * Timeline read receipts contain a user ID and optional u64 timestamp in ms; a message lists
 * at most 64, keeping its author's, followed by a u32 count of all its readers.
 * Timeline updates end with up to 500 room joins and leaves (preceding message count,
 * row ID, user ID, name, i64 ms, joined flag). Threads carry an empty list.
 * Messages end with an optional sender avatar key, the action flag and the optional
 * plain and HTML text kept for a removed message. 225 lists a message's versions
 * (room, event) -> body, optional HTML, u64 ms; 226 keeps removed messages' text (bool).
 * 214 reads local member profiles (room, user) -> name, optional avatar key. 215 fetches a
 * thumbnail (room, user, expected key) -> optional bytes.
 * 212 fetches the current room avatar thumbnail (room, expected key) -> optional bytes.
 * 213 lists highlighted events (room, cached, optional cursor) -> events and optional next cursor.
 * 208 opens a local archive (path, key, user, device) -> archive handle.
 * 80 streams live-account search (query, optional room, oldest first, optional thread root).
 * 209 streams archive search (query, optional room, oldest first); 210 requests its next page (u32).
 * 217 registers or removes a mobile pusher (app ID, push key, scope, optional gateway,
 * device name, default_payload JSON object).
 * Room updates end with optional per-room send issues without previews.
 * 218 reads a failed send (room, u32 offset) and up to 50 waiting items.
 * 238 takes room, transaction, u32 action (retry 0, discard 1, cancel waiting 2)
 * and review token. False means the queue changed and no action was taken.
 * 222 streams local device verification state.
 * 223 lists which of at most 100 events the room's cache places at or before an event,
 * leaving out thread replies (room, read-through event, events) -> events.
 * 219 reads a room's sticker catalog (room) -> packs and readable notices; 220 fetches a
 * sticker preview offered by that catalog (room, media URI) -> optional bytes; 221 sends a
 * sticker (room, pack ID, key, expected media URI, optional thread root).
 * 211 returns local context (room, event, optional thread) -> list of cached results.
 * 230 joins a room's call (room) -> call handle at once, connecting (macOS only; fails
 * elsewhere); a failed join ends the call with a reason. On the call
 * handle: 231 streams call state until it ends, 232 sets the microphone (bool), 233 leaves.
 * 234 streams the user IDs in a room's call (room).
 * Call state is phase, microphone, camera, screen (u32 0 off, 1 preview, 2 sharing),
 * speaking, members, optional notice, optional ended reason; a member ends with camera and
 * screen flags. 237 changes screen sharing
 * (u32 0 stop, 1 pick and preview -> bool picked, 2 share the preview). 235 turns the camera on or off (bool).
 * 236 shows a device's video (user, device, u32 source 0 camera 1 screen, u64 sink address)
 * and streams its frame sizes (u32 width, height, clockwise rotation in degrees) until it
 * ends. The sink is 40 bytes, 8-byte aligned: u64 version 1, context, retain(context),
 * release(context), push(context, CVPixelBufferRef borrowed for the call). It is retained
 * at the request and released before the stream's terminal message; nothing is pushed
 * after it.
 * 45 pages latest edits (room, optional thread root, optional cursor).
 * Room policies end with the room IDs a restricted join rule allows.
 * Operation 207: session with empty input -> streaming u32 search index state.
 * Operation 97: session + one user-ID string -> owned Verification resource.
 * Arguments are exclusively owned input buffers. request consumes them even
 * on rejection. Free only inputs that were never submitted; never libc-free.
 * post is Dart NativeApi.postCObject, VM API major 2, not a Dart callback.
 * Replies are [request_id, kind, buffer_address, external_Uint8List_or_null].
 * kind: 0=result, 1=stream item, 2=stream done, 3=typed CoreError.
 * Each reply buffer is VM-owned and reclaimed by its external-data finalizer.
 * ack releases backpressure and claims a returned resource, but never frees
 * reply bytes. keep_alive MUST be a Dart FFI Handle to that external Uint8List.
 * claim=0 discards any unclaimed resource. Cancelled replies still need ack.
 * Streams allow four unacknowledged items. cancel is idempotent; completion of
 * cancellation is the stream's terminal message, sent after native cleanup.
 * Resource IDs are opaque, monotonic, never pointers. Release is idempotent.
 */
typedef struct BloatBuffer BloatBuffer;
typedef struct _Dart_Handle *Dart_Handle;
uint32_t bloat_abi_version(void);
uint32_t bloat_scalar(uint32_t value);
const BloatBuffer *bloat_buffer_new(size_t length);
uint8_t *bloat_buffer_data(const BloatBuffer *input);
void bloat_buffer_free(const BloatBuffer *input);
bool bloat_buffer_ack(const BloatBuffer *reply, uint64_t claim,
                       Dart_Handle keep_alive);
uint64_t bloat_request(uint32_t operation, uint64_t resource,
                        const BloatBuffer *input, uint64_t request_id,
                        int64_t port, const void *post);
void bloat_cancel(uint64_t token);
void bloat_handle_release(uint64_t resource);
void bloat_handle_finalize(void *resource_token);
#ifdef __cplusplus
}
#endif
#endif
