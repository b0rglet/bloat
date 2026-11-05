#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
root="$PWD"
cd packages/bloat_matrix
# Native build hooks compile and verify the production source-built library.
dart build cli --target=benchmark/transport_benchmark.dart --output="$root/.tools/transport-benchmark" >&2
exec "$root/.tools/transport-benchmark/bundle/bin/transport_benchmark" "$@"
