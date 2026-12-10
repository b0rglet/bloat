#!/usr/bin/env bash
# Builds LiveKit's WebRTC for one or more Apple targets with the pinned Xcode,
# from the hash-pinned, patched source tree in the Nix store, and adds each
# result to the store as a content-addressed path:
#
#   nix develop .#webrtc-apple --command webrtc-apple-build <target>...
#
# Each target becomes /nix/store/<hash>-livekit-webrtc-<target> holding
# lib/libwebrtc.a, include/, webrtc.ninja, desktop_capture.ninja, args.gn and
# LICENSE.md, the layout webrtc-sys reads. The path depends only on the bytes,
# so rust/webrtc-libraries.toml names the expected path per target and a
# different build can never stand in for it. Nothing in the result names the
# work directory, so a clean rebuild anywhere gives the same path.
# tool/webrtc_apple.dart compares, records and roots the results.
set -euo pipefail

# Like dnix's apple-rust.sh: nothing from the caller's shell reaches the build
# except Xcode's tools and the shell's own store paths.
if [ -z "${WEBRTC_ISOLATED:-}" ]; then
  store_path=""
  while IFS= read -r -d : entry; do
    case "$entry" in /nix/store/*) store_path="$store_path:$entry" ;; esac
  done <<< "$PATH:"
  keep=(
    HOME="$HOME" PATH="/usr/bin:/bin:/usr/sbin:/sbin$store_path:/nix/var/nix/profiles/default/bin" TMPDIR="${TMPDIR:-/tmp}"
    WEBRTC_SOURCE="${WEBRTC_SOURCE:?run inside the webrtc-apple shell}"
    WEBRTC_SETTINGS="${WEBRTC_SETTINGS:?run inside the webrtc-apple shell}"
    NIX_CONFIG="${NIX_CONFIG:-}"
  )
  if [ -n "${DEVELOPER_DIR:-}" ]; then keep+=(DEVELOPER_DIR="$DEVELOPER_DIR"); fi
  if [ -n "${WEBRTC_JOBS:-}" ]; then keep+=(WEBRTC_JOBS="$WEBRTC_JOBS"); fi
  if [ -n "${WEBRTC_WORK:-}" ]; then keep+=(WEBRTC_WORK="$WEBRTC_WORK"); fi
  exec env -i WEBRTC_ISOLATED=1 "${keep[@]}" bash "${BASH_SOURCE[0]}" "$@"
fi

[ $# -gt 0 ] || { echo "usage: webrtc-apple-build <apple-target>..." >&2; exit 2; }
settings=$WEBRTC_SETTINGS

# The pinned Xcode, chosen as dnix chooses it for the Rust library.
expected_xcode=$(jq -r .toolchains.xcode "$settings")
expected_build=$(jq -r '.toolchains.xcodeBuild // ""' "$settings")
export DEVELOPER_DIR=${DEVELOPER_DIR:-$(xcode-select -p)}
xcode_matches() {
  local version build
  version=$(DEVELOPER_DIR=$1 xcodebuild -version 2>/dev/null | awk 'NR == 1 { print $2 }')
  build=$(DEVELOPER_DIR=$1 xcodebuild -version 2>/dev/null | awk 'NR == 2 { print $3 }')
  [ "$version" = "$expected_xcode" ] && { [ -z "$expected_build" ] || [ "$build" = "$expected_build" ]; }
}
if ! xcode_matches "$DEVELOPER_DIR"; then
  for candidate in /Applications/Xcode*.app; do
    [ -d "$candidate" ] || continue
    if xcode_matches "$candidate/Contents/Developer"; then
      export DEVELOPER_DIR=$candidate/Contents/Developer
      break
    fi
  done
fi
xcode_matches "$DEVELOPER_DIR" || {
  echo "Xcode $expected_xcode ($expected_build) is required for WebRTC." >&2
  exit 1
}
xcode_bin=$DEVELOPER_DIR/Toolchains/XcodeDefault.xctoolchain/usr/bin
echo "webrtc: building with Xcode $expected_xcode ($expected_build) at $DEVELOPER_DIR" >&2

macos_floor="$(jq -r .floors.macos "$settings").0"
ios_floor="$(jq -r .floors.ios "$settings").0"
jobs=${WEBRTC_JOBS:-$(sysctl -n hw.ncpu)}

# Deterministic archives and objects: no timestamps, sorted members.
export ZERO_AR_DATE=1 SOURCE_DATE_EPOCH=0

# WEBRTC_WORK keeps a work directory across attempts, for development only:
# a copied tree is reused, so results there are not clean builds.
if [ -n "${WEBRTC_WORK:-}" ]; then
  mkdir -p "$WEBRTC_WORK"
  work=$(cd "$WEBRTC_WORK" && pwd -P)
else
  work=$(cd "$(mktemp -d)" && pwd -P)
  trap 'chmod -R u+w "$work" 2>/dev/null; rm -rf "$work"' EXIT
fi

# Chromium's Apple toolchain runs everything from clang_base_path/bin: the
# shell's pinned LLVM (Chromium passes flags Apple's clang lacks). Its
# lib/clang/<version> holds that clang's headers and Xcode's compiler-rt,
# which host tools link and nixpkgs does not build for Apple.
# The shell's pinned tool, never a same-named one in /usr/bin.
store_tool() {
  local dir
  while IFS= read -r -d : dir; do
    case "$dir" in /nix/store/*) [ -x "$dir/$1" ] && { echo "$dir/$1"; return; } ;; esac
  done <<< "$PATH:"
  echo "webrtc: $1 is missing from the shell" >&2
  exit 1
}
toolchain=$work/toolchain
rm -rf "$toolchain"
mkdir -p "$toolchain/bin"
for tool in clang clang++ llvm-ar llvm-nm llvm-otool llvm-strip llvm-install-name-tool; do
  ln -s "$(store_tool "$tool")" "$toolchain/bin/$tool"
done
resource=$("$toolchain/bin/clang" -print-resource-dir)
clang_version=$(basename "$resource")
mkdir -p "$toolchain/lib/clang/$clang_version/lib"
ln -s "$resource/include" "$toolchain/lib/clang/$clang_version/include"
ln -s "$("$xcode_bin/clang" -print-resource-dir)/lib/darwin" "$toolchain/lib/clang/$clang_version/lib/darwin"

for target in "$@"; do
  common=(
    is_debug=false
    symbol_level=0
    enable_dsyms=false
    enable_stripping=true
    is_component_build=false
    treat_warnings_as_errors=false
    use_dummy_lastchange=true
    rtc_enable_protobuf=false
    rtc_include_tests=false
    rtc_build_examples=false
    rtc_build_tools=false
    rtc_enable_symbol_export=true
    rtc_enable_objc_symbol_export=false
    rtc_include_dav1d_in_internal_decoder_factory=true
    # No software H.264 (OpenH264/FFmpeg): Apple's VideoToolbox provides
    # H.264 and HEVC through the OS. H.265 here is packetization only.
    rtc_use_h264=false
    rtc_use_h265=true
    use_custom_libcxx=false
    use_clang_modules=false
    clang_use_chrome_plugins=false
    use_rtti=true
    use_lld=false
    "clang_base_path=\"$toolchain\""
    "clang_version=\"$clang_version\""
  )
  case "$target" in
    aarch64-apple-darwin | x86_64-apple-darwin)
      cpu=arm64; [ "$target" = x86_64-apple-darwin ] && cpu=x64
      args=("${common[@]}" target_os=\"mac\" "target_cpu=\"$cpu\""
        "mac_deployment_target=\"$macos_floor\"" "mac_min_system_version=\"$macos_floor\""
        rtc_libvpx_build_vp9=true enable_libaom=true rtc_include_internal_audio_device=true)
      ninja_targets=(:default api/audio_codecs:builtin_audio_decoder_factory
        api/task_queue:default_task_queue_factory sdk:native_api sdk:default_codec_factory_objc
        pc:peer_connection sdk:videocapture_objc sdk:mac_framework_objc desktop_capture_objc
        modules/audio_device:audio_device)
      ;;
    aarch64-apple-ios | aarch64-apple-ios-sim | x86_64-apple-ios)
      cpu=arm64; [ "$target" = x86_64-apple-ios ] && cpu=x64
      environment=simulator; [ "$target" = aarch64-apple-ios ] && environment=device
      args=("${common[@]}" target_os=\"ios\" "target_cpu=\"$cpu\""
        "target_environment=\"$environment\"" "ios_deployment_target=\"$ios_floor\""
        ios_enable_code_signing=false rtc_libvpx_build_vp9=true enable_libaom=true)
      ninja_targets=(:default api/audio_codecs:builtin_audio_decoder_factory
        api/task_queue:default_task_queue_factory sdk:native_api sdk:default_codec_factory_objc
        pc:peer_connection sdk:videocapture_objc sdk:framework_objc)
      ;;
    *)
      echo "webrtc: $target is not an Apple target" >&2
      exit 2
      ;;
  esac

  src=$work/$target/src
  if [ ! -f "$src/.bloat-source" ] || [ "$(cat "$src/.bloat-source")" != "$WEBRTC_SOURCE" ]; then
    echo "webrtc: $target: copying the source tree" >&2
    chmod -R u+w "$work/$target" 2>/dev/null || true
    rm -rf "$work/$target"
    mkdir -p "$work/$target"
    cp -R "$WEBRTC_SOURCE" "$src"
    chmod -R u+w "$src"
    echo "$WEBRTC_SOURCE" > "$src/.bloat-source"
  fi
  out=$src/out/$target
  # depot_tools' gn.py (used for the licence list) looks for GN in the
  # checkout's buildtools, as gclient would have put it there.
  mkdir -p "$src/buildtools/mac"
  ln -sfn "$(store_tool gn)" "$src/buildtools/mac/gn"

  echo "webrtc: $target: gn gen" >&2
  gn gen "$out" --root="$src" --args="${args[*]}"
  echo "webrtc: $target: ninja (-j $jobs)" >&2
  ninja -C "$out" -j "$jobs" "${ninja_targets[@]}"

  result=$work/$target/livekit-webrtc-$target
  chmod -R u+w "$result" 2>/dev/null || true
  rm -rf "$result"
  mkdir -p "$result/lib"
  # LiveKit's layout: the sdk objects merged into one member, so their ObjC
  # categories load with any sdk symbol, then every other object except
  # nasm's tools. Sorted, so the archive does not depend on the file system.
  (cd "$out" && find obj/sdk -name '*.o' | LC_ALL=C sort > sdk-objects \
    && ld -r -keep_private_externs -o sdk.o -filelist sdk-objects \
    && { echo sdk.o; find obj -name '*.o' -not -path 'obj/third_party/nasm/*' -not -path 'obj/sdk/*' \
      | LC_ALL=C sort; } > objects \
    && libtool -static -D -no_warning_for_no_symbols -o "$result/lib/libwebrtc.a" -filelist objects)

  python3 "$src/tools_webrtc/libs/generate_licenses.py" --target :webrtc "$out" "$out" >&2
  cp "$out/LICENSE.md" "$out/obj/webrtc.ninja" "$result/"
  cp "$out/obj/modules/desktop_capture/desktop_capture.ninja" "$result/" 2>/dev/null \
    || : > "$result/desktop_capture.ninja"
  # These record how the library was built; webrtc-sys reads only their
  # defines. The toolchain and SDK lie outside the work directory, which
  # differs between builds, so they are named, not given: GN writes the SDK
  # relative to the build directory, so even its path depends on the work
  # directory's depth.
  sed "s|$toolchain|@toolchain@|g" "$out/args.gn" > "$result/args.gn"
  for file in webrtc.ninja desktop_capture.ninja; do
    sed -E 's/-isysroot [^ ]+/-isysroot @sdk@/g' "$result/$file" > "$result/$file.tmp"
    mv "$result/$file.tmp" "$result/$file"
  done
  # Paths in them are relative to $src/out/$target, so three steps up leave
  # the source tree, however deep the work directory is. The one exception
  # is the toolchain's runtime library, always four steps up at
  # $work/toolchain, so the same wherever the work directory is.
  if cat "$result/args.gn" "$result/webrtc.ninja" "$result/desktop_capture.ninja" \
    | sed -E 's#(\.\./){4}toolchain/#@toolchain@/#g' \
    | grep -qE "$work|(\.\./){3}"; then
    echo "webrtc: the result names a path outside its source tree" >&2
    exit 1
  fi
  # webrtc-sys includes the source headers; generated ones are not used.
  (cd "$src" && find . -path ./out -prune -o \( -name '*.h' -o -name '*.inc' \) -print \
    | LC_ALL=C sort | cpio -pdm --quiet "$result/include")
  find "$result" -exec touch -h -t 197001010000 {} +

  path=$(nix --extra-experimental-features nix-command store add --mode nar \
    --name "livekit-webrtc-$target" "$result")
  echo "$target $path"
  if [ -z "${WEBRTC_WORK:-}" ]; then
    chmod -R u+w "$work/$target"
    rm -rf "$work/$target"
  fi
done
