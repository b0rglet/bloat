# Private subscriber lifetime patch

Base: the published `eyeball` **0.8.8** crate, crates.io archive SHA-256
`d93bd0ebf93d61d6332d3c09a96e97975968a44e19a64c947bde06e6baff383f`.
Original package metadata, `Cargo.toml.orig`, source and tests are preserved.
The original MPL-2.0 license applies; its text is included in `LICENSE`.
Modified files explicitly retain MPL-2.0. No upstream repository interaction,
issue or publication was performed. Repository publication remains a separate
authorized action; that maintenance policy adds no restriction to MPL-2.0
rights in this source or its modifications.

The published observable stores a fresh strong task waker for every pending
poll. Those wakers are drained only when its value changes or closes. Dropping
an idle subscriber therefore leaves its task referenced by a long-lived
publisher. Matrix's timeline `SkipCount` observable is often unchanged; repeated
room opens retained completed Bloat FFI Tokio tasks of about 16 KiB each.

Each subscriber now owns a separate waker slot. The publisher keeps weak slots,
deduplicates repeated polls, and prunes dead registrations when polling resumes.
Dropping a subscriber releases its task even if the value never changes.
Clones register independently; updates drain and wake each pending slot once.
Wakers are replaced/dropped outside registration mutexes. Both synchronous and
async-lock subscribers use the same lifetime handling. There is no new unsafe
code, runtime dependency, public API change or Bloat C ABI change.

Closure and registration now share the registration-list lock, acquired before
the subscriber-slot lock. A subscriber that read an open version before close
is rescheduled immediately if it registers after closure, without retaining its
task. Closing takes the pending registrations under the list lock and invokes
wake callbacks after unlocking. Replaced wakers are also dropped outside both
registration locks, so task cleanup cannot reenter either lock.

Four regressions fail on the published source and pass with the patch. Further
tests cover async-lock cancellation and bounded weak-registration metadata over
10,000 subscribe/drop cycles. The real encrypted Matrix process regression
also checks that dropping SDK timeline and receipt observers releases their
polling task wakers.

Two further deterministic regressions exercise the actual observable state:
close between the subscriber's version read and registration must schedule its
next poll, and close callbacks must be able to acquire both registration locks.
Both fail before the closure fix. Actual Tokio task tests additionally complete
and release 64 idle synchronous and 64 idle async-lock subscribers on publisher
drop. These complement the controlled state interleaving; they do not claim a
full Bloat isolate-teardown or native packaged-app reproduction of that race.

The unused Criterion benchmark target/`__bench` feature is omitted from this
private workspace manifest to avoid resolving a benchmark dependency tree.
`stream_assert` remains an upstream test-only dependency. Production features
and dependencies are unchanged.
