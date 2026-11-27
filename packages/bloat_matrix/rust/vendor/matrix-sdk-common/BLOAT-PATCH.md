# Private SDK task-lifetime patch

Snapshot: matrix-sdk-common 0.19.1 from the published Cargo registry package.
Original package SHA-256: `457c2b3c8995cb0f20b882ece41f5a31f07e4e556bafbe37c2c8f3f2d02f638f`.
Upstream copyright headers and Apache-2.0 license are retained.

The task monitor previously removed registrations only after awaited futures
returned. Tokio cancellation drops the future before that code runs, leaving
its abort handle in the monitor for the client's lifetime. Those handles retain
task allocations across repeated timeline construction/destruction.

The local patch uses a captured RAII registration with a weak registry reference.
It removes the entry on completion, panic, cancellation and abort before first
poll. An atomic completion flag prevents re-insertion if a fast task finishes
before registration. The registry lock protects that check and insertion.
Intentional abort still produces no failure report. SDK APIs, crypto, sync,
session data and durable queues are unchanged.

Regressions cover immediate drop of 128 tasks, cancellation of a started fallible
task, and repeated successful completion; existing failure/abort tests also run.
The published package omits its workspace-only test-macro crate. A native
`cfg(test)` alias to Tokio's test attribute enables these tests without another
runtime or macro dependency. The stored timeline-event reader also accepts legacy and current event envelopes.
It preserves the embedded JSON as a raw event until the SDK needs its content,
including when restoring a room with a saved latest event.

Modified upstream files carry Bloat modification notices and keep their
original copyright notices and Apache-2.0 terms. Publication is a separate
repository action requiring authorization; that maintenance policy adds no
restriction to the license grants. Re-evaluate this patch when updating the
pinned SDK; do not carry it without its cancellation and registration-race
checks. Native source inputs include this whole directory and are still
hash-verified through dnix.
