#!/usr/bin/env bash
# Configure, compile and install ArangoDB (patched source tree) into DESTDIR.
# Single source of truth for the compile step: used by Dockerfile.build and by
# the CI workflow (.github/workflows/compile-stage.yml).
#
# Environment:
#   TAG            upstream tag, recorded in build-info.json
#   PATCH_SET      sha of this repo, recorded in build-info.json
#   JOBS           parallel compile jobs (default: nproc)
#   BUILD_TIMEOUT  e.g. "280m"; stop make after this long (exit code 124) so a
#                  CI job can save the ccache and the next stage can continue
#   USE_IPO        0 (default) = LTO off, 1 = LTO on (slow link, high RAM)
#   USE_JEMALLOC   1 (default) = bundled jemalloc, 0 = glibc malloc
#   USE_LLD        1 (default) = link with lld, 0 = toolchain default linker
#   SRC, BUILD, DESTDIR  paths (defaults below)
#
# Exit codes: 0 = built, installed and build-info.json written;
#             124 = stopped by BUILD_TIMEOUT (intentional, nothing installed);
#             anything else = real failure.
# build-info.json is written last and only after a verified install, so its
# presence is the "build succeeded" marker.
#
# Do not use the Ninja generator: bundled libunwind uses $(MAKE).
set -euo pipefail

SRC=${SRC:-/opt/arangodb/src}
BUILD=${BUILD:-/opt/arangodb/build}
DESTDIR=${DESTDIR:-/opt/arangodb-dist}
USE_LLD=${USE_LLD:-1}
USE_IPO=${USE_IPO:-0}
USE_JEMALLOC=${USE_JEMALLOC:-1}

if [ "$USE_JEMALLOC" = "1" ]; then jemalloc_cmake=On; else jemalloc_cmake=Off; fi

if [ "$USE_IPO" = "1" ]; then ipo_cmake=On; ipo_expect=True; else ipo_cmake=Off; ipo_expect=False; fi

mkdir -p "$BUILD" "$DESTDIR"
cd "$BUILD"
rm -f "$DESTDIR/build-info.json"

linker_flags=()
if [ "$USE_LLD" = "1" ]; then
  # fail loudly if the toolchain cannot link with lld at all
  printf 'int main(void){return 0;}\n' | /usr/bin/clang-16 -fuse-ld=lld -x c - -o /tmp/lld-check
  rm -f /tmp/lld-check
  linker_flags=(-DCMAKE_EXE_LINKER_FLAGS=-fuse-ld=lld -DCMAKE_SHARED_LINKER_FLAGS=-fuse-ld=lld)
fi

# USE_IPO is defined in the upstream top-level CMakeLists.txt (AUTO|ON|OFF);
# the configure log is checked below to prove IPO ended up as requested.
cmake "$SRC" \
  -DCMAKE_C_COMPILER=/usr/bin/clang-16 \
  -DCMAKE_CXX_COMPILER=/usr/bin/clang++-16 \
  -DCMAKE_C_COMPILER_LAUNCHER=ccache \
  -DCMAKE_CXX_COMPILER_LAUNCHER=ccache \
  -DCMAKE_INSTALL_PREFIX=/usr \
  -DCMAKE_BUILD_TYPE=Release \
  -DUSE_FAIL_ON_WARNINGS=off \
  -DUSE_GOOGLE_TESTS=off \
  -DUSE_MAINTAINER_MODE=off \
  -DUSE_JEMALLOC=$jemalloc_cmake \
  -DUSE_IPO=$ipo_cmake \
  ${linker_flags[@]+"${linker_flags[@]}"} \
  -DCMAKE_C_FLAGS='-w -g0 -std=c11 -fopenmp' \
  -DCMAKE_CXX_FLAGS='-w -g0 -std=c++17 -fopenmp' 2>&1 | tee cmake-configure.log

grep -q "IPO_ENABLED: $ipo_expect" cmake-configure.log || {
  echo "build-arangodb: CMake did not configure IPO_ENABLED: $ipo_expect" >&2
  exit 1
}

wrapper=()
if [ -n "${BUILD_TIMEOUT:-}" ]; then
  wrapper=(timeout "$BUILD_TIMEOUT")
fi

rc=0
${wrapper[@]+"${wrapper[@]}"} make -j"${JOBS:-$(nproc)}" install DESTDIR="$DESTDIR" || rc=$?

ccache -s || true

if [ "$rc" -ne 0 ]; then
  if [ "$rc" -eq 124 ]; then
    echo "build-arangodb: stopped by BUILD_TIMEOUT=${BUILD_TIMEOUT}; ccache keeps finished work, the next stage continues" >&2
  else
    echo "build-arangodb: make failed with exit code $rc" >&2
  fi
  exit "$rc"
fi

# Verify the install layout before declaring success
for f in usr/sbin/arangod usr/bin/arangosh; do
  [ -x "$DESTDIR/$f" ] || { echo "build-arangodb: missing $DESTDIR/$f after install" >&2; exit 1; }
done

# Strip binaries/libs (smaller dist image); a strip failure is only a warning
while IFS= read -r -d '' f; do
  if [ "$(head -c4 "$f" | tail -c3)" = "ELF" ]; then
    strip --strip-unneeded "$f" || echo "build-arangodb: warning: could not strip $f" >&2
  fi
done < <(find "$DESTDIR" -type f \( -perm -u+x -o -name '*.so*' \) -print0)

# Record build info (written last = success marker)
UPSTREAM_SHA=$(git -C "$SRC" rev-parse HEAD) \
BUILT_AT=$(date -u +%Y-%m-%dT%H:%M:%SZ) \
CLANG_VERSION=$(/usr/bin/clang-16 --version | head -n1) \
CMAKE_VERSION=$(cmake --version | head -n1) \
LINKER=$([ "$USE_LLD" = "1" ] && echo lld || echo default) \
IPO=$ipo_expect \
JEMALLOC=$([ "$USE_JEMALLOC" = "1" ] && echo true || echo false) \
python3 - "$DESTDIR/build-info.json" <<'PY'
import json, os, sys
info = {
    "upstreamTag": os.environ.get("TAG", "unknown"),
    "upstreamSha": os.environ["UPSTREAM_SHA"],
    "patchSet": os.environ.get("PATCH_SET", "unknown"),
    "builtAt": os.environ["BUILT_AT"],
    "toolchain": {
        "compiler": os.environ["CLANG_VERSION"],
        "cmake": os.environ["CMAKE_VERSION"],
        "linker": os.environ["LINKER"],
        "ipo": os.environ["IPO"] == "True",
        "jemalloc": os.environ["JEMALLOC"] == "true",
    },
}
with open(sys.argv[1], "w") as f:
    json.dump(info, f, indent=2)
    f.write("\n")
PY
