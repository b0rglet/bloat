#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
bash tool/setup_matrix.sh
exec dart tool/profile_matrix_retention.dart
