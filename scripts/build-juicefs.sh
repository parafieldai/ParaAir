#!/bin/bash
# Pinned source, project-private module/toolchain caches, bounded parallelism.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
REVISION=adcca1cc61bb4d668a945d64b2e176b44ac8e5b5
SHA256=2d1df6b63c23badd6a31845e2b604fe702f7cc49e1352f2f7204d2ecc48e52d9
BUILD="$ROOT/.build-native"
SOURCE="$BUILD/juicefs-$REVISION"
run_tests=0
run_race=0
for argument in "$@"; do
  case "$argument" in
    --test) run_tests=1 ;;
    --race) run_race=1 ;;
    *) echo "Usage: $0 [--test] [--race]" >&2; exit 2 ;;
  esac
done
# A full native and app build writes about 5 GiB under .build and .build-native, so
# 10 GiB free on the volume that holds the repository is the default floor.
# PARAAIR_MIN_FREE_GIB sets a different floor anywhere. PARAAIR_CI_MIN_FREE_GIB is the
# older CI-only name; it is still honoured when CI=true and ignored elsewhere.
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
free_kib=$(df -Pk "$ROOT" | awk 'NR==2 {print $4}')
if [[ -z "$free_kib" ]] || (( free_kib < min_free_gib * 1024 * 1024 )); then
  echo "Not starting the native build: it needs at least $min_free_gib GiB free on the volume that holds $ROOT." >&2
  echo 'Free some space, or set PARAAIR_MIN_FREE_GIB to a lower floor.' >&2
  df -h "$ROOT" >&2
  exit 1
fi
mkdir -p "$BUILD" "$BUILD/tmp" "$ROOT/native/lib"
export TMPDIR="$BUILD/tmp"
if [[ ! -f "$BUILD/juicefs.tar.gz" ]]; then
 curl --fail --location --retry 2 --max-time 120 --silent --show-error "https://codeload.github.com/juicedata/juicefs/tar.gz/$REVISION" -o "$BUILD/juicefs.tar.gz.partial"
 mv "$BUILD/juicefs.tar.gz.partial" "$BUILD/juicefs.tar.gz"
fi
actual=$(shasum -a 256 "$BUILD/juicefs.tar.gz" | awk '{print $1}')
[[ "$actual" == "$SHA256" ]] || { echo 'JuiceFS archive checksum mismatch' >&2; exit 1; }
if [[ ! -d "$SOURCE" ]]; then tar -xzf "$BUILD/juicefs.tar.gz" -C "$BUILD"; fi
python3 "$ROOT/scripts/patch-juicefs.py" "$SOURCE"
mkdir -p "$SOURCE/sdk/streamdrive"
cp "$ROOT/native/bridge/"*.go "$SOURCE/sdk/streamdrive/"
cp "$ROOT/native/meta_client.go" "$SOURCE/pkg/meta/streamdrive_client.go"
cp "$ROOT/native/vfs_backup.go" "$SOURCE/pkg/vfs/streamdrive_backup.go"
export GOMODCACHE="$BUILD/gomodcache" GOCACHE="$BUILD/gocache" GOPATH="$BUILD/gopath" GOTOOLCHAIN=auto CGO_ENABLED=1
# Keep Redis/SQLite/PostgreSQL metadata and S3-compatible/local object storage.
TAGS='noazure,nobos,nob2,nocifs,nocos,nodragonfly,noetcd,nogs,nohdfs,noibmcos,noks3,nonfs,noobs,nooss,noqingstor,noqiniu,nosftp,nostorj,noswift,notikv,notos,noufile,nowebdav'
# Universal by default: Apple silicon (arm64) and Intel (x86_64, GOARCH amd64). build-app.sh builds the app,
# extension, CLI and helpers for exactly the architectures this library carries (lipo -archs).
# STREAMDRIVE_NATIVE_ARCHS="arm64" builds one slice, for a faster local build.
# The deployment target matches the app's LSMinimumSystemVersion, so the library loads on macOS 15.6.
export MACOSX_DEPLOYMENT_TARGET=15.6
archs="${STREAMDRIVE_NATIVE_ARCHS:-arm64 x86_64}"
slices=()
cd "$SOURCE"
for arch in $archs; do
  case "$arch" in
    arm64) goarch=arm64 ;;
    x86_64) goarch=amd64 ;;
    *) echo "Unsupported architecture in STREAMDRIVE_NATIVE_ARCHS: $arch" >&2; exit 2 ;;
  esac
  out="$BUILD/lib-$arch/libstreamdrive.dylib"
  mkdir -p "$BUILD/lib-$arch"
  GOOS=darwin GOARCH=$goarch CC="xcrun clang -arch $arch" \
    go build -p 4 -trimpath -buildvcs=false -tags "$TAGS" -buildmode=c-shared -o "$out" ./sdk/streamdrive
  slices+=("$out")
done
rm -f "$ROOT/native/lib/libstreamdrive.dylib"
/usr/bin/lipo -create "${slices[@]}" -output "$ROOT/native/lib/libstreamdrive.dylib"
# The cgo header is the same for every 64-bit slice.
cp "${slices[0]%.dylib}.h" "$ROOT/native/lib/libstreamdrive.h"
if (( run_tests )); then
  go test -p 4 -timeout 120s -count=1 -tags "$TAGS" ./sdk/streamdrive
  # The Intel slice's tests run under Rosetta on an Apple silicon host.
  if [[ " $archs " == *" x86_64 "* && "$(uname -m)" == arm64 ]] && /usr/bin/arch -x86_64 /usr/bin/true 2>/dev/null; then
    GOARCH=amd64 CC="xcrun clang -arch x86_64" go test -p 4 -timeout 180s -count=1 -tags "$TAGS" ./sdk/streamdrive
  fi
fi
# The race run skips TestMetadataAndObjectBackupRestore: its intermittent DATA RACE is inside
# JuiceFS pkg/meta.(*dbMeta).dumpDir (pre-existing upstream), not in the bridge.
if (( run_race )); then
  go test -race -p 4 -timeout 300s -count=1 -tags "$TAGS" -skip '^TestMetadataAndObjectBackupRestore$' ./sdk/streamdrive
fi
printf 'Built %s (%s) from JuiceFS %s\n' "$ROOT/native/lib/libstreamdrive.dylib" "$(/usr/bin/lipo -archs "$ROOT/native/lib/libstreamdrive.dylib")" "$REVISION"
