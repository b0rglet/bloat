#!/bin/sh
# Removes a Bloat installation made by install.sh (default prefix ~/.local).
# Saved accounts, encrypted data and the Secret Service records are kept.
# Usage: ./uninstall.sh [--prefix DIR]
set -eu

fail() {
  printf 'Bloat was not uninstalled: %s\n' "$1" >&2
  exit 1
}

prefix=${HOME:?HOME is not set}/.local
case $# in
  0) ;;
  2) [ "$1" = --prefix ] || fail "usage: $0 [--prefix DIR]"; prefix=$2 ;;
  *) fail "usage: $0 [--prefix DIR]" ;;
esac
case $prefix in
  /*) ;;
  *) fail "the prefix must be an absolute path." ;;
esac
prefix=${prefix%/}
app=$prefix/lib/dev.slopbot.bloat
share=$prefix/share

# Keep the application lease throughout removal.
command -v flock >/dev/null 2>&1 || fail "flock is required."
lease_dir=${XDG_DATA_HOME:-$HOME/.local/share}/dev.slopbot.bloat
(umask 077; mkdir -p "$lease_dir")
[ ! -L "$lease_dir" ] && [ "$(stat -c '%u:%a' "$lease_dir")" = "$(id -u):700" ] ||
  fail "the application data directory must be private."
lease=$lease_dir/instance.lock
[ ! -L "$lease" ] && { [ ! -e "$lease" ] || [ -f "$lease" ]; } || fail "invalid application lease."
(umask 077; : >> "$lease")
exec 9<>"$lease"
case $(stat -Lc '%u:%h:%a' /proc/self/fd/9) in
  "$(id -u):1:"[0-7]00) ;;
  *) fail "invalid application lease." ;;
esac
flock -xn 9 || fail "Bloat is running. Quit it, then try again."

launcher=$prefix/bin/bloat
if [ -L "$launcher" ] && [ "$(readlink "$launcher")" = "$app/bloat" ]; then
  rm -f "$launcher"
fi
rm -rf "$app" "$app.previous"
rm -f "$share/dbus-1/services/dev.slopbot.bloat.service" \
      "$share/applications/dev.slopbot.bloat.desktop" \
      "$share/metainfo/dev.slopbot.bloat.metainfo.xml"
for icon in "$share"/icons/hicolor/*/apps/dev.slopbot.bloat.png; do
  if [ -e "$icon" ]; then rm -f "$icon"; fi
done
if [ -d "$share/icons/hicolor" ]; then touch "$share/icons/hicolor"; fi
if [ -d "$share/applications" ] && command -v update-desktop-database >/dev/null 2>&1; then
  update-desktop-database -q "$share/applications" || true
fi

# Only Bloat's own scheme association is removed from the user's defaults.
mimeapps=${XDG_CONFIG_HOME:-$HOME/.config}/mimeapps.list
if [ -f "$mimeapps" ] && grep -q '^x-scheme-handler/dev\.slopbot\.bloat=' "$mimeapps"; then
  temporary=$(mktemp "$mimeapps.XXXXXXXX")
  trap 'rm -f -- "$temporary"' EXIT
  trap 'exit 1' HUP INT TERM
  cp -p -- "$mimeapps" "$temporary"
  awk '
    /^x-scheme-handler\/dev\.slopbot\.bloat=/ {
      key = substr($0, 1, index($0, "="))
      count = split(substr($0, length(key) + 1), apps, ";")
      keep = ""; removed = 0
      for (i = 1; i <= count; ++i) {
        if (apps[i] == "dev.slopbot.bloat.desktop") removed = 1
        else if (apps[i] != "") keep = keep apps[i] ";"
      }
      if (removed) {
        if (keep != "") print key keep
        next
      }
    }
    { print }
  ' "$mimeapps" > "$temporary"
  if ! cmp -s "$temporary" "$mimeapps"; then mv -T "$temporary" "$mimeapps"; fi
fi

printf 'Removed Bloat from %s.\n' "$prefix"
printf 'Saved accounts and encrypted data remain in %s and in your keyring.\n' \
  "${XDG_DATA_HOME:-$HOME/.local/share}/dev.slopbot.bloat"
