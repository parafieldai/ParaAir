#!/bin/bash
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
products="$root/.build/xcode/Build/Products/Release"
[[ -f "$products/StreamDriveCore.o" ]] || { echo 'Build the current Core with scripts/build-app.sh first.' >&2; exit 1; }
# 10 GiB free on the volume that holds the repository is the default floor, as in
# build-app.sh. PARAAIR_MIN_FREE_GIB sets a different floor; the older CI-only
# PARAAIR_CI_MIN_FREE_GIB is honoured only when CI=true.
min_free_gib=10
if [[ -n "${PARAAIR_CI_MIN_FREE_GIB:-}" ]]; then
  if [[ "${CI:-}" != true ]]; then
    echo 'PARAAIR_CI_MIN_FREE_GIB is ignored outside CI (CI=true). Use PARAAIR_MIN_FREE_GIB instead.' >&2
  elif [[ "$PARAAIR_CI_MIN_FREE_GIB" =~ ^[0-9]{1,3}$ ]]; then
    min_free_gib=$((10#$PARAAIR_CI_MIN_FREE_GIB))
  else
    echo 'PARAAIR_CI_MIN_FREE_GIB must be a whole number of GiB from 0 to 999.' >&2; exit 1
  fi
fi
if [[ -n "${PARAAIR_MIN_FREE_GIB:-}" ]]; then
  [[ "$PARAAIR_MIN_FREE_GIB" =~ ^[0-9]{1,3}$ ]] || { echo 'PARAAIR_MIN_FREE_GIB must be a whole number of GiB from 0 to 999.' >&2; exit 1; }
  min_free_gib=$((10#$PARAAIR_MIN_FREE_GIB))
fi
free_kib=$(df -Pk "$root" | awk 'NR==2 {print $4}')
if [[ -z "$free_kib" || "$free_kib" -lt $((min_free_gib * 1024 * 1024)) ]]; then
  echo "Not building the connected smoke runner: it needs at least $min_free_gib GiB free on the volume that holds $root." >&2
  echo 'Free some space, or set PARAAIR_MIN_FREE_GIB to a lower floor.' >&2
  df -h "$root" >&2
  exit 1
fi
xcrun swiftc -parse-as-library -O -target "$(uname -m)-apple-macos26.0" \
  -sdk "$(xcrun --sdk macosx --show-sdk-path)" -module-cache-path "$root/.build/xcode/ModuleCache.noindex" \
  -I "$products" -I "$root/Sources/CSQLite" "$root/scripts/connected-smoke.swift" \
  "$products/StreamDriveCore.o" -lsqlite3 -o "$products/connected-smoke"
printf 'Built without running: %s\n' "$products/connected-smoke"
