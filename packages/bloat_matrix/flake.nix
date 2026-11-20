{
  description = "Source-only reproducible Bloat Matrix native library";
  inputs.dnix.url = "github:cypherstack/dnix/2fd2ed73b9037fe11436f2cde832d7e28d672fa9";
  outputs = { self, dnix, ... }:
    let
      project = dnix.lib.package { src = self; config = ./dnix.json; };
      windows = "x86_64-pc-windows-msvc";
    in project // {
      packages = builtins.mapAttrs (_: packages:
        let
          win64 = packages.${windows}.overrideAttrs (old: {
            # Rust can emit its shared panic type descriptor in different
            # COFF objects. Give its data section a stable position in the DLL.
            preBuild = (old.preBuild or "") + ''
              libdir=$(rustc --target ${windows} --print target-libdir)
              order="$TMPDIR/panic-type-order"
              llvm-nm --defined-only --just-symbol-name "$libdir"/libstd-*.rlib \
                | awk '/___rust_panic_type_info$/' | sort -u > "$order"
              test "$(wc -l < "$order")" -eq 1
              export _LINK_="/order:@$order"
            '';
          });
          all = packages.all.overrideAttrs (old: {
            # Keep dnix's aggregate build and replace its dependency as well
            # as the path it copies, so it only compiles this DLL once.
            buildCommand = builtins.appendContext (builtins.replaceStrings
              [ (toString packages.${windows}) ] [ (toString win64) ]
              (builtins.unsafeDiscardStringContext old.buildCommand))
              (builtins.removeAttrs (builtins.getContext old.buildCommand)
                (builtins.attrNames (builtins.getContext (toString packages.${windows}))));
          });
        in packages // { ${windows} = win64; inherit all; default = all; }
      ) project.packages;
    };
}
