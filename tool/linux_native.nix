# Native Linux service protocol/policy fixtures. On Darwin this exercises the
# same GIO D-Bus implementation; it does not claim a Linux desktop GUI run.
let
  source = builtins.getFlake (
    "git+file://" + toString ../. + "?dir=packages/bloat_matrix"
  );
  pkgs = import source.inputs.dnix.inputs.nixpkgs {
    system = builtins.currentSystem;
  };
in pkgs.mkShell {
  packages = [
    pkgs.glib
    pkgs.libsysprof-capture
    pkgs.pcre2
    pkgs.gtk3
    pkgs.libsecret
    # Secret Service tests start a disposable daemon on a private bus.
    pkgs.dbus
    pkgs.pkg-config
    pkgs.cmake
    pkgs.ninja
  ] ++ pkgs.lib.optionals pkgs.stdenv.isLinux [ pkgs.gnome-keyring pkgs.acl ];
}
