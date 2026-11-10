#!/usr/bin/env bash
# Refresh a stale outer seal after Flutter's incremental framework embed.
# Nested signatures, entitlements and verified native assets stay intact.
set -euo pipefail
bloat_signed_app="${1:-${TARGET_BUILD_DIR:?}/${WRAPPER_NAME:?}}"
if [[ "${CODE_SIGNING_ALLOWED:-YES}" == NO ]]; then exit 0; fi
bloat_signing_identity="${BLOAT_CODE_SIGN_IDENTITY:-${EXPANDED_CODE_SIGN_IDENTITY:-}}"
if [[ -z "${BLOAT_CODE_SIGN_IDENTITY:-}" && "${BLOAT_LOCAL_SIGNING_IDENTITY:-}" =~ ^[0-9A-Fa-f]{40}$ ]]; then
  bloat_signing_identity="$BLOAT_LOCAL_SIGNING_IDENTITY"
fi
bloat_signing_metadata="$(/usr/bin/codesign --display --verbose=4 "$bloat_signed_app" 2>&1)"
bloat_existing_signer=-
if [[ "$bloat_signing_metadata" != *Signature=adhoc* ]]; then
  # Reading the embedded public certificate does not access the private key.
  # Preserve its signer when called outside Xcode, never silently downgrade.
  bloat_certificate_dir="$(/usr/bin/mktemp -d "${TMPDIR:-/tmp}/bloat-signing.XXXXXX")"
  trap '/bin/rm -rf "$bloat_certificate_dir"' EXIT
  /usr/bin/codesign --display --extract-certificates="$bloat_certificate_dir/cert" "$bloat_signed_app"
  bloat_existing_signer="$(/usr/bin/shasum -a 1 "$bloat_certificate_dir/cert0" | /usr/bin/cut -d ' ' -f 1 | /usr/bin/tr '[:lower:]' '[:upper:]')"
  if [[ "$bloat_signing_identity" == - ]]; then
    echo 'Refusing to replace a certificate signature with ad-hoc signing.' >&2
    exit 1
  fi
  bloat_signing_identity="${bloat_signing_identity:-$bloat_existing_signer}"
fi
bloat_signing_identity="${bloat_signing_identity:--}"
bloat_local_requirements=()
if [[ "$bloat_signing_identity" =~ ^[0-9A-Fa-f]{40}$ &&
      ( "${BLOAT_CODE_SIGN_IDENTITY:-}" =~ ^[0-9A-Fa-f]{40}$ || "${BLOAT_LOCAL_SIGNING_IDENTITY:-}" =~ ^[0-9A-Fa-f]{40}$ ) ]]; then
  bloat_identifier="$(/usr/bin/plutil -extract CFBundleIdentifier raw "$bloat_signed_app/Contents/Info.plist")"
  if [[ "$bloat_identifier" != dev.slopbot.bloat ]]; then
    echo 'The configured local identity is reserved for the normal Bloat application.' >&2
    exit 1
  fi
  bloat_local_requirements=(--requirements "=designated => identifier \"$bloat_identifier\" and certificate leaf = H\"$bloat_signing_identity\"")
fi
if [[ ${#bloat_local_requirements[@]} -eq 0 ]] &&
   /usr/bin/codesign --verify --deep --strict "$bloat_signed_app" 2>/dev/null; then exit 0; fi
for bloat_nested_framework in "$bloat_signed_app"/Contents/Frameworks/*.framework; do
  [[ -d "$bloat_nested_framework" ]] || continue
  /usr/bin/codesign --verify --deep --strict "$bloat_nested_framework"
done
bloat_timestamp=(--timestamp=none)
bloat_preserved_metadata=identifier,entitlements,flags,runtime
if [[ "$bloat_existing_signer" != - && ${#bloat_local_requirements[@]} -eq 0 ]]; then
  bloat_preserved_metadata+=,requirements
fi
if [[ "$bloat_signing_identity" != - && ${#bloat_local_requirements[@]} -eq 0 &&
      "$bloat_signing_metadata" != *'TeamIdentifier=not set'* ]]; then bloat_timestamp=(--timestamp); fi
/usr/bin/codesign --force --sign "$bloat_signing_identity" \
  --preserve-metadata="$bloat_preserved_metadata" \
  "${bloat_timestamp[@]}" ${bloat_local_requirements[@]+"${bloat_local_requirements[@]}"} "$bloat_signed_app"
/usr/bin/codesign --verify --deep --strict "$bloat_signed_app"
