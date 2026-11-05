#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
bash tool/setup_oauth.sh
exec dart test tool/test_delegated_auth.dart "$@"
