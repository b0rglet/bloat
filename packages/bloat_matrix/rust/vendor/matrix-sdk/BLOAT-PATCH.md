# Private room-cache publication ordering patch

The local echo snapshot also omits requests with a persisted cancellation
intent. Cancelling an in-flight send already emits a cancellation update while
the SDK finishes its network request and dependent redaction. A later snapshot
must not resurrect that cancelled echo. A controlled queue regression keeps a
request in flight and verifies that cancellation hides only that request,
without deleting or replacing the SDK's durable work.

`RoomSendQueue::has_pending_requests` exposes a synchronized snapshot of regular,
in-flight and dependent SDK work. It holds the queue's existing store lock across
both durable lists, so moving dependent work into the regular queue cannot look
empty. Bloat uses it while holding its shared room mutation lock before leaving;
new queue intake remains excluded until leave finishes. Hidden cancelled-send
redactions therefore retain room membership until they settle. This API does not
change queue processing or cancellation, and callers must still serialize their
own new intake. Controlled queue tests cover parent completion, dependent-only
cleanup and store-lock transitions; an adapter HTTP regression checks cancellation,
failed redaction, retry and eventual leave.

Snapshot: matrix-sdk 0.19.1 from the published Cargo registry package.
Original package SHA-256:
`2afc652a144822f6fbe24084e08bc59cb483fd0b504396d492131dec0749396e`.
Original copyright headers are retained; LICENSE contains Apache-2.0.

The production change retains the room-cache write lock for thread-summary
publication and moves the sync/send-queue write-lock release until after the
corresponding timeline, receipt and member updates have been published.
Previously the shared sync/send-queue insertion path released the lock before
broadcasting its index-based diffs. Another writer could publish first, or a
new subscriber could snapshot the mutation and then receive it again as a diff.
This corrupts an existing SDK UI timeline while cache memory/storage remain
correct. A fresh timeline consequently differs from the old one.

Two controlled regressions pause publication to prove both races: the old code
duplicates a snapshotted event and publishes concurrent events in reverse cache
order. That scheduling gate exists only under cfg(test); the publication-order
change adds no crypto, sync owner or send-queue policy in production.
Actual encrypted outage/media tests also require all expected event IDs and
decrypted bodies in the existing live timeline after SDK backfill. Search/context
reads cannot substitute for that assertion.

The upstream regression workspace is separate from Bloat's runtime workspace
and retains its own locked test dependencies. It uses the same private common
and observer patches. Build its tests outside this vendor directory using
`CARGO_TARGET_DIR` as configured by tool/check.sh. No runtime dependency or
feature is added. The entire source snapshot and this patch remain native
inputs, source-built through pinned dnix and checked against dnix.lock.

The secure-shutdown follow-up adds `Client::lock_session_refresh` and an opaque
`SessionRefreshGuard`. Each real Matrix/OAuth refresh holds a shared read guard;
the detached OAuth response-processing task retains it even when its caller is
cancelled. A write guard waits for processing and freezes new refreshes while
the app securely persists its final SDK session. Dropping it resumes refresh;
committing it rejects later refresh without network I/O. This preserves SDK
token/crypto ownership and avoids an otherwise unnecessary refresh at exit.
A real delayed HTTP OAuth regression in Bloat cancels the original caller,
verifies the final rotated record, resumes after simulated save failure, and
checks committed shutdown cannot rotate again.

Homeserver discovery also preserves the HTTP error from the `/versions`
fallback when well-known discovery fails. Previously a missing well-known
document could mask an unavailable or rate-limited homeserver with its earlier
404 error; disabling well-known lookup instead reduced the failure to an
invalid server name. The fallback now returns `ClientBuildError::Http` with
the actual response or transport failure. URL validation and successful
discovery are unchanged. Bloat's login regressions exercise well-known 404
followed by fallback 503, 429, connection loss, permanent 404 and malformed
success responses, including proxy-generated bodies and credential-safe
classification. The SDK's disabled-discovery regression checks the preserved
404 response. No request, retry, crypto or C ABI policy changes.

`Client::cached_notification_settings` exposes the existing SDK notification
settings only when valid push rules are present in the local account store.
Unlike the convenience accessor, it returns `None` for missing rules and
propagates storage/deserialization errors instead of substituting default or
empty rules. Bloat can therefore show an unknown room mode while settings load
and retain one SDK-owned settings handle for synced Mute/Unmute. The existing
accessor, push-rule evaluation and mutation behavior are unchanged. Regressions
cover missing/malformed data, a closed SQLite store, and subsequent account-data
sync updating the retained handle.

Files changed from the published crate carry Bloat modification notices. Their
upstream copyright notices and Apache-2.0 terms remain in force; this local
maintenance policy adds no restriction to those license grants. Publication is
a separate repository action requiring authorization. Re-evaluate the ordering
and controlled regressions when updating the pinned SDK rather than carrying
the patch blindly.

The SQLite client builder retains a shared handle to its existing event store
for local encrypted search (and enables persistent message history across
all-room topology resets). `Client::local_search_index` supplies SDK-known room
IDs and the current ignore policy. This is the same SDK store, not a second
sync/crypto owner. Its SQLite dirty outbox, encrypted index and stable paged
readers are described in the SQLite/search patch notes.

The streamed-media extension retains a concrete protected SQLite media-store
handle in the SDK client. `Media` exposes bounded staging/read operations, and
`RoomSendQueue::send_attachment_from_cache` claims completed staging once and
owns enqueue completion even if the caller is cancelled. Startup cleanup reads
both primary and dependent queue references before deleting abandoned protected
chunks. Ambiguous storage failures preserve queued content. Buffered callers
remain supported; arbitrary files are not reconstructed as a single `Vec`.

