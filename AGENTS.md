# Bloat working instructions

Work in this local checkout. Do not create issues or pull requests, post
comments, push code, or upload artifacts unless the user explicitly authorizes
that action. Authorized repository interactions must target
`github.com/b0rglet/bloat`, using the sole remote `origin` at
`git@github.com:b0rglet/bloat.git`. The default branch is `master`. Do not use
the project's earlier homes (the archived `git.cypherstack.com/slop9000/bloat`
and an older GitHub repository) or infer a destination from dependency links or
project metadata.

Use the implementation plan in `docs/implementation-plan.md` as guidance.
Keep the Flutter UI separate from Matrix SDK objects and raw protocol events.
Preserve SDK ownership of crypto, sync state, and the durable send queue.
The default chat layout is compact IRC style: timestamps and a right-aligned,
resizable username column to the left of message bodies. Preserve macOS
trackpad input and platform scrolling behavior; do not add wheel-delta
multipliers or a second layer of scroll animation.
Keep credentials and local store secrets in OS credential storage; never log
them, commit them, or use a plaintext fallback.

Use local checks: `flutter analyze`, `flutter test`, and Rust formatting,
Clippy, and tests through `packages/bloat_matrix/rust/Cargo.toml`. The macOS build may need
`DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer` on this machine.
Native assets are source-built with the pinned dnix Nix flake and checked against
`packages/bloat_matrix/dnix.lock`. Never add a prebuilt download or a fallback
that skips hash verification. See `docs/native-ffi.md` for rebuilding the lock.

This is a Pub workspace: the desktop app lives in `apps/bloat`; the private
Matrix package, Rust crate, bindings, and native build hook live in
`packages/bloat_matrix`. Keep app-specific Keychain policy, notifications,
and UI state in the app. Only the package may import its private FFI bindings.
Reusable OS mechanics live in the private `packages/desktop_services` plugin.
Keep notification preferences, Matrix push/read policy and account decisions in
Bloat; pass opaque scopes/targets/markers through the plugin's typed API.
Select implemented Windows and Linux services with ordinary platform checks.
Linux Bloat has one window; do not add Linux secondary windows without first
following `docs/linux-multi-window.md` (Flutter's Linux embedder crashed when
destroying them).
Record native runtime validation separately; do not add temporary readiness
flags. Unsupported services must fail explicitly until their native
implementations pass tests.
The production transport is a manual C ABI. Keep its Rust/Dart wire schemas
in sync, preserve VM-owned reply buffers and bounded streams, and validate
cancellation, isolate teardown and real Matrix operations after ABI changes.

The user has approved adopting `packages/glass` in Bloat. Keep Glass independent
of Matrix and app policy, and retain its standalone showcase. Use glass for
chrome and controls; keep message content on solid surfaces and avoid per-row
blur or extra scrolling animations.

Use Cupertino icons and Cupertino/Glass/widgets APIs for Bloat and Glass UI.
Do not import `package:flutter/material.dart` or use Material icons in these
packages; keep forms, menus, selection, dialogs and busy states consistent with
this native desktop design. Retain the independent Glass showcase.
