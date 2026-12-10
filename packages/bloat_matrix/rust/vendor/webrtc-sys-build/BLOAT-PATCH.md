# Source-built WebRTC only

Base: the published `webrtc-sys-build` **0.3.22** crate, crates.io archive
SHA-256 `9f7b1ca1aca42ba883ca4f6afadf6ce77f9692b25ac72510e5ead654ef2a0ebb`.
Original package metadata, `Cargo.toml.orig` and source are preserved. The
crate is Apache-2.0 (its package metadata; the archive ships no licence file);
modified files keep that licence. No upstream repository interaction, issue or
publication was performed.

`webrtc-sys` compiles LiveKit's C++ bindings against a WebRTC build that this
crate locates. Upstream downloads a prebuilt WebRTC from GitHub unless
`LK_CUSTOM_WEBRTC` names a directory. Bloat never uses a prebuilt native
library, so this copy has no download path:

- `webrtc_dir()` returns the directory named by `LK_CUSTOM_WEBRTC_<TARGET>`
  (the Rust target, upper case with `_` for `-`, for example
  `LK_CUSTOM_WEBRTC_AARCH64_APPLE_DARWIN`), else `LK_CUSTOM_WEBRTC`, else the
  target's line in `webrtc-libraries.toml` at the root of the workspace that
  vendors this crate (`../../` from its manifest, the same place in a local
  checkout and in dnix's copy of the workspace). It fails the build when none
  is given or the directory is missing. The variables and the record trigger a
  rebuild when they change.
- `download_webrtc()` only succeeds when that directory exists, and otherwise
  fails with an error saying prebuilt downloads are disabled. The prebuilt
  directory and download URL helpers are removed.
- `target_os()` treats a target with Rust's `sim` ABI as an iOS simulator,
  not only one whose name ends in `-sim`, so `x86_64-apple-ios` compiles
  against the simulator SDK as its WebRTC build does.
- The download-only dependencies (`reqwest`, `zip`, `scratch`, `fs2`) are
  removed from `Cargo.toml`, so no HTTP client is compiled into build scripts.

Bloat builds the library from hash-pinned sources (see
`packages/bloat_matrix/webrtc` and `docs/calls-plan.md`). There is no Bloat C
ABI change.
