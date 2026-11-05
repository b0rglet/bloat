#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
notification_helper_root="$PWD/.tools/notification-automation"
notification_bundle="$notification_helper_root/Bloat Notification Automation.app"
notification_binary="$notification_bundle/Contents/MacOS/BloatNotificationAutomation"
notification_digest="$(shasum -a 256 tool/notification_automation.swift | awk '{print $1}')"
# Preserve an already approved helper's code signature when source is unchanged.
if [[ -f "$notification_binary" && -f "$notification_helper_root/source.sha256" && "$(cat "$notification_helper_root/source.sha256")" == "$notification_digest" ]]; then
  exit 0
fi
mkdir -p "$notification_bundle/Contents/MacOS"
cat > "$notification_bundle/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>BloatNotificationAutomation</string>
<key>CFBundleIdentifier</key><string>dev.slopbot.bloat.notification-automation</string>
<key>CFBundleName</key><string>Bloat Notification Automation</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleVersion</key><string>1</string>
<key>NSHighResolutionCapable</key><true/>
</dict></plist>
PLIST
xcrun swiftc tool/notification_automation.swift -o "$notification_binary"
codesign --force --sign - "$notification_bundle"
printf '%s\n' "$notification_digest" > "$notification_helper_root/source.sha256"
