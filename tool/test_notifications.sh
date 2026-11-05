#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
bash tool/setup_matrix.sh
bash tool/build_notification_helper.sh
exec dart tool/notification_acceptance.dart
