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
# C++ build files sit about 195 characters inside the checkout.
checkout=$(cygpath -w "$PWD")
if (( ${#checkout} > 60 )); then
  missing+=("A shorter checkout path: $checkout has ${#checkout} characters; use 60 or fewer, such as C:\\src\\bloat")
fi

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
(cd apps/bloat && "${flutter[@]}" --suppress-analytics build windows --release --target=lib/main.dart)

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
