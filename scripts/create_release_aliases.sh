#!/usr/bin/env bash
set -euo pipefail

if [ "$#" -ne 2 ]; then
  echo "Usage: $0 <artifact-directory> <version>" >&2
  exit 1
fi

ARTIFACTS_DIR="$1"
VERSION="$2"
[ -d "$ARTIFACTS_DIR" ] || { echo "FAIL: missing $ARTIFACTS_DIR" >&2; exit 1; }

ARTIFACTS_DIR="$(cd "$ARTIFACTS_DIR" && pwd)"
PREFIX=decaid-lab
LEGACY_PREFIX=decaid-canary
MANIFEST="$(dirname "$ARTIFACTS_DIR")/${PREFIX}-latest-SHA256SUMS.txt"
LEGACY_MANIFEST="$(dirname "$ARTIFACTS_DIR")/${LEGACY_PREFIX}-latest-SHA256SUMS.txt"
cd "$ARTIFACTS_DIR"

SOURCES=()
while IFS= read -r -d '' source; do
  SOURCES+=("$source")
done < <(find . -type f -name "*${VERSION}*" -print0 | sort -z)

[ "${#SOURCES[@]}" -gt 0 ] || {
  echo "FAIL: no versioned release artifacts found for $VERSION" >&2
  exit 1
}

make_alias() {
  cp "$1" "$2"
  cmp -s "$1" "$2" || { echo "FAIL: $2 differs from $1" >&2; exit 1; }
}

write_manifest() {
  local manifest="$1"
  shift
  for alias in "$@"; do
    sha256sum "$alias"
  done | sed 's| \./[^/]*/| |' > "$manifest"
  cat "$manifest"
}

ALIASES=()
LEGACY_ALIASES=()
for source in "${SOURCES[@]}"; do
  alias="${source/-${VERSION}/-latest}"
  make_alias "$source" "$alias"
  ALIASES+=("$alias")
  name="$(basename "$alias")"
  case "$name" in
    "${PREFIX}-"*)
      legacy="$(dirname "$alias")/${LEGACY_PREFIX}-${name#"${PREFIX}-"}"
      make_alias "$source" "$legacy"
      LEGACY_ALIASES+=("$legacy")
      ;;
  esac
done

write_manifest "$MANIFEST" "${ALIASES[@]}"
[ "${#LEGACY_ALIASES[@]}" -eq 0 ] || write_manifest "$LEGACY_MANIFEST" "${LEGACY_ALIASES[@]}"
