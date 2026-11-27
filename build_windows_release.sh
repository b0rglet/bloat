#!/usr/bin/env bash
# Build a Windows release of Bloat: the app, its ZIP and its NSIS setup.
# Run from Git Bash on the Windows PC whose CPU (x64 or ARM64) you are building for.
set -euo pipefail
cd "$(dirname "$0")"

if [[ "$(uname -s)" != MINGW* && "$(uname -s)" != MSYS* ]]; then
  echo 'Run this script in Git Bash on Windows.' >&2
  exit 1
fi

# Windows reports the real CPU here even when Git Bash itself is emulated.
case "$(MSYS_NO_PATHCONV=1 reg query 'HKLM\SYSTEM\CurrentControlSet\Control\Session Manager\Environment' /v PROCESSOR_ARCHITECTURE 2>/dev/null)" in
  *ARM64*) arch=arm64 cpu=arm64 ;;
  *AMD64*) arch=x86_64 cpu=x64 ;;
  *) echo 'Bloat releases need 64-bit Windows on x64 or ARM64.' >&2; exit 1 ;;
esac

missing=()

# MSBuild cannot write past Windows' 260-character path limit, and the deepest
# C++ build files sit about 195 characters inside the checkout. A longer
# checkout is built through a temporary drive letter mapped to it with subst:
# the first one Windows does not report, from Z: down to D: (as in
# tool/validate_windows.dart).
checkout=$(cygpath -w "$PWD")
build_drive=
if (( ${#checkout} > 60 )); then
  if used=$(powershell.exe -NoLogo -NoProfile -NonInteractive -Command '[Environment]::GetLogicalDrives() -join ""'); then
    for letter in Z Y X W V U T S R Q P O N M L K J I H G F E D; do
      if [[ $used != *"$letter:"* ]]; then
        build_drive="$letter:"
        break
      fi
    done
    if [[ -z $build_drive ]]; then
      missing+=("A free drive letter or a shorter checkout path: $checkout has ${#checkout} characters, more than 60, and every letter from D to Z is in use. Free a drive letter, or use a checkout such as C:\\src\\bloat")
    fi
  else
    missing+=('Windows PowerShell (powershell.exe), to find a free drive letter for this long checkout path')
  fi
fi

# Generated build state that records the path a build ran from: CMake's cache
# and MSBuild's files, Flutter's build stamps and plugin links, and the
# native-asset hook results (as in tool/validate_windows.dart). With
# keep-bundle, the Release bundle is kept for packaging.
remove_path_build_state() {
  rm -rf apps/bloat/windows/flutter/ephemeral apps/bloat/.dart_tool/flutter_build \
    .dart_tool/flutter_build .dart_tool/hooks_runner
  if [[ ${1:-} == keep-bundle ]]; then
    local dir=apps/bloat/build keep entry
    for keep in windows "$cpu" runner Release; do
      if [[ ! -d $dir ]]; then return 0; fi
      for entry in "$dir"/* "$dir"/.[!.]* "$dir"/..?*; do
        if [[ ( -e $entry || -L $entry ) && ${entry##*/} != "$keep" ]]; then
          rm -rf -- "$entry"
        fi
      done
      dir="$dir/$keep"
    done
  else
    rm -rf apps/bloat/build
  fi
}

# Removes the temporary drive and the build state that records it. The bundle
# is packaged from the checkout's own path, because WSL, which compiles the NSIS
# setup, cannot see a subst drive.
finish_drive_build() {
  if ! MSYS_NO_PATHCONV=1 subst "$build_drive" /D; then
    echo "Could not remove the temporary drive $build_drive. Remove it with: subst $build_drive /D" >&2
  fi
  remove_path_build_state keep-bundle
}

# Git
command -v git >/dev/null 2>&1 || missing+=('Git (https://git-scm.com)')

# Flutter at the version pinned in .fvmrc, through fvm or an fvm-installed SDK.
flutter_version=$(sed -n 's/.*"flutter": *"\([^"]*\)".*/\1/p' .fvmrc)
flutter=()
if command -v fvm >/dev/null 2>&1; then
  flutter=(fvm flutter)
  dart=(fvm dart)
else
  for sdk in "${FVM_CACHE_PATH:-}" "$HOME/fvm" "${LOCALAPPDATA:+$(cygpath -u "$LOCALAPPDATA")/fvm}"; do
    if [[ -n "$sdk" && -x "$sdk/versions/$flutter_version/bin/flutter" ]]; then
      export PATH="$sdk/versions/$flutter_version/bin:$PATH"
      flutter=(flutter)
      dart=(dart)
      break
    fi
  done
