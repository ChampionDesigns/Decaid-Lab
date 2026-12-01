#!/usr/bin/env bash
set -euo pipefail

usage() {
  echo "Usage: $0 <appimage> <x86-64|aarch64>" >&2
  exit 2
}

APPIMAGE="${1:-}"
ARCH_PATTERN="${2:-}"
[ -n "$APPIMAGE" ] && [ -n "$ARCH_PATTERN" ] || usage
APPIMAGE="$(realpath "$APPIMAGE")"

WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"' EXIT

file "$APPIMAGE" | grep -q "$ARCH_PATTERN"

APPIMAGE_EXTRACT_AND_RUN=1 xvfb-run -a "$APPIMAGE" --print-storage-paths

MOVE_DATA_HOME="${WORK}/xdg-data"
mkdir -p "${MOVE_DATA_HOME}/decaid-canary"
echo decaid-canary > "${MOVE_DATA_HOME}/decaid-canary/move-marker.txt"
MOVE_PATHS=$(XDG_DATA_HOME="${MOVE_DATA_HOME}" APPIMAGE_EXTRACT_AND_RUN=1 \
  xvfb-run -a "$APPIMAGE" --print-storage-paths)
echo "$MOVE_PATHS"
grep -qxF "support: ${MOVE_DATA_HOME}/com.decentespresso.decaid-canary" <<<"$MOVE_PATHS" || {
  echo "FAIL: support path is not the app id folder after the move" >&2
  exit 1
}
test -f "${MOVE_DATA_HOME}/com.decentespresso.decaid-canary/move-marker.txt" || {
  echo "FAIL: legacy decaid-canary data folder did not move to the app id folder" >&2
  exit 1
}
test ! -e "${MOVE_DATA_HOME}/decaid-canary" || {
  echo "FAIL: legacy decaid-canary data folder still exists" >&2
  exit 1
}

cd "$WORK"
"$APPIMAGE" --appimage-extract >/dev/null

test -x squashfs-root/AppRun
test -f squashfs-root/com.decentespresso.decaid-canary.desktop
test -e squashfs-root/com.decentespresso.decaid-canary.png
desktop-file-validate squashfs-root/com.decentespresso.decaid-canary.desktop
test -x squashfs-root/usr/lib/decaid-lab/decaid-lab
test -f squashfs-root/usr/lib/decaid-lab/data/flutter_assets/AssetManifest.json \
  -o -f squashfs-root/usr/lib/decaid-lab/data/flutter_assets/AssetManifest.bin

echo "OK: $APPIMAGE ($(du -h "$APPIMAGE" | cut -f1))"
