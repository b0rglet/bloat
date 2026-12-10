#!/usr/bin/env bash
set -euo pipefail
if [[ "$#" -gt 1 || ( "$#" -eq 1 && "${1:-}" != --headless ) ]]; then
  echo 'Usage: bash tool/test_desktop_native.sh [--headless]' >&2
  exit 2
fi

bloat_native_headless="${1:-}"
cd "$(dirname "$0")/.."
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
mkdir -p .tools/desktop-services
xcrun swiftc -parse-as-library tool/quit_probe_deadline.swift tool/test_quit_probe_deadline.swift \
  -o .tools/desktop-services/test-quit-probe-deadline
.tools/desktop-services/test-quit-probe-deadline
xcrun swiftc packages/desktop_services/macos/desktop_services/Sources/desktop_services/DesktopStorage.swift \
  packages/desktop_services/test/native_storage.swift -o .tools/desktop-services/test-storage
.tools/desktop-services/test-storage

xcrun swiftc packages/desktop_services/macos/desktop_services/Sources/desktop_services/NotificationGate.swift \
  packages/desktop_services/test/native_gate.swift -o .tools/desktop-services/test-gate
.tools/desktop-services/test-gate

xcrun swiftc packages/desktop_services/macos/desktop_services/Sources/desktop_services/DesktopDropGate.swift \
  packages/desktop_services/test/native_drop_gate.swift -o .tools/desktop-services/test-drop-gate
.tools/desktop-services/test-drop-gate

xcrun swiftc packages/desktop_services/macos/desktop_services/Sources/desktop_services/DesktopCredentialsView.swift \
  packages/desktop_services/test/native_credentials.swift -o .tools/desktop-services/test-credentials
# Prohibited activation and hidden synthetic controls; no AutoFill/vault access.
.tools/desktop-services/test-credentials

xcrun swiftc packages/desktop_services/macos/desktop_services/Sources/desktop_services/DesktopMediaView.swift \
  packages/desktop_services/test/native_media.swift -o .tools/desktop-services/test-media
# Generated silence/video only; prohibited activation, hidden view and muted playback.
.tools/desktop-services/test-media

xcrun swiftc packages/desktop_services/macos/desktop_services/Sources/desktop_services/DesktopVideoFrames.swift \
  packages/desktop_services/test/native_video.swift -o .tools/desktop-services/test-video
# Synthetic pixel buffers pushed through the sink block as the Rust core does.
.tools/desktop-services/test-video

xcrun swiftc packages/desktop_services/macos/desktop_services/Sources/desktop_services/DesktopClipboardImage.swift \
  packages/desktop_services/macos/desktop_services/Sources/desktop_services/DesktopFileTransfer.swift \
  packages/desktop_services/test/native_files.swift -o .tools/desktop-services/test-files
.tools/desktop-services/test-files

xcrun swiftc packages/desktop_services/macos/desktop_services/Sources/desktop_services/DesktopWindowMaterial.swift \
  packages/desktop_services/test/native_window_material.swift -o .tools/desktop-services/test-window-material
.tools/desktop-services/test-window-material

xcrun swiftc packages/desktop_services/macos/desktop_services/Sources/desktop_services/DesktopSpelling.swift \
  packages/desktop_services/test/native_spelling.swift -o .tools/desktop-services/test-spelling
# The system spell checker; per-document ignores only, never the user's dictionary.
.tools/desktop-services/test-spelling

xcrun swiftc packages/desktop_services/macos/desktop_services/Sources/desktop_services/DesktopTimeZones.swift \
  packages/desktop_services/test/native_time_zones.swift -o .tools/desktop-services/test-time-zones
# The system's time-zone rules; no settings change. A fixed offset in TZ
# names no IANA zone.
.tools/desktop-services/test-time-zones
TZ=UTC+3 .tools/desktop-services/test-time-zones

xcrun swiftc packages/desktop_services/macos/desktop_services/Sources/desktop_services/DesktopContentHost.swift \
  packages/desktop_services/test/native_content_host.swift -o .tools/desktop-services/test-content-host
if [[ "$bloat_native_headless" == --headless ]]; then
  echo 'Nested AppKit host regression compiled; runtime skipped (--headless).'
else
  .tools/desktop-services/test-content-host
fi

# Uses prohibited activation and offscreen windows, including in headless checks.
dart tool/test_quit_windows.dart
dart tool/test_quit_deadline.dart
dart tool/test_app_process_owner.dart
dart tool/test_app_menus.dart
