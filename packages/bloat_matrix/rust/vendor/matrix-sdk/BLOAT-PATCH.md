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
