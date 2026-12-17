# Documentation map

Start with the [architecture overview](architecture.md),
[repository overview](../README.md) and [development guide](development.md).
This map separates maintained instructions from design proposals and records of
earlier checks.

## Maintained guides

| Subject | Primary reference |
| --- | --- |
| Repository boundaries and working rules | [AGENTS.md](../AGENTS.md) |
| Components, account ownership, message flow and storage | [Architecture overview](architecture.md) |
| Setup, commands, local checks and app lifecycle | [Development](development.md) |
| Release builds, packaging, signing and output locations | [Building releases](releases.md) |
| Native builds, ownership and wire maintenance | [Native build and ABI](native-ffi.md) |
| iPhone, iPad and Duo development, builds and simulator tests | [iOS](ios.md) |
| Outstanding iOS features and device testing | [iOS TODO](ios-todo.md) |
| Android build flavours, notifications and emulator push test | [Android](android.md) |
| Windows builds, installation and native acceptance | [Windows x86_64 and ARM64](windows-support.md) |
| Linux services, protocol checks and remaining desktop acceptance | [Linux support](linux-support.md) |
| Public Matrix package usage | [bloat_matrix](../packages/bloat_matrix/README.md) |
| Reusable OS mechanics and notification identities | [desktop_services](../packages/desktop_services/README.md) |
| UI components and standalone showcase | [Glass](../packages/glass/README.md) |
| Attachment behavior | [Encrypted attachments](encrypted-attachments.md) |
| Profiling workflow | [Performance](performance.md) |
| Manual macOS notification acceptance | [Notification acceptance](macos-notification-acceptance.md) |

Use the subject's primary guide for its explanation and link to it from other
pages. Application notification/read policy belongs in the development guide;
the desktop plugin reference describes only reusable OS mechanics.

## Values maintained in source

Do not copy current version numbers, build hashes or complete wire field lists
into overview documents. Link to their definitions instead:

| Value | Definition |
| --- | --- |
| Flutter/Dart toolchain, constraints and resolved dependencies | [.fvmrc](../.fvmrc), [pubspec.yaml](../pubspec.yaml) and [pubspec.lock](../pubspec.lock) |
| Local Rust development toolchain | [root toolchain](../rust-toolchain.toml) and [crate toolchain](../packages/bloat_matrix/rust/rust-toolchain.toml) |
| Native toolchains and targets | [dnix.json](../packages/bloat_matrix/dnix.json) and [flake.lock](../packages/bloat_matrix/flake.lock) |
| Rust dependencies | [Cargo.toml](../packages/bloat_matrix/rust/Cargo.toml) and [Cargo.lock](../packages/bloat_matrix/rust/Cargo.lock) |
| Native reference artifact hashes | [dnix.lock](../packages/bloat_matrix/dnix.lock) |
| ABI version, operations and wire records | [Native guide's source map](native-ffi.md) |
| Vendored patch provenance and reconstruction | Per-crate `BLOAT-PATCH.md` files linked from the [native guide](native-ffi.md#private-sdk-timeline-coherence-fixes), plus [patch verifier](../tool/sdk_patches.dart) |

These files can intentionally contain different kinds of versions: the local
development toolchain and the pinned native artifact toolchain serve different
build paths. Follow the relevant guide rather than making their numbers match.

## Design and historical evidence

[Implementation plan](implementation-plan.md) retains product requirements,
architecture rationale, the original roadmap and dated execution decisions.
Its old “next” tasks and milestone statuses are not a current backlog.

[Linux multi-window status](linux-multi-window.md) explains why Linux Bloat has
one window and lists the Flutter checks required before adding Linux windows.

[Android support plan](android-plan.md) describes how to add an Android client
and records the decisions taken for it. Nothing in it is implemented yet.

[Voice, video and screen sharing plan](calls-plan.md) describes native
MatrixRTC calls over LiveKit with WebRTC built from source, the formats Bloat
shares with Element Call, and the milestones. Its status section records what
works on macOS and iOS and what has not been tested.

Dated performance/security reviews and [benchmark records](benchmarks/)
preserve what was observed for a particular revision, platform and fixture. A
passing record does not establish that every later revision passes. Old hashes,
counts, API versions and deferred work remain part of that evidence; current
instructions take precedence when rerunning work. The checkpoint archives
(`docs/history/`) and working review notes (`reviews-and-progress/`) were
removed from the tree on 2026-12-17. Read them from git history, for example
`git show 3978249:docs/history/native-ffi-checkpoints-20261106.md`.

The history was rewritten on 2026-12-17 to take local home-directory paths out
of old records and a personal name out of test data, which gave every commit
from 2026-11-06 on a new hash. The current docs and records cite the new hashes. Older file versions and the
removed notes still cite the old ones; [the commit map](commit-map.tsv) pairs
each old hash with its new one.

## Maintaining the docs

- Update the primary guide with the source change. Link to it instead of adding
  another present-tense description of the same behavior.
- Keep the public Dart API and Rust/Dart wire definitions authoritative. When an
  interface changes, update its paired implementations and checks together;
  editing prose does not make an incompatible interface compatible.
- Put measured results, commands, source revisions and coverage limits in a
  dated validation record. Link that record from the guide without copying its
  test totals or declaring it to be the latest permanent result.
- Label superseded plans and implementation checkpoints as historical. Preserve
  their evidence and distinguish it from instructions for current use.
- When moving text, preserve incoming heading anchors or update their callers,
  fix relative links, and check local file/anchor targets before committing.
