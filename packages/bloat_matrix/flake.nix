{
  description = "Source-only reproducible Bloat Matrix native library";
  inputs.dnix.url = "github:cypherstack/dnix/2fd2ed73b9037fe11436f2cde832d7e28d672fa9";
  outputs = { self, dnix, ... }:
    let
      project = dnix.lib.package { src = self; config = ./dnix.json; };
      windows = [ "x86_64-pc-windows-msvc" "aarch64-pc-windows-msvc" ];
      android = [ "aarch64-linux-android" "x86_64-linux-android" ];
      webrtcFor = system: import ./webrtc { pkgs = dnix.inputs.nixpkgs.legacyPackages.${system}; };
    in project // {
      packages = builtins.mapAttrs (system: packages:
        let
          pkgs = dnix.inputs.nixpkgs.legacyPackages.${system};
          ordered = target: packages.${target}.overrideAttrs (old: {
            # Rust can emit its shared panic type descriptor in different
            # COFF objects. Give its data section a stable position in the DLL.
            preBuild = (old.preBuild or "") + ''
              libdir=$(rustc --target ${target} --print target-libdir)
              order="$TMPDIR/panic-type-order"
              llvm-nm --defined-only --just-symbol-name "$libdir"/libstd-*.rlib \
                | awk '/___rust_panic_type_info$/' | sort -u > "$order"
              test "$(wc -l < "$order")" -eq 1
              export _LINK_="/order:@$order"
            '';
          });
          stripped = target: packages.${target}.overrideAttrs (old: {
            # Android packaging strips the symbol tables. Strip here instead,
            # with the LLVM of dnix's own toolchain, so that the locked library
            # is the one an APK ships, and keep the unstripped library, whose
            # allocated sections are identical, for symbolizing crashes.
            nativeBuildInputs = (old.nativeBuildInputs or [ ]) ++ [ pkgs.llvmPackages_23.llvm ];
            postInstall = (old.postInstall or "") + ''
              mkdir -p "$out/symbols"
              cp "$out/lib/libbloat_core.so" "$out/symbols/libbloat_core.so"
              llvm-strip --strip-unneeded "$out/lib/libbloat_core.so"
            '';
          });
          overrides = builtins.listToAttrs (
            map (target: { name = target; value = ordered target; }) windows
            ++ map (target: { name = target; value = stripped target; }) android
          );
          replaced = builtins.attrNames overrides;
          all = packages.all.overrideAttrs (old: {
            # Keep dnix's aggregate build and replace its dependencies as well
            # as the paths it copies, so it compiles each library once.
            buildCommand = builtins.appendContext (builtins.replaceStrings
              (map (target: toString packages.${target}) replaced)
              (map (target: toString overrides.${target}) replaced)
              (builtins.unsafeDiscardStringContext old.buildCommand))
              (builtins.removeAttrs (builtins.getContext old.buildCommand)
                (builtins.concatMap
                  (target: builtins.attrNames (builtins.getContext (toString packages.${target})))
                  replaced));
          });
        in packages // overrides // { inherit all; default = all; }
          // pkgs.lib.optionalAttrs pkgs.stdenv.hostPlatform.isDarwin {
            webrtc-source = (webrtcFor system).source;
          }
      ) project.packages;
      # LiveKit's WebRTC for the Apple targets, compiled with the pinned Xcode
      # outside the sandbox; see webrtc/build-apple.sh.
      devShells = builtins.mapAttrs (system: shells:
        let
          pkgs = dnix.inputs.nixpkgs.legacyPackages.${system};
          webrtc = webrtcFor system;
          build = pkgs.writeShellScriptBin "webrtc-apple-build" ''
            exec ${./webrtc/build-apple.sh} "$@"
          '';
        in shells // pkgs.lib.optionalAttrs pkgs.stdenv.hostPlatform.isDarwin {
          webrtc-apple = pkgs.mkShellNoCC {
            packages = webrtc.tools ++ [ build ];
            WEBRTC_SOURCE = webrtc.source;
            WEBRTC_SETTINGS = shells.apple.DNIX_SETTINGS;
          };
        }
      ) project.devShells;
    };
}
