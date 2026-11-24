#!/usr/bin/env bash
set -euo pipefail

if [[ $# -lt 1 ]]; then
  echo 'Usage: test_ios.sh DEVICE_ID [flutter test options]' >&2
  exit 2
fi
device=$1
shift
package_dir=$(cd "$(dirname "$0")/.." && pwd)
flutter_bin=${FLUTTER_BIN:-"$package_dir/../../.fvm/flutter_sdk/bin/flutter"}
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT

"$flutter_bin" create --platforms=ios --no-pub --org dev.bloat.test \
  --project-name duo_ui_host "$scratch/host"
ln -s "$package_dir" "$scratch/duo_ui"
cd "$scratch/host"
cat > pubspec.yaml <<'YAML'
name: duo_ui_host
version: 0.1.0+1
publish_to: none
environment:
  sdk: ^3.14.0
dependencies:
  flutter:
    sdk: flutter
  duo_ui:
    path: ../duo_ui
dev_dependencies:
  flutter_test:
    sdk: flutter
  integration_test:
    sdk: flutter
YAML
mkdir -p integration_test
cp "$package_dir/integration_test/layout_test.dart" integration_test/
"$flutter_bin" pub get
"$flutter_bin" test --no-pub -d "$device" "$@" integration_test/layout_test.dart
