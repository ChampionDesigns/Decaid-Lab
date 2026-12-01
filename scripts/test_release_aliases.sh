#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

PREFIX=decaid-lab
LEGACY_PREFIX=decaid-canary

# "<artifact directory>/<artifact name stem>:<extension>" for every versioned release artifact.
ARTIFACT_STEMS=(
  "android-apk/android:apk"
  "macos-app/macos:zip"
  "macos-app/macos:dmg"
  "linux-app/linux-x64:tar.gz"
  "linux-app/linux-x86_64:AppImage"
  "raspberrypi-linux-arm64-app/linux-arm64:tar.gz"
  "raspberrypi-linux-arm64-app/linux-aarch64:AppImage"
  "windows-app/windows-x64:zip"
  "ios-ipa-unsigned/ios-unsigned:ipa"
)

check_alias_set() {
  local artifacts="$1" manifest="$2" work="$3"
  shift 3
  local sources=() aliases=()
  local half=$(($# / 2))
  sources=("${@:1:$half}")
  aliases=("${@:$((half + 1))}")

  [ -f "$manifest" ] || { echo "FAIL: missing $manifest"; exit 1; }
  for i in "${!sources[@]}"; do
    local source="$artifacts/${sources[$i]}"
    local alias="$artifacts/${aliases[$i]}"
    [ -f "$alias" ] || { echo "FAIL: missing $alias"; exit 1; }
    cmp -s "$source" "$alias" || { echo "FAIL: $alias differs from $source"; exit 1; }
  done

  mkdir -p "$work"
  for alias in "${aliases[@]}"; do
    basename "$alias"
  done | sort > "$work/expected-names.txt"
  awk '{print $2}' "$manifest" | sort > "$work/actual-names.txt"
  diff -u "$work/expected-names.txt" "$work/actual-names.txt"

  mkdir -p "$work/download"
  for alias in "${aliases[@]}"; do
    cp "$artifacts/$alias" "$work/download/"
  done
  (cd "$work/download" && sha256sum -c "$manifest" >/dev/null)
}

exercise_tag() {
  local tag="$1"
  local artifacts="$TMP/$tag/release-artifacts"
  local manifest="$TMP/$tag/${PREFIX}-latest-SHA256SUMS.txt"
  local legacy_manifest="$TMP/$tag/${LEGACY_PREFIX}-latest-SHA256SUMS.txt"
  local sources=()
  local aliases=()
  local legacy_aliases=()

  for stem in "${ARTIFACT_STEMS[@]}"; do
    local path="${stem%%:*}"
    local extension="${stem#*:}"
    local dir="${path%%/*}"
    local name="${path#*/}"
    sources+=("${dir}/${PREFIX}-${name}-${tag}.${extension}")
    aliases+=("${dir}/${PREFIX}-${name}-latest.${extension}")
    legacy_aliases+=("${dir}/${LEGACY_PREFIX}-${name}-latest.${extension}")
  done

  for source in "${sources[@]}"; do
    mkdir -p "$(dirname "$artifacts/$source")"
    printf '%s\n' "$source" > "$artifacts/$source"
  done

  scripts/create_release_aliases.sh "$artifacts" "$tag" >/dev/null

  check_alias_set "$artifacts" "$manifest" "$TMP/$tag/current" \
    "${sources[@]}" "${aliases[@]}"
  check_alias_set "$artifacts" "$legacy_manifest" "$TMP/$tag/legacy" \
    "${sources[@]}" "${legacy_aliases[@]}"

  echo "ok: stable and legacy aliases derived from tag $tag"
}

exercise_tag v1.2.3
exercise_tag v0.9.4-beta.1

awk '/^      - name: /{step=($0 ~ /name: Create Release$/)} step' \
  .github/workflows/release.yml > "$TMP/create-release-step.yml"
for manifest in "${PREFIX}-latest-SHA256SUMS.txt" "${LEGACY_PREFIX}-latest-SHA256SUMS.txt"; do
  grep -qE "^[[:space:]]+${manifest//./\\.}[[:space:]]*$" "$TMP/create-release-step.yml" \
    || { echo "FAIL: the Create Release step does not publish $manifest"; exit 1; }
done
echo "ok: the Create Release step publishes both latest manifests"

EMPTY="$TMP/empty/release-artifacts"
mkdir -p "$EMPTY"
if scripts/create_release_aliases.sh "$EMPTY" v1.2.3 >/dev/null 2>&1; then
  echo "FAIL: empty artifact set was accepted"
  exit 1
fi

BARE="$TMP/bare/release-artifacts"
mkdir -p "$BARE/macos-app"
printf 'x\n' > "$BARE/macos-app/${PREFIX}-macos-1.2.3.zip"
if scripts/create_release_aliases.sh "$BARE" v1.2.3 >/dev/null 2>&1; then
  echo "FAIL: version-only artifact names were accepted for tag v1.2.3"
  exit 1
fi
echo "ok: version-only artifact names rejected"

echo "All release alias tests passed"
