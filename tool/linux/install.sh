#!/bin/sh
# Installs this Bloat package for the current user, by default under ~/.local:
#   lib/dev.slopbot.bloat/  the application
#   bin/bloat               a link to it
#   share/                  desktop entry, icons and AppStream metadata
# and makes Bloat the handler of its browser sign-in scheme. Reinstalling
# replaces the application; saved accounts and encrypted data are kept.
# Usage: ./install.sh [--prefix DIR]
set -eu

fail() {
  printf 'Bloat was not installed: %s\n' "$1" >&2
  exit 1
}
warn() { printf 'Note: %s\n' "$1" >&2; }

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
# The desktop entry quotes the path; keep it to characters that need no
# further escaping there.
case $prefix in
  *[!A-Za-z0-9._/+@-]*) fail "the prefix may contain only letters, digits and . _ / + @ -" ;;
esac
prefix=${prefix%/}

here=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
command -v sha256sum >/dev/null 2>&1 || fail "sha256sum is required."
(cd "$here" && sha256sum --quiet --strict -c SHA256SUMS) ||
  fail "the package is incomplete or was modified."

# The running application holds this lease; never replace it underneath.
lease=${XDG_DATA_HOME:-$HOME/.local/share}/dev.slopbot.bloat/instance.lock
if [ -e "$lease" ]; then
  if command -v flock >/dev/null 2>&1; then
    flock -n "$lease" true || fail "Bloat is running. Quit it, then run the installer again."
  else
    warn "flock is unavailable, so a running Bloat could not be detected."
  fi
fi

app=$prefix/lib/dev.slopbot.bloat
share=$prefix/share
mkdir -p "$prefix/lib" "$prefix/bin" "$share/applications" "$share/metainfo"
staging=$app.new.$$
previous=$app.old.$$
trap 'rm -rf "$staging" "$previous"' EXIT
cp -R "$here/bundle" "$staging"
(cd "$staging" && sed -n 's#^\([0-9a-f]\{64\}\)  bundle/#\1  #p' "$here/SHA256SUMS" |
  sha256sum --quiet --strict -c -) || fail "the copied files could not be verified."
if [ -d "$app" ]; then mv "$app" "$previous"; fi
mv "$staging" "$app"
rm -rf "$previous"

launcher=$prefix/bin/bloat
if [ -L "$launcher" ] || [ ! -e "$launcher" ]; then
  ln -sfn "$app/bloat" "$launcher"
else
  warn "$launcher is not a link created by Bloat; it was left unchanged."
fi

entry=$share/applications/dev.slopbot.bloat.desktop
sed -e "s#^Exec=bloat #Exec=\"$app/bloat\" #" \
    -e "/^Exec=/a TryExec=$app/bloat" \
    "$app/share/applications/dev.slopbot.bloat.desktop" > "$entry.new.$$"
mv "$entry.new.$$" "$entry"
cp "$app/share/metainfo/dev.slopbot.bloat.metainfo.xml" "$share/metainfo/"
for icon in "$app"/share/icons/hicolor/*/apps/dev.slopbot.bloat.png; do
  size=$(basename "$(dirname "$(dirname "$icon")")")
  mkdir -p "$share/icons/hicolor/$size/apps"
  cp "$icon" "$share/icons/hicolor/$size/apps/"
done
touch "$share/icons/hicolor"

if command -v update-desktop-database >/dev/null 2>&1; then
  update-desktop-database -q "$share/applications" || warn "the desktop database could not be updated."
fi
if [ -f "$share/icons/hicolor/index.theme" ] && command -v gtk-update-icon-cache >/dev/null 2>&1; then
  gtk-update-icon-cache -q -t "$share/icons/hicolor" || true
fi

# Browser sign-in returns through Bloat's own URI scheme.
data_home=${XDG_DATA_HOME:-$HOME/.local/share}
case ":$data_home:${XDG_DATA_DIRS:-/usr/local/share:/usr/share}:" in
  *":$share:"*)
    if command -v gio >/dev/null 2>&1; then
      gio mime x-scheme-handler/dev.slopbot.bloat dev.slopbot.bloat.desktop >/dev/null ||
        warn "Bloat could not be made the browser sign-in handler."
    elif command -v xdg-mime >/dev/null 2>&1; then
      xdg-mime default dev.slopbot.bloat.desktop x-scheme-handler/dev.slopbot.bloat ||
        warn "Bloat could not be made the browser sign-in handler."
    else
      warn "neither gio nor xdg-mime is available; browser sign-in may not return to Bloat."
    fi
    ;;
  *) warn "$share is not in XDG_DATA_HOME or XDG_DATA_DIRS, so the desktop will not find Bloat until it is." ;;
esac

printf 'Installed Bloat in %s. Start it from your applications or with %s.\n' "$app" "$launcher"
printf 'Saved accounts and encrypted data were kept.\n'
