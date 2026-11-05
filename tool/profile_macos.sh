#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
export FLUTTER_MACOS_ARM64_ONLY=true
export BLOAT_PROFILE_OUTPUT="$PWD/.tools/performance/$(date -u +%Y%m%dT%H%M%SZ)"
mkdir -p "$BLOAT_PROFILE_OUTPUT"
flutter --version --machine > "$BLOAT_PROFILE_OUTPUT/flutter.json"
cd apps/bloat
restore_profile_products() {
  local profile_status="$?"
  trap - EXIT
  flutter build macos --profile --target=lib/main.dart || profile_status="$?"
  flutter build macos --debug || profile_status="$?"
  exit "$profile_status"
}
trap restore_profile_products EXIT
flutter drive -d macos --profile \
  --driver=test_driver/performance.dart \
  --target=integration_test/performance_test.dart \
  --dart-define="BLOAT_PROFILE_SOAK_SECONDS=${BLOAT_PROFILE_SOAK_SECONDS:-60}" \
  --dart-define="BLOAT_PROFILE_IDLE_SECONDS=${BLOAT_PROFILE_IDLE_SECONDS:-30}"