Uploads read protected chunks through the SDK `AttachmentEncryptor` on a bounded
worker/channel. The configured SDK HTTP client supplies routing, TLS policy,
authentication and typed response handling; retries reopen the source and token
recovery shares the existing SDK helper. Homeserver upload limits still apply.
The producer completes after its exact declared byte count, so a transport that
drops its body at Content-Length cannot misclassify a completed upload as
cancelled. Regressions cover that deterministic completion race, partial
cancellation, premature EOF, encrypted 20 MiB round-trip, retry and server-size
rejection. This adds no exit helper or graceful-quit wait.

The focused timeline persists messages first seen through remote context or
directional pagination in the SDK event store. Opening a permalink can make its
message available to offline search. Account shutdown explicitly releases the
encrypted search writer before another client can restore the same store.

The client exposes its existing local event store for unread thread snapshots and change notifications.

A focused-event cache can request context from the homeserver when the local
lookup fails. The receipt filter counts only explicit thread replies in thread
unread counts. It excludes the root, which the thread cache stores but which
belongs to the main timeline for receipts, and non-thread relations to the root.
A thread opened on a message without replies therefore has nothing unread; it
could not be cleared otherwise, as Synapse refuses a thread receipt on a root
that has no replies.

Disk back-pagination in the room and thread caches publishes its timeline
diffs from `load_more_events_backwards`, while that function still holds the
cache's state write guard. Upstream published them later, from
`conclude_backwards_pagination_from_disk`, after the guard was released, the
same race the sync path fix above removes.

Upload progress for a streamed attachment takes its total from the size the
protected chunk store recorded when the upload was sealed
(`Media::chunked_media_size`). Buffered media still uses the length of its
content in the media store.

When a streamed upload cannot read its protected chunks (a missing chunk or a
decode failure), `upload_chunked_media` returns that local error instead of
the failed HTTP request it causes. It is not retried as a network failure; the
send queue treats it as unrecoverable and marks the request wedged with that
reason, as the buffered path does for missing content. A reader that stops
only because the HTTP body was dropped still follows the HTTP retry policy.

A reaction, edit or reference whose target is a cached thread root, which has
no `m.thread` relation itself, is also routed to that thread's cache, so an
open thread timeline sees relations on its root.

Receipts in a sync event are grouped per receipt rather than by the scope of
the first receipt under each event, so one event can carry both room and
thread receipts. With the SQLite store, the signed-in user's own unthreaded
`m.read` and `m.read.private` receipts are also projected onto threads:
`aggregator::project_unthreaded_receipts` asks matrix-sdk-sqlite's
`thread_positions_at_room_receipt` (`receipt_projection.rs`) for the last
reply at or before the receipt in stored room order, for each thread
in the sync update or with unread messages, and adds a thread receipt on that
event. A room-wide read therefore clears the thread replies it covers.

A thread's first back-pagination no longer waits for a sync pagination token.
The shared pagination waits up to three seconds for one when a cache has none,
which suits the room cache: its first sync brings one. Sync gives a thread a
token only together with new events in that thread, and those events arrive
with their own gap, so a thread without one waited the full timeout before
`/relations` started from its latest event. Opening any thread without
replies in the current sync therefore took over three seconds. The thread
cache now reports that it has waited when it starts from the end of the
thread. A Bloat regression opens such a thread through the SDK and requires
its first page, including the root, without waiting.

A thread no longer stores a gap before each sync batch. Every thread in a sync
receives the room's previous-batch token, and the thread cache inserted a gap
for it whenever one was present, while the room cache drops the token when the
sync is not limited and the room already has events. A thread whose replies
arrived over many syncs was therefore stored as many small chunks separated by
gaps; each back-pagination resolved one gap with a `/relations` request that
returned events already known, so opening it took one request per sync batch.
The thread cache now applies the room cache's rule. A patched SDK test syncs a
thread's replies in separate batches and requires a stored gap only before the
first batch and before a limited sync.

The client can keep what a redacted message showed, for a user who asks to see
deleted messages. `Client::set_keep_redacted_content` is off by default, as the
Matrix specification expects clients to discard redacted content. While it is
on, the room and thread caches, just before they replace a stored room message
with its redacted form, keep its readable content, or the new content of its
latest valid edit, in the local SQLite store. An edit counts only when
`check_validity_of_replacement_events` accepts it, as the timeline requires, so
a cleartext edit of an encrypted message or one by another member is never
kept. Ciphertext that was never decrypted and other event types are not kept.
The setting is asked again inside the store's write, so a redaction being kept
while the setting is turned off cannot outlive the erase that follows. A
failure to keep loses only the copy; the redaction applies regardless. Changes
of the setting are observable, so presentations can show or hide kept content.
A patched SDK test covers the choice of content.

## Reaction delivery

A room may have a reaction the local device has not synced. Another client
can have sent it while offline, or the server can have accepted a send just
before the sending process exited. Some servers store a second annotation
and others reject even an identical transaction as a duplicate, leaving
the room queue blocked.

For reactions only, the queue checks the target's annotations at delivery.
It accepts an existing, unredacted reaction from the current account with
the same target and key as completion, using its real event ID for dependent
operations. It reads at most three pages of 100 within a three-second budget.
If relations are unavailable or there is no match, normal delivery with the
original transaction ID still applies. This cannot make simultaneous sends
atomic across devices. The Tuwunel and Dendrite regressions count requests
and raw stored events through a lost response, offline delivery and removal.
