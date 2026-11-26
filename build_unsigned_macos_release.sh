#!/usr/bin/env bash
set -euo pipefail

if [[ "$(uname -s)" != Darwin ]]; then
  echo 'This build requires macOS.' >&2
  exit 1
fi
cd "$(dirname "$0")"
pins=packages/bloat_matrix/dnix.json
xcode_version=$(/usr/bin/plutil -extract toolchains.xcode raw -o - "$pins")
xcode_build=$(/usr/bin/plutil -extract toolchains.xcodeBuild raw -o - "$pins")
expected=$(printf 'Xcode %s\nBuild version %s' "$xcode_version" "$xcode_build")

selected=
for candidate in "${DEVELOPER_DIR:-}" "$(/usr/bin/xcode-select -p 2>/dev/null || true)" /Applications/Xcode*.app/Contents/Developer; do
  [[ -d "$candidate" ]] || continue
  if actual=$(DEVELOPER_DIR="$candidate" /usr/bin/xcodebuild -version 2>/dev/null) && [[ "$actual" == "$expected" ]]; then
    selected=$candidate
    break
  fi
done
if [[ -z "$selected" ]]; then
  echo "Install Xcode $xcode_version ($xcode_build) in /Applications or set DEVELOPER_DIR to that installation." >&2
  exit 1
fi

echo "Building with Xcode $xcode_version ($xcode_build) at $selected"
export DEVELOPER_DIR="$selected" FLUTTER_MACOS_ARM64_ONLY=true
# Use ad-hoc signing even when the checkout has a local signing certificate.
export BLOAT_CODE_SIGN_IDENTITY=- FLUTTER_XCODE_BLOAT_LOCAL_SIGNING_IDENTITY=- FLUTTER_XCODE_CODE_SIGN_IDENTITY=-
export PATH="$PATH:/nix/var/nix/profiles/default/bin"
cd apps/bloat
if command -v fvm >/dev/null 2>&1; then
  fvm flutter build macos --release
else
  flutter build macos --release
fi
/usr/bin/codesign --verify --deep --strict build/macos/Build/Products/Release/Bloat.app
