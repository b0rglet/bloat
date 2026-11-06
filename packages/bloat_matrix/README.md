# bloat_matrix

Private package around the Matrix Rust SDK, pinned in
[Cargo.toml](rust/Cargo.toml) and [Cargo.lock](rust/Cargo.lock).
The package owns its Rust crate,
package-level Dart values, session/verification/browser wrappers and native asset
build hook. Consumers import `package:bloat_matrix/bloat_matrix.dart`.
The production transport is a manually maintained C ABI with VM ports, direct
Future completion and bounded cancellable streams. No FRB runtime or generator
is needed.

The package is usable from Flutter and Dart. Bloat supplies protected storage
paths and secrets from OS credential storage; the package does not select a
Keychain namespace, save credentials, or implement notification presentation.
Call `MatrixSdk.initialize()` before using the core. Login and restoration also
initialize it. Stop a session with `shutdown()` or `logout()` before releasing its
binding handle with `dispose()`; stop stream owners before awaiting cancellation.
Explicit disposal also cancels outstanding native jobs.

The source-only native hook uses dnix's pinned Nix library, exact toolchains and
SHA-256 verification. A missing hash fails instead of downloading a release or
falling back to an unverified build. See
[build policy and ABI ownership](../../docs/native-ffi.md).

From the repository root:

```sh
bash tool/check.sh
bash tool/benchmark_transports.sh --verify-only
bash tool/benchmark_transports.sh
```

The benchmark exercises the production manual transport. The earlier FRB/manual
prototype results remain historical data in
[benchmark documentation](../../docs/transport-benchmarks.md). Nothing is
published to Pub or GitHub.
