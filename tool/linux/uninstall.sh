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

lease=${XDG_DATA_HOME:-$HOME/.local/share}/dev.slopbot.bloat/instance.lock
if [ -e "$lease" ] && command -v flock >/dev/null 2>&1; then
  flock -n "$lease" true || fail "Bloat is running. Quit it, then try again."
fi

launcher=$prefix/bin/bloat
if [ -L "$launcher" ] && [ "$(readlink "$launcher")" = "$app/bloat" ]; then
  rm -f "$launcher"
fi
rm -rf "$app"
rm -f "$share/applications/dev.slopbot.bloat.desktop" \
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
  sed '/^x-scheme-handler\/dev\.slopbot\.bloat=/d' "$mimeapps" > "$mimeapps.new.$$"
  mv "$mimeapps.new.$$" "$mimeapps"
fi

printf 'Removed Bloat from %s.\n' "$prefix"
printf 'Saved accounts and encrypted data remain in %s and in your keyring.\n' \
  "${XDG_DATA_HOME:-$HOME/.local/share}/dev.slopbot.bloat"
