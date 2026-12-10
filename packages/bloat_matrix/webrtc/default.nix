# LiveKit's WebRTC fork (github.com/webrtc-sdk/webrtc), from source, for the
# LiveKit Rust SDK. Every git dependency is pinned by hash in sources.json
# (tool/webrtc_sources.sh regenerates it). The compile for Apple targets needs
# the pinned Xcode, so it runs outside the sandbox in build-apple.sh, like the
# Apple Rust builds; this file provides the patched source tree and the tools.
# See docs/calls-plan.md.
{ pkgs }:
let
  inherit (pkgs) lib;
  sources = lib.importJSON ./sources.json;
  revision = sources.src.args.rev;

  # The webrtc-sys release that expects this WebRTC revision; LiveKit's
  # patches for it ship inside the crate.
  webrtcSysVersion = "0.4.0";
  webrtcSysCrate = pkgs.fetchurl {
    name = "webrtc-sys-${webrtcSysVersion}.tar.gz";
    url = "https://static.crates.io/crates/webrtc-sys/webrtc-sys-${webrtcSysVersion}.crate";
    sha256 = "18083241b90ba273fb00d16629897f0dffb5614b5cc7e0a2f9efe4e628d4799b";
  };
  livekitPatches = pkgs.runCommand "livekit-webrtc-patches-${webrtcSysVersion}" { } ''
    mkdir -p $out
    tar -xzf ${webrtcSysCrate} --strip-components 3 -C $out \
      webrtc-sys-${webrtcSysVersion}/libwebrtc/patches
  '';
  # The patches LiveKit's macOS and iOS build scripts apply, in their order.
  applePatches = [
    "add_licenses.patch"
    "fix_license_json_parsing.patch"
    "ssl_verify_callback_with_native_handle.patch"
    "add_deps.patch"
    "external_audio_source.patch"
  ];

  # The GN revision this WebRTC's DEPS names (gn/gn git_revision).
  gn = pkgs.gn.override {
    version = "0-unstable-3357c4f";
    rev = "3357c4f51b1a9e676378c695dd9c7e9911c35ee6";
    hash = "sha256-/1A+DkzAQj2zGPe/A/G0Z3VrYJXUxq4Hd/+d/o5p3G8=";
  };

  source = pkgs.stdenvNoCC.mkDerivation {
    pname = "livekit-webrtc-source";
    version = "m150-${lib.substring 0 7 revision}";
    gclientDeps = pkgs.gclient2nix.importGclientDeps ./sources.json;
    sourceRoot = "src";
    nativeBuildInputs = [ pkgs.gclient2nix.gclientUnpackHook pkgs.python3 ];
    patches = map (name: "${livekitPatches}/${name}") applePatches;

    # What gclient's hooks would have written; nothing here is downloaded.
    postPatch = ''
      # GN runs scripts with `python3` from PATH (the shell's).
      grep -q '^script_executable = "python3"$' .gn
      patchShebangs --build build/toolchain/apple/linker_driver.py

      cat > build/config/gclient_args.gni <<'EOF'
      generate_location_tags = true
      android_ndk_version = "unused"
      EOF
      echo 0 > build/util/LASTCHANGE.committime

      # GN only checks that a Rust toolchain is described; WebRTC itself has
      # no Rust here (rtc_rust stays off).
      mkdir -p third_party/rust-toolchain
      (python3 tools/rust/update_rust.py --print-package-version || true) \
        | head -n 1 \
        | sed 's/.* expected Rust version is \([^ ]*\) .*/rustc 1.0 1234 (\1 chromium)/' \
        > third_party/rust-toolchain/VERSION
    '';

    dontConfigure = true;
    dontBuild = true;
    dontFixup = true;
    installPhase = ''
      cd ..
      cp -R src $out
    '';
  };
in
{
  inherit source gn livekitPatches revision;
  # Tools build-apple.sh puts on PATH. WebRTC compiles with upstream LLVM:
  # Chromium's build passes flags Apple's clang does not know. The SDK, the
  # linker and compiler-rt come from the pinned Xcode.
  tools = [
    gn
    pkgs.ninja
    (pkgs.python3.withPackages (ps: [ ps.setuptools ]))
    pkgs.jq
    pkgs.cpio
    pkgs.llvmPackages_23.clang-unwrapped
    pkgs.llvmPackages_23.llvm
  ];
}
