#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
exec dart tool/setup_tuwunel.dart "$@"
