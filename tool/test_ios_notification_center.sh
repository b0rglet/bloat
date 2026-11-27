#!/bin/bash
# Prove delivery and read withdrawal in a disposable simulator bundle, without APNs.
set -euo pipefail
device=${1:?Usage: tool/test_ios_notification_center.sh BOOTED_SIMULATOR_UDID}
root=$(cd "$(dirname "$0")/.." && pwd)
stage=$(mktemp -d "${TMPDIR:-/tmp}/bloat-ios-alerts.XXXXXX")
bundle=dev.slopbot.bloat.notification-fixture-$(uuidgen | tr '[:upper:]' '[:lower:]')
app="$stage/NotificationFixture.app"
installed=false
cleanup() {
  if [[ "$installed" == true ]]; then xcrun simctl uninstall "$device" "$bundle" >/dev/null || true; fi
  rm -rf "$stage"
}
trap cleanup EXIT
mkdir "$app"
sdk=$(xcrun --sdk iphonesimulator --show-sdk-path)
xcrun --sdk iphonesimulator swiftc -sdk "$sdk" -target "$(uname -m)-apple-ios16.0-simulator" \
  "$root/tool/ios_notification_center_fixture.swift" "$root/apps/bloat/ios/Runner/MobilePushAlerts.swift" \
  -o "$app/NotificationFixture"
cat > "$app/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>$bundle</string>
  <key>CFBundleExecutable</key><string>NotificationFixture</string>
  <key>CFBundleName</key><string>NotificationFixture</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>LSRequiresIPhoneOS</key><true/>
  <key>UIDeviceFamily</key><array><integer>1</integer><integer>2</integer></array>
  <key>UIApplicationSceneManifest</key><dict>
    <key>UIApplicationSupportsMultipleScenes</key><false/>
    <key>UISceneConfigurations</key><dict><key>UIWindowSceneSessionRoleApplication</key><array><dict>
      <key>UISceneConfigurationName</key><string>Default</string>
      <key>UISceneDelegateClassName</key><string>NotificationFixtureScene</string>
    </dict></array></dict>
  </dict>
</dict></plist>
PLIST
codesign --force --sign - "$app"
xcrun simctl install "$device" "$app"
installed=true
xcrun simctl launch "$device" "$bundle"
data=$(xcrun simctl get_app_container "$device" "$bundle" data)
for ((i = 0; i < 40; i++)); do
  if [[ -f "$data/Documents/result" ]]; then
    outcome=$(cat "$data/Documents/result")
    echo "Simulator notification withdrawal: $outcome"
    [[ "$outcome" == passed ]]
    exit
  fi
  sleep 1
done
echo "Simulator notification withdrawal timed out." >&2
exit 1
