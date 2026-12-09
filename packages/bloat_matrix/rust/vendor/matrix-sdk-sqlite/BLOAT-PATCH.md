# Private source-bound media cache patch

Snapshot: matrix-sdk-sqlite 0.19.1, published crates.io archive SHA-256
`8d4271e06d52a17bc6ec39b5a2985b65dcced737969fac3678967783656edb34`.
Original copyright and Apache-2.0 license are retained.

Bloat always opens SDK SQLite stores. Its remote media cache format key now
includes a versioned SHA-256 of the complete MediaSource, including encryption
key, IV, hash and version. Serialized source secrets are zeroized after hashing.
URI indexing is unchanged, so URI-wide deletion removes every source variant;
SDK retention, encryption, concurrent writes and upload-key replacement remain
owned by the SDK store. Plain and encrypted remote keys both change so legacy
plaintext entries with no source binding are never trusted as another source.
Existing remote downloads are refetched once. Local send-queue keys retain their
old representation to preserve unsent attachment bytes across upgrades.

The SDK memory store is not modified or used by Bloat production sessions.
Modified upstream files carry Bloat modification notices; the original
copyright notices and Apache-2.0 terms are retained, including the complete
license text in LICENSE. Re-evaluate this patch when updating the pinned SDK.
Publication is a separate repository action requiring authorization; that
maintenance policy adds no restriction to the Apache-2.0 license grants. The
verified archive plus matrix-sdk-sqlite.patch reconstructs this directory;
all files remain pinned native build inputs.

Large attachments also use SDK-owned chunked storage. Media-store schema v3
adds encrypted chunks capped at 256 KiB per read/write, with contiguous offsets,
optional expected lengths, atomic completion and a single enqueue claim. A
normal media parent row preserves SDK retention protection, upload-key changes
and deletion; foreign-key cascades move or remove every chunk together. Cache
limits count the full stored attachment length. Chunk staging requires the
StoreCipher and has no plaintext fallback.

Bloat opens each account under its exclusive account lease. A fresh store open
removes incomplete staging. Once both stores are open, the SDK enumerates every
primary and dependent send-queue reference before collecting completed,
protected staging with no durable owner. An enumeration failure prevents this
cleanup. Completed queued files survive restart; unprotected downloaded cache
entries retain the ordinary SDK retention policy.

A new media store uses incremental auto-vacuum from its first table. A store
made without it switches at the next VACUUM the store already runs (a cleanup
that removed media, or an explicit optimization), never by rewriting the
database when it opens; a failed VACUUM leaves it unchanged until the next one.
Releasing or cancelling staged chunks, collecting abandoned completed staging
and removing incomplete staging at open then return the freed pages to the
file system in bounded `PRAGMA incremental_vacuum(512)` steps, each stepped to
completion on the write connection taken anew so that other writes run
between steps, until no page is free or a step frees none. Only when a step
freed pages does a truncating WAL checkpoint follow. A released
multi-gigabyte transfer thus does not stay in the database as free pages,
and the rest of the database is not rewritten. Reclaiming is best effort: a
failure is logged, and neither the store's open nor the removal fails
because of it; closing the store ends a reclaim without a warning. Regressions remove staging
each of these ways, release staging that live media was written after and
check that the file and the WAL shrink, and check that an earlier store keeps
its mode at open and switches at its next cleanup or optimization.

The event cache also exposes bounded local context around a stable event ID.
It follows stored room/thread chunk links, stops at real gaps, and preserves
unknown continuations when topology is missing or the cached live tail is
reached. Stored replacements hydrate the original event's bundled edit without
changing its identity or encryption metadata. Offline message navigation uses
this SDK data; it does not maintain a second timeline store.

Local search is owned by the same encrypted event store. Schema v19 records
hashed dirty-event keys transactionally with every event insert/update/delete,
including thread-only history and store-only decryption. Bounded catch-up writes
an account-wide authenticated encrypted Tantivy index and acknowledges each key
only after committing, with a sequence check that preserves concurrent changes.
Missing derived index data is rebuilt from retained SDK events. Source keys,
message text, IDs and timestamps never enter a plaintext search database.

Migration 021 queues a relation's target only when the relation belongs to the
target's own room, and corrects existing entries, so a relation sent in another
room cannot remove its target from search and exports. Catch-up applies the
deletion of an event that is gone even when its room is not loaded, which
covers forgotten rooms. A bounded merge policy rewrites a segment of at most
64 MiB on its own once more than a quarter of its documents are deleted, so
deleted messages are compacted out of large segments.

