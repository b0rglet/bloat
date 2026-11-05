#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
bash tool/setup_matrix.sh
exec dart "$PWD/tool/matrix_server.dart" "$@"
