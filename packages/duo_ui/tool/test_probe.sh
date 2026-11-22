#!/usr/bin/env bash
set -euo pipefail

# The Mac Catalyst UIKit can run the 27.1+ observer on a Mac without a Duo.
cd "$(dirname "$0")/.."
sdk=$(xcrun --sdk macosx --show-sdk-path)
support="$sdk/System/iOSSupport"
src=ios/duo_ui/Sources/duo_ui
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
xcrun --sdk macosx clang -target "$(uname -m)-apple-ios27.1-macabi" \
  -isysroot "$sdk" -iframework "$support/System/Library/Frameworks" \
  -isystem "$support/usr/include" -F"$support/System/Library/Frameworks" \
  -fobjc-arc -Wall -Werror -I"$src" -framework UIKit -framework Foundation \
  -framework CoreGraphics "$src/DuoLayoutProbe.m" test/native/probe_test.m -o "$scratch/test"
"$scratch/test"
