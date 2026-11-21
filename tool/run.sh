#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
export PATH="$PWD/.fvm/flutter_sdk/bin:$PATH"

if [[ "$(uname -s)" == Darwin ]]; then
  if [[ -d /Applications/Xcode.app/Contents/Developer ]]; then
    export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
    if [[ "$(uname -m)" == arm64 ]]; then
      export FLUTTER_MACOS_ARM64_ONLY="${FLUTTER_MACOS_ARM64_ONLY:-true}"
    fi
  fi
  # Parse once for both prebuild and device routing. Xcode post-action failures
  # are advisory, so the macOS path explicitly verifies its prebuilt app.
  exec dart tool/desktop_build.dart "$@"
fi
for bloat_argument in "$@"; do
  case "$bloat_argument" in
    --use-application-binary|--use-application-binary=*)
      echo "Use the source-built, verified application selected by tool/run.sh." >&2
      exit 2 ;;
  esac
done
cd apps/bloat
exec flutter --suppress-analytics run "$@"
