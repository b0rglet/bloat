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
# The desktop entry and D-Bus service use the executable path unquoted:
# generic xdg-open reads the first word of Exec without unquoting it.
case $prefix in
  *[!A-Za-z0-9._/+@-]*) fail "the prefix may contain only letters, digits and . _ / + @ -" ;;
esac
prefix=${prefix%/}

here=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
command -v sha256sum >/dev/null 2>&1 || fail "sha256sum is required."
# Keep the application lease throughout the operation, including on a first install.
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

app=$prefix/lib/dev.slopbot.bloat
share=$prefix/share
previous=$app.previous
mkdir -p "$prefix/lib" "$prefix/bin" "$share/applications" "$share/metainfo" "$share/dbus-1/services"
work=$(mktemp -d "$prefix/lib/.bloat-install.XXXXXXXX") || fail "cannot create staging directory."
promoting=false
first_install=false
cleanup() {
  result=$?
  trap - EXIT HUP INT TERM
  if [ "$result" -ne 0 ] && [ "$promoting" = true ]; then
    if [ -d "$previous" ]; then
      if [ -e "$app" ]; then mv -T "$app" "$work/failed" || exit "$result"; fi
      mv -T "$previous" "$app" || exit "$result"
    elif [ "$first_install" = true ] && [ -d "$app" ]; then
      mv -T "$app" "$work/failed" || exit "$result"
    fi
    while IFS= read -r relative; do
      saved=$work/original/$relative
      if [ -e "$saved" ] || [ -L "$saved" ]; then
        mv -T "$saved" "$prefix/$relative" || exit "$result"
      else
        rm -f -- "$prefix/$relative" || exit "$result"
      fi
    done < "$work/published"
  fi
  rm -rf -- "$work"
  exit "$result"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

# Compare the complete tree, using only paths enumerated inside it.
verify_bundle() {
  [ -d "$1/bundle" ] && [ ! -L "$1/bundle" ] || return 1
  (cd "$1" && find bundle \( ! -type d ! -type f -o -type d -empty \) -print -quit) > "$work/special" || return 1
  [ ! -s "$work/special" ] || return 1
  (cd "$1" && find bundle -type f -exec sha256sum -- {} +) > "$work/hashes" || return 1
  LC_ALL=C sort "$work/hashes" > "$work/actual" || return 1
  [ -s "$work/actual" ] && cmp -s "$work/actual" "$work/expected"
}
LC_ALL=C sort "$here/SHA256SUMS" > "$work/expected"
verify_bundle "$here" || fail "the package is incomplete or was modified."
cp -R -P -- "$here/bundle" "$work/bundle"
verify_bundle "$work" || fail "the copied files could not be verified."
[ -x "$work/bundle/bloat" ] || fail "the application is not executable."
chmod -R a-s,go-w "$work/bundle"

# Each desktop file or link is published by rename. Keep its original for
# rollback if a later part of the upgrade fails.
publish() {
  relative=$1
  dest=$prefix/$relative
  saved=$work/original/$relative
  mkdir -p "$(dirname "$dest")" "$(dirname "$saved")"
  if [ -L "$dest" ] || [ -f "$dest" ]; then
    cp -Pp -- "$dest" "$saved"
  elif [ -e "$dest" ]; then
    fail "the destination is not a file: $dest"
  fi
  printf '%s\n' "$relative" >> "$work/published"
  mv -T "$work/next" "$dest"
}
: > "$work/published"
# Resume an interrupted replacement before starting another.
if [ -d "$previous" ]; then
  if [ -d "$app" ]; then rm -rf -- "$previous"; else mv -T "$previous" "$app"; fi
fi
[ -d "$app" ] || first_install=true
promoting=true
if [ -d "$app" ]; then mv -T "$app" "$previous"; fi
mv -T "$work/bundle" "$app"

launcher=$prefix/bin/bloat
if [ ! -L "$launcher" ] && [ ! -e "$launcher" ]; then
  ln -s "$app/bloat" "$work/next"
  publish bin/bloat
elif [ ! -L "$launcher" ] || [ "$(readlink "$launcher")" != "$app/bloat" ]; then
  warn "$launcher is not a link created by Bloat; it was left unchanged."
fi

# Launchers that run Exec start this executable; it forwards a sign-in
# callback to the running instance. TryExec hides a stale entry.
sed -e "s#^Exec=bloat %u\$#Exec=$app/bloat %u#" \
    -e "/^Exec=/a TryExec=$app/bloat" \
    "$app/share/applications/dev.slopbot.bloat.desktop" > "$work/next"
grep -qx "Exec=$app/bloat %u" "$work/next" || fail "the desktop entry could not be prepared."
publish share/applications/dev.slopbot.bloat.desktop
# The D-Bus daemon starts the app with no callback in its argument vector.
printf '[D-BUS Service]\nName=dev.slopbot.bloat\nExec=%s\n' "$app/bloat" > "$work/next"
publish share/dbus-1/services/dev.slopbot.bloat.service
cp "$app/share/metainfo/dev.slopbot.bloat.metainfo.xml" "$work/next"
publish share/metainfo/dev.slopbot.bloat.metainfo.xml
for icon in "$app"/share/icons/hicolor/*/apps/dev.slopbot.bloat.png; do
  size=$(basename "$(dirname "$(dirname "$icon")")")
  cp "$icon" "$work/next"
  publish "share/icons/hicolor/$size/apps/dev.slopbot.bloat.png"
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

promoting=false
rm -rf -- "$previous"

# GNOME starts Bloat by D-Bus activation. dbus-broker (Fedora, Arch) reads
# service files only from directories that existed when it started or last
# reloaded, so on a first install it would not find Bloat until the next login.
# Ask the session bus to reload. Best effort, and skipped without a session bus
# so that no bus is autolaunched.
if [ -n "${DBUS_SESSION_BUS_ADDRESS:-}" ] || [ -S "${XDG_RUNTIME_DIR:-/nonexistent}/bus" ]; then
  {
    gdbus call --session --timeout 5 --dest org.freedesktop.DBus \
      --object-path /org/freedesktop/DBus --method org.freedesktop.DBus.ReloadConfig ||
      busctl --user --timeout=5 call org.freedesktop.DBus /org/freedesktop/DBus \
        org.freedesktop.DBus ReloadConfig ||
      dbus-send --session --print-reply --reply-timeout=5000 --dest=org.freedesktop.DBus \
        /org/freedesktop/DBus org.freedesktop.DBus.ReloadConfig
  } >/dev/null 2>&1 || true
fi
printf 'Installed Bloat in %s. Start it from your applications or with %s.\n' "$app" "$app/bloat"
printf 'Saved accounts and encrypted data were kept.\n'
