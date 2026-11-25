#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

VERSION=1.2.3
ARTIFACTS="$TMP/release-artifacts"
MANIFEST="$TMP/decaid-lab-latest-SHA256SUMS.txt"
LEGACY_MANIFEST="$TMP/decaid-canary-latest-SHA256SUMS.txt"
SOURCE_PATHS=(
  "android-apk/decaid-lab-android-${VERSION}.apk"
  "macos-app/decaid-lab-macos-${VERSION}.zip"
  "macos-app/decaid-lab-macos-${VERSION}.dmg"
  "linux-app/decaid-lab-linux-x64-${VERSION}.tar.gz"
  "linux-app/decaid-lab-linux-x86_64-${VERSION}.AppImage"
  "raspberrypi-linux-arm64-app/decaid-lab-linux-arm64-${VERSION}.tar.gz"
  "raspberrypi-linux-arm64-app/decaid-lab-linux-aarch64-${VERSION}.AppImage"
  "windows-app/decaid-lab-windows-x64-${VERSION}.zip"
  "ios-ipa-unsigned/decaid-lab-ios-unsigned-${VERSION}.ipa"
)
ALIAS_PATHS=(
  "android-apk/decaid-lab-android-latest.apk"
  "macos-app/decaid-lab-macos-latest.zip"
  "macos-app/decaid-lab-macos-latest.dmg"
  "linux-app/decaid-lab-linux-x64-latest.tar.gz"
  "linux-app/decaid-lab-linux-x86_64-latest.AppImage"
  "raspberrypi-linux-arm64-app/decaid-lab-linux-arm64-latest.tar.gz"
  "raspberrypi-linux-arm64-app/decaid-lab-linux-aarch64-latest.AppImage"
  "windows-app/decaid-lab-windows-x64-latest.zip"
  "ios-ipa-unsigned/decaid-lab-ios-unsigned-latest.ipa"
)
LEGACY_ALIAS_PATHS=(
  "android-apk/decaid-canary-android-latest.apk"
  "macos-app/decaid-canary-macos-latest.zip"
  "macos-app/decaid-canary-macos-latest.dmg"
  "linux-app/decaid-canary-linux-x64-latest.tar.gz"
  "linux-app/decaid-canary-linux-x86_64-latest.AppImage"
  "raspberrypi-linux-arm64-app/decaid-canary-linux-arm64-latest.tar.gz"
  "raspberrypi-linux-arm64-app/decaid-canary-linux-aarch64-latest.AppImage"
  "windows-app/decaid-canary-windows-x64-latest.zip"
  "ios-ipa-unsigned/decaid-canary-ios-unsigned-latest.ipa"
)

for i in "${!SOURCE_PATHS[@]}"; do
  source="$ARTIFACTS/${SOURCE_PATHS[$i]}"
  mkdir -p "$(dirname "$source")"
  printf '%s\n' "${SOURCE_PATHS[$i]}" > "$source"
done

scripts/create_release_aliases.sh "$ARTIFACTS" "$VERSION" >/dev/null

check_alias_set() {
  local manifest="$1" set="$2"
  shift 2
  local aliases=("$@")
  [ -f "$manifest" ] || { echo "FAIL: missing $manifest"; exit 1; }
  for i in "${!SOURCE_PATHS[@]}"; do
    source="$ARTIFACTS/${SOURCE_PATHS[$i]}"
    alias="$ARTIFACTS/${aliases[$i]}"
    [ -f "$alias" ] || { echo "FAIL: missing $alias"; exit 1; }
    cmp -s "$source" "$alias" || { echo "FAIL: $alias differs from $source"; exit 1; }
  done

  for alias in "${aliases[@]}"; do
    basename "$alias"
  done | sort > "$TMP/expected-$set.txt"
  awk '{print $2}' "$manifest" | sort > "$TMP/actual-$set.txt"
  diff -u "$TMP/expected-$set.txt" "$TMP/actual-$set.txt"

  mkdir "$TMP/download-$set"
  for alias in "${aliases[@]}"; do
    cp "$ARTIFACTS/$alias" "$TMP/download-$set/"
  done
  (cd "$TMP/download-$set" && sha256sum -c "$manifest" >/dev/null)
}

check_alias_set "$MANIFEST" current "${ALIAS_PATHS[@]}"
check_alias_set "$LEGACY_MANIFEST" legacy "${LEGACY_ALIAS_PATHS[@]}"

awk '/^      - name: /{step=($0 ~ /name: Create Release$/)} step' \
  .github/workflows/release.yml > "$TMP/create-release-step.yml"
for manifest in decaid-lab-latest-SHA256SUMS.txt decaid-canary-latest-SHA256SUMS.txt; do
  grep -qE "^[[:space:]]+${manifest//./\\.}[[:space:]]*$" "$TMP/create-release-step.yml" \
    || { echo "FAIL: the Create Release step does not publish $manifest"; exit 1; }
done

EMPTY="$TMP/empty/release-artifacts"
mkdir -p "$EMPTY"
if scripts/create_release_aliases.sh "$EMPTY" "$VERSION" >/dev/null 2>&1; then
  echo "FAIL: empty artifact set was accepted"
  exit 1
fi

echo "All release alias tests passed"
