#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
bash tool/setup_oauth.sh
exec dart tool/test_native_browser.dart "$@"
