#!/usr/bin/env bash
set -euo pipefail
if [[ "$#" -gt 1 || ( "$#" -eq 1 && "${1:-}" != --headless ) ]]; then
  echo 'Usage: bash tool/check.sh [--headless]' >&2
  exit 2
fi
bloat_headless="${1:-}"
cd "$(dirname "$0")/.."
export PATH="$PWD/.fvm/flutter_sdk/bin:$PATH"
if [[ "$(uname -s)" == Darwin && -d /Applications/Xcode.app/Contents/Developer ]]; then
  export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
fi
dart analyze
(cd apps/bloat && flutter test)
(cd packages/bloat_matrix && dart test && dart tool/test_wire_interop.dart)
(cd packages/desktop_services && flutter test)
(cd packages/duo_ui && flutter test)
dart tool/test_windows_native.dart
if [[ "$(uname -s)" == Darwin || "$(uname -s)" == Linux ]]; then
  dart tool/test_linux_native.dart --nix
fi
if [[ "$(uname -s)" == Darwin ]]; then
  if [[ "$bloat_headless" == --headless ]]; then
    bash tool/test_desktop_native.sh --headless
  else
    bash tool/test_desktop_native.sh
  fi
fi
(cd packages/glass && flutter test)
(cd packages/glass/example && flutter test)
cargo fmt --manifest-path packages/bloat_matrix/rust/Cargo.toml -- --check
cargo clippy --manifest-path packages/bloat_matrix/rust/Cargo.toml --locked --all-targets -- -D warnings
cargo test --manifest-path packages/bloat_matrix/rust/Cargo.toml --locked

# Private SDK cancellation patch: compile the production library under Clippy
# and run its upstream/common regressions with the same workspace lock.
cargo clippy --manifest-path packages/bloat_matrix/rust/Cargo.toml --locked -p matrix-sdk-common --lib -- -D warnings
cargo test --manifest-path packages/bloat_matrix/rust/Cargo.toml --locked -p matrix-sdk-common --lib

# SDK observer cancellation must release the polling task even when the
# publisher stays idle for the lifetime of a cached room.
cargo clippy --manifest-path packages/bloat_matrix/rust/Cargo.toml --locked -p eyeball --lib --features async-lock,tracing -- -D warnings
cargo test --manifest-path packages/bloat_matrix/rust/Cargo.toml --locked -p eyeball --features async-lock,tracing

# Private SDK projection fixes: use the upstream test workspace without adding
# its fixture dependencies to Bloat's runtime graph or native source inputs.
export CARGO_TARGET_DIR="$PWD/.tools/sdk-tests-target"
cargo test --manifest-path packages/bloat_matrix/rust/vendor/ruma-common/Cargo.toml --locked --lib
cargo clippy --manifest-path packages/bloat_matrix/rust/vendor/matrix-sdk-search/Cargo.toml --locked --lib -- -D warnings
cargo test --manifest-path packages/bloat_matrix/rust/vendor/matrix-sdk-search/Cargo.toml --locked --lib
cargo clippy --manifest-path packages/bloat_matrix/rust/vendor/matrix-sdk-sqlite/Cargo.toml --locked --features bundled,crypto-store --lib -- -D warnings
# Cargo exits successfully even when a filter selects zero tests.
cargo_filtered() {
  local output
  output=$(mktemp)
  if cargo test "$@" | tee "$output" && grep -Eq 'test result: ok\. [1-9][0-9]* passed' "$output"; then
    rm -f "$output"
    return 0
  fi
  rm -f "$output"
  echo "Filtered Cargo suite failed or selected no passing tests: ${!#}" >&2
  return 1
}
cargo_filtered --manifest-path packages/bloat_matrix/rust/vendor/matrix-sdk-sqlite/Cargo.toml --locked --features bundled,crypto-store --lib media_store
cargo_filtered --manifest-path packages/bloat_matrix/rust/vendor/matrix-sdk-sqlite/Cargo.toml --locked --features bundled,crypto-store --lib chunked_media
cargo_filtered --manifest-path packages/bloat_matrix/rust/vendor/matrix-sdk-sqlite/Cargo.toml --locked --features bundled,crypto-store --lib local_context
# Every search module test, including the local_search_* tests in
# search::generation_tests and search::merge_policy::tests.
cargo_filtered --manifest-path packages/bloat_matrix/rust/vendor/matrix-sdk-sqlite/Cargo.toml --locked --features bundled,crypto-store --lib event_cache_store::search
cargo_filtered --manifest-path packages/bloat_matrix/rust/vendor/matrix-sdk-sqlite/Cargo.toml --locked --features bundled,crypto-store --lib event_cache_store::receipt_projection
cargo_filtered --manifest-path packages/bloat_matrix/rust/vendor/matrix-sdk-sqlite/Cargo.toml --locked --features bundled,crypto-store --lib event_cache_store::kept_redactions
cargo clippy --manifest-path packages/bloat_matrix/rust/vendor/matrix-sdk/Cargo.toml --locked --no-default-features --features e2e-encryption,sqlite,bundled-sqlite,rustls-aws-lc-rs --lib -- -D warnings
cargo_filtered --manifest-path packages/bloat_matrix/rust/vendor/matrix-sdk/Cargo.toml --locked --no-default-features --features e2e-encryption,sqlite,bundled-sqlite,rustls-aws-lc-rs --lib event_cache
cargo_filtered --manifest-path packages/bloat_matrix/rust/vendor/matrix-sdk/Cargo.toml --locked --no-default-features --features e2e-encryption,sqlite,bundled-sqlite,rustls-aws-lc-rs --lib send_queue::tests::test_bloat_
cargo_filtered --manifest-path packages/bloat_matrix/rust/vendor/matrix-sdk/Cargo.toml --locked --no-default-features --features e2e-encryption,sqlite,bundled-sqlite,rustls-aws-lc-rs --lib notification_settings
cargo_filtered --manifest-path packages/bloat_matrix/rust/vendor/matrix-sdk/Cargo.toml --locked --no-default-features --features e2e-encryption,sqlite,bundled-sqlite,rustls-aws-lc-rs --lib media::chunked
cargo_filtered --manifest-path packages/bloat_matrix/rust/vendor/matrix-sdk/Cargo.toml --locked --no-default-features --features e2e-encryption,sqlite,bundled-sqlite,rustls-aws-lc-rs --lib streamed_queue_survives_restart_gc_then_uploads_exact_bytes
cargo clippy --manifest-path packages/bloat_matrix/rust/vendor/matrix-sdk-ui/Cargo.toml --locked --features matrix-sdk/sqlite,matrix-sdk/bundled-sqlite --lib -- -D warnings
cargo test --manifest-path packages/bloat_matrix/rust/vendor/matrix-sdk-ui/Cargo.toml --locked --features matrix-sdk/bundled-sqlite --lib
dart tool/sdk_patches.dart
dart tool/native_licenses.dart
bash tool/check_tools.sh
