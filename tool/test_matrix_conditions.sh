#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
bash tool/setup_matrix.sh
exec dart test tool/test_matrix_conditions.dart "$@"
