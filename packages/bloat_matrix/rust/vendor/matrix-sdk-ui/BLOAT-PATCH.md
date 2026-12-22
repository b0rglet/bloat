# Private timeline coherence patches

Published matrix-sdk-ui 0.19.1 source snapshot, Cargo registry package SHA-256:
`e43a190b56df060b5a901d0e783e04002612981d1fef9562a44bf69330bb5257`. Original copyright headers are retained; LICENSE is Apache-2.0.

Three independently reproduced bugs are fixed without changing public APIs:

* Construction ignored the snapshot paired with the room-cache subscription and
  read another snapshot after asynchronous setup. An intervening sync event was
  then applied twice. The builder now passes its paired snapshot into the private
  live-focus initializer. A test-only per-builder gate deterministically delivers
  a real mocked sync during construction: the original code yields two copies,
  the patched code one. Production has no gate field or wait.
* A timeline clear preserved local echoes by removing visible remote items. Hidden
  remote metadata survived, so later index-based Set/Remove updates addressed the
  wrong event. Clear now also resets remote metadata, preserving the actual local
  echoes. A regression starts with an invisible reaction and a pending send,
  clears, then verifies the next remote update and the unchanged pending send.
* Lag recovery installed a cache snapshot but kept the old receiver, whose
  retained diffs were already represented by that snapshot. Room, thread,
  event-focused and pinned consumers now retain the replacement subscriber
  paired atomically with the reset snapshot. A failed reset retries the
  subscription with a delay. The consumer resumes only after a fresh snapshot
  and receiver are available together. An actual SDK room-cache
  regression overflows its 32-update channel with 40 SDK sync-to-cache updates,
  then runs the real controller/update task through a post-reset fence. Before
  the fix it yields 73 events instead of 41 by replaying the retained 32 updates.
  A matching thread-cache regression covers thread recovery. These are SDK
  cache/controller tests with synthetic events, not a Tokio-only channel model
  or a packaged Bloat account/isolate acceptance test.

SDK ownership of crypto, sync, local echoes, and queue persistence is unchanged.
No Dart/Flutter repair, periodic reset, parallel store or runtime dependency is
added. The strict encrypted outage/media regression requires all expected IDs and
bodies in the already open live timeline; search/event-context reads cannot heal
or substitute for that check.

The independent upstream test workspace has its own lock and uses the same
private SDK/common/observer patches. tool/check.sh runs these regressions
with build outputs outside vendor/. Root Cargo.lock retains the existing runtime
versions. All source files remain pinned dnix native inputs with mandatory hash
verification. Modified upstream files carry Bloat modification notices and keep
their original copyright notices and Apache-2.0 terms. Publication is a separate
repository action requiring authorization; that maintenance policy adds no
restriction to the Apache-2.0 license grants.

## Poll closure correctness

Bloat's poll UI uses the SDK's MSC3381 state and send queue. Poll end aggregations
now retain their sender and the SDK room's redaction permission when received.
Only the creator or a moderator can close the poll, including when the closure
is received before its start event. Unknown permissions fail closed for other
senders. Local queued closures wait for their server echo before closing; a
failed or cancelled closure therefore leaves voting available. Out-of-order
valid closures choose the earliest server timestamp, as MSC3381 requires.
Each valid closure retains its event ID. Redacting a closure, including the
SDK's cancellation of an in-flight send, restores the next earliest closure
or reopens the poll when none remain.
The poll regressions cover unauthorized and moderator closures, deferred
aggregation, cancellation and timestamp ordering. A thread-timeline regression
ends a poll that is the thread root through the SDK's sync-to-cache path and
checks that the open thread timeline closes it; the SDK forwards relations
that target a cached thread root to that thread. Crypto and vote aggregation
remain SDK-owned.

Rich text, edits and notification bodies share a markup budget before HTML
sanitization: at most 64,000 bytes, at most 32 attributes in any tag, no
raw-text, RCDATA, plaintext, SVG, MathML, template or select element, and
either at most 128 '<' characters of any kind, or at most 2,048 in strictly
nested markup with at most 64 open elements, of which at most 8 are formatting
elements. Tags, comments and doctypes are found as the HTML tokenizer finds
them, so a comment or quoted value cannot hide a tag, and a tag the input ends
inside still counts its attributes. Strictly nested markup has no comments,
doctypes, bogus comments such as `<?x>` or `<!x>`, or `</>`, no button inside a
button, and every end tag closes the most recently opened element once the
parser's certain implied end tags are applied: li, dd/dt, p and td/th start
tags close an element of their kind on top, a tr start tag closes the cells on
top and then a tr, and, while no table is open, a ul, ol or dl end tag closes
the li, dd, dt, p, td, th and tr elements above its element. Other end tags
close nothing implicitly, because the parser may already have closed or ignored
their element, and no formatting element is ever closed implicitly. The parser
then holds no more open elements than the scanner, apart from table sections it
implies, and re-creates at most 8 formatting elements of at most 32 attributes
per tag. This bounds the nesting that overflowed the sanitizer's stack, the
quadratic re-creation of formatting elements and the attribute copies it makes,
while long lists, many paragraphs and tables keep their formatting, also lists
and paragraph runs that omit optional end tags. The most expensive accepted
input sanitizes in under 25 ms in a release build. The Flutter app applies the
identical rule before its own parser. If formatting exceeds the budget and
contains a spoiler, the replacement keeps concealment in both plain previews
and the timeline.

Timeline messages and their edits are sanitized as in the compat mode, and also
keep the HTML `<time>` element with only its `datetime` attribute (MSC3160),
which the specification's list lacks. A reader's client can then convert a time
a message states into its own zone, whichever client sent it. Every other
attribute on `<time>` is removed, other elements are sanitized as before, and
the reply fallback is still removed when asked. A regression checks each of
these. Notification bodies keep the compat mode.

## Reactions outside focused history

A reaction can arrive long after its message. Opening a permalink, search hit
or saved position used to count only reactions in the loaded context and new
ones arriving over sync. The same message could show two likes in the live
room and one in history.

On opening, paging or resetting a focused timeline, the controller now looks
up stored annotations for newly loaded messages in the room event cache. It
limits concurrent lookups to eight and makes no network requests for them.
Direct, unredacted reactions from visible users outside the page enter the
existing aggregation registry. The SDK retains the reaction event IDs for
removal and counts each sender once per key. The focused timeline's event
order and pagination boundaries stay intact.

Some servers accept duplicate annotations for the same emoji from one user.
On an explicit toggle off, the SDK now redacts each known event ID for that
sender, key and target. The regression verifies that removing both copies
of one like preserves the other sender's like and our second emoji.
