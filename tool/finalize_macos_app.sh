#!/usr/bin/env bash
# Refresh a stale outer seal after Flutter's incremental framework embed.
# Nested signatures, entitlements and verified native assets stay intact.
set -euo pipefail
bloat_signed_app="${1:-${TARGET_BUILD_DIR:?}/${WRAPPER_NAME:?}}"
if [[ "${CODE_SIGNING_ALLOWED:-YES}" == NO ]]; then exit 0; fi
if /usr/bin/codesign --verify --deep --strict "$bloat_signed_app" 2>/dev/null; then exit 0; fi
for bloat_nested_framework in "$bloat_signed_app"/Contents/Frameworks/*.framework; do
  [[ -d "$bloat_nested_framework" ]] || continue
  /usr/bin/codesign --verify --deep --strict "$bloat_nested_framework"
done
bloat_signing_identity="${EXPANDED_CODE_SIGN_IDENTITY:--}"
bloat_timestamp=(--timestamp=none)
if [[ "$bloat_signing_identity" != - ]]; then bloat_timestamp=(--timestamp); fi
/usr/bin/codesign --force --sign "$bloat_signing_identity" \
  --preserve-metadata=identifier,entitlements,flags,runtime \
  "${bloat_timestamp[@]}" "$bloat_signed_app"
/usr/bin/codesign --verify --deep --strict "$bloat_signed_app"