fi
if [[ ${#flutter[@]} -eq 0 ]]; then
  missing+=("Flutter $flutter_version (install fvm, then run: fvm install)")
fi

# Visual Studio C++ build tools and ATL for this CPU.
vswhere="/c/Program Files (x86)/Microsoft Visual Studio/Installer/vswhere.exe"
found_cpp=
if [[ -x "$vswhere" ]]; then
  while IFS= read -r install; do
    install=$(cygpath -u "${install%$'\r'}")
    if compgen -G "$install/VC/Tools/MSVC/*/bin/Host*/$cpu/cl.exe" >/dev/null &&
      compgen -G "$install/VC/Tools/MSVC/*/atlmfc/lib/$cpu/atls.lib" >/dev/null; then
      found_cpp=yes
    fi
  done < <("$vswhere" -all -products '*' -property installationPath)
fi
if [[ -z "$found_cpp" ]]; then
  missing+=("Visual Studio 'Desktop development with C++' with the $cpu compiler and C++ ATL for $cpu")
fi

# Windows SDK
if ! compgen -G '/c/Program Files (x86)/Windows Kits/10/Include/10.0.*/um/windows.h' >/dev/null; then
  missing+=('A Windows 11 SDK (Visual Studio Installer, individual components)')
fi

# WSL2 with Nix builds the Matrix library and the NSIS setup.
distribution=$(sed -n 's/^ *wsl_distribution: *"\{0,1\}\([^"]*\)"\{0,1\} *$/\1/p' pubspec.yaml)
wsl_args=()
if [[ -n "$distribution" ]]; then wsl_args=(--distribution "$distribution"); fi
if ! command -v wsl.exe >/dev/null 2>&1; then
  missing+=('WSL2 (run: wsl --install)')
elif ! MSYS_NO_PATHCONV=1 WSL_UTF8=1 wsl.exe "${wsl_args[@]}" --exec /bin/sh -c \
  'command -v nix || [ -x "$HOME/.nix-profile/bin/nix" ] || [ -x /nix/var/nix/profiles/default/bin/nix ]' \
  >/dev/null 2>&1; then
  missing+=("Nix in the ${distribution:-default} WSL2 distribution (https://nixos.org/download)")
fi

if [[ ${#missing[@]} -gt 0 ]]; then
  echo 'Cannot build the Windows release. These are needed first:' >&2
  printf '  - %s\n' "${missing[@]}" >&2
  echo 'See docs/windows-support.md for setup details.' >&2
  exit 1
fi

echo "Building Bloat for Windows $arch. The first build compiles the Matrix library and can take a while."
"${flutter[@]}" --suppress-analytics pub get --enforce-lockfile
if [[ -z $build_drive ]]; then
  (cd apps/bloat && "${flutter[@]}" --suppress-analytics build windows --release --target=lib/main.dart)
else
  echo "The checkout path has ${#checkout} characters, so the build runs through the temporary drive $build_drive."
  if ! MSYS_NO_PATHCONV=1 subst "$build_drive" "$checkout"; then
    echo "Could not map the temporary drive $build_drive to $checkout with subst." >&2
    exit 1
  fi
  # Only the mapping made here is removed, also when the build fails.
  trap 'status=$?; finish_drive_build; exit $status' EXIT
  remove_path_build_state
  (cd "$build_drive/apps/bloat" && "${flutter[@]}" --suppress-analytics build windows --release --target=lib/main.dart)
  trap - EXIT
  finish_drive_build
fi

bundle="apps/bloat/build/windows/$cpu/runner/Release"
if [[ ! -d "$bundle" ]]; then
  echo "Flutter did not produce $bundle. Use a Flutter SDK native to this $cpu PC." >&2
  exit 1
fi
output=".tools/windows-release/$arch-$(date +%Y%m%d-%H%M%S)"
"${dart[@]}" tool/package_windows.dart --bundle "$bundle" --arch "$arch" --output "$output"

echo
echo 'Windows release ready:'
echo "  Installer: $(cygpath -aw "$output/bloat-windows-$arch-setup.exe")"
echo "  ZIP:       $(cygpath -aw "$output/bloat-windows-$arch.zip")"
echo "  Manifest:  $(cygpath -aw "$output/manifest.json")"
echo 'The release is unsigned.'
