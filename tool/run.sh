#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."

if [[ "$(uname -s)" == Darwin && -d /Applications/Xcode.app/Contents/Developer ]]; then
  export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
  if [[ "$(uname -m)" == arm64 ]]; then
    export FLUTTER_MACOS_ARM64_ONLY="${FLUTTER_MACOS_ARM64_ONLY:-true}"
  fi
fi

# Xcode post-action failures are advisory. The supported macOS launcher builds
# and verifies explicitly before handing a prebuilt application to Flutter.
bloat_run_mode=debug
bloat_device=macos
bloat_build_arguments=()
bloat_arguments=("$@")
for ((bloat_index=0; bloat_index<${#bloat_arguments[@]}; bloat_index++)); do
  bloat_argument="${bloat_arguments[$bloat_index]}"
  case "$bloat_argument" in
    --use-application-binary|--use-application-binary=*)
      echo "Use the source-built, verified application selected by tool/run.sh." >&2; exit 2 ;;
    --release) bloat_run_mode=release ;;
    --profile) bloat_run_mode=profile ;;
    -d|--device-id) bloat_index=$((bloat_index+1)); bloat_device="${bloat_arguments[$bloat_index]}" ;;
    -d=*) bloat_device="${bloat_argument#*=}" ;;
    -d?*) bloat_device="${bloat_argument#-d}" ;;
    --device-id=*) bloat_device="${bloat_argument#*=}" ;;
    -t|--target|--dart-define|--dart-define-from-file|--flavor|--build-name|--build-number)
      bloat_build_arguments+=("$bloat_argument")
      bloat_index=$((bloat_index+1))
      bloat_build_arguments+=("${bloat_arguments[$bloat_index]}") ;;
    --target=*|--dart-define=*|--dart-define-from-file=*|--flavor=*|--build-name=*|--build-number=*)
      bloat_build_arguments+=("$bloat_argument") ;;
  esac
done
if [[ "$(uname -s)" == Darwin ]]; then
  bloat_device="$(printf '%s' "$bloat_device" | tr '[:upper:]' '[:lower:]')"
  # Flutter also accepts case-insensitive device-name prefixes. Require an
  # explicit macOS selection instead of letting an ambiguous selector skip it.
  case "$bloat_device" in
    all|''|m|ma|mac|maco)
      echo "Select one device; use -d macos for the source-built, verified macOS application." >&2
      exit 2 ;;
  esac
fi
if [[ "$(uname -s)" == Darwin && "$bloat_device" == macos ]]; then
  exec dart tool/desktop_build.dart "$bloat_run_mode" "${#bloat_build_arguments[@]}" \
    ${bloat_build_arguments[@]+"${bloat_build_arguments[@]}"} "$@"
fi
cd apps/bloat
exec flutter --suppress-analytics run "$@"