Effective-message projection validates replacements and chooses raw timestamp /
event-ID order. Relation rows are processed incrementally; a redacted direct
copy overrides a stale bundled replacement even after losing its relation.
Search readers pin their index generation and page by date/sequence without a
history, age, or total-result cap. A keyed semantic digest separates sensitive
body/authenticity changes from unchanged ciphertext rewrites and timeline
relinking; the adapter invalidates open search views for those changes.

The SDK keeps any event as raw JSON, but the semantic digest and derived
documents such as the search index build a serde_json value, which fails for
JSON nested deeper than 128 levels or holding a number outside f64. (The SDK's
own reader of stored events keeps the event raw since the matrix-sdk-common
patch.) Any room member
can send such an event, also inside an encrypted payload. The store therefore
checks that each event it writes can be read back, with headroom for derived
documents such as the search index that nest it deeper. One that cannot is stored
with its type, IDs, sender, state key, timestamp and content but without
`unsigned`, which can bundle another sender's event; if it still cannot be read
its content is stored empty. It then no longer rejects the transaction that
carries its whole batch and cannot make a later load of its chunk fail, which
the event cache answers by clearing the room. Focused-history retention treats
an `unsigned` object it cannot read as not redacted. Regressions store such
events through the sync and focused-history paths, read them back and index
their neighbours. Rows written by an earlier build are not rewritten: search
catch-up indexes a readable copy of such a row instead of stopping its batch,
and a regression stores one as an earlier build did and checks that it and the
event behind it are found.

SDK-created persistent event caches retain encrypted event content when resetting
all timeline links after ignored-user changes or missed broadcasts. Explicit
per-room deletion still removes source history and schedules index deletion.
Search handles apply the SDK's current ignored-user list. Existing unconfigured
standalone store callers retain the original clear-all behavior.

Event-cache schema v20 stores each linked chunk's exact event count alongside
its links. Opening a conversation for the first time in a process can initialize
the SDK ordering tracker by reading one row per chunk. The migration backfills
counts from existing room and thread links in one transaction. SQLite triggers
keep counts consistent with inserted, deleted and moved links, including on
rollback. Gap chunks retain a count of zero.

Focused network history inserts missing events through the same encrypted
event store and dirty outbox. Context snapshots preserve current sync data and
can apply server redactions. They do not manufacture links across server gaps.
A closing search owner waits for in-flight writer work and rejects subsequent
writes through old handles. Store reopen enables its writer again.

On Windows each pooled SQLite connection holds a read lease until its raw
connection has dropped on the blocking runtime. Shutdown waits for these leases
and reports a storage error if a reader outlives the five-second drain deadline.
A later close or reopen finishes draining the same pool.

The event cache projects nonzero thread receipt counters from its encrypted thread metadata. It hydrates the projection on first use, updates it on SDK writes, and wakes the account room publisher when counts change. Hydration lists only threads with a stored reply: older builds counted a thread's root as unread, so a thread opened on a message without replies could be saved as unread with nothing in it to read. `thread_positions_at_room_receipt` returns only replies, never the root.

Event-cache schema v22 gives the v5 search index its own persistent dirty queue.
The legacy queue remains available to older builds. An acknowledgement in either
generation leaves the other generation's pending work intact. The index writer
retires superseded and damaged directories after taking their writer locks.
On Windows, which refuses to rename a directory while a file inside it is open,
the lock is released just before the rename, and a directory another writer
still uses is left for a later open; that is logged with the OS error code,
because access-denied also covers a permission that never allows the rename. Cleanup is best effort, so a directory that
cannot be retired never stops the current index from opening. A segment that
fails to open in the writer or reader is treated like damaged metadata, and the
index is retired and rebuilt from retained events.
Snapshot shutdown releases pinned readers before the store is reopened.

Each SQLite media send persists its runnable upload and its dependent send in
one state-store transaction. A failed insert rolls back both records.

Event-cache schema v23 adds `bloat_kept_redactions`, the content a redacted
message showed while the user asks Bloat to show deleted messages. Its event
and room keys are hashed like the `events` table's and its content is encrypted
with the store cipher, with no plaintext fallback. The first content kept for an
event stays. Keeping takes a check run while the write connection is held,
which erasing also takes, so nothing is kept after keeping is turned off and
its erase has begun. A trigger removes the copy with its event, so removing a
room or clearing the cache removes it too, and the store can erase every copy
at once.
Search, exports and notifications never read this table. A regression keeps,
reads, scopes and erases content and checks the stored bytes are not readable.
