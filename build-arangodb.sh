#!/usr/bin/env bash
# Configure, compile and install ArangoDB (patched source tree) into DESTDIR.
# Single source of truth for the compile step: used by Dockerfile.build and by
# the CI workflow (.github/workflows/build-dist.yml).
#
# Environment:
#   TAG            upstream tag, recorded in build-info.json
#   PATCH_SET      sha of this repo, recorded in build-info.json
#   JOBS           parallel compile jobs (default: nproc)
#   BUILD_TIMEOUT  e.g. "300m"; stop make after this long (exit code 124) so a
#                  CI job can save the ccache and be re-run to continue
#   SRC, BUILD, DESTDIR  paths (defaults below)
#
# Do not use the Ninja generator: bundled libunwind uses $(MAKE).
set -euo pipefail

SRC=${SRC:-/opt/arangodb/src}
BUILD=${BUILD:-/opt/arangodb/build}
DESTDIR=${DESTDIR:-/opt/arangodb-dist}

mkdir -p "$BUILD"
cd "$BUILD"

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
  -DUSE_JEMALLOC=Off \
  -DUSE_IPO=Off \
  -DCMAKE_EXE_LINKER_FLAGS='-fuse-ld=lld' \
  -DCMAKE_SHARED_LINKER_FLAGS='-fuse-ld=lld' \
  -DCMAKE_C_FLAGS='-w -g0 -std=c11 -fopenmp' \
  -DCMAKE_CXX_FLAGS='-w -g0 -std=c++17 -fopenmp'

wrapper=()
if [ -n "${BUILD_TIMEOUT:-}" ]; then
  wrapper=(timeout "$BUILD_TIMEOUT")
fi

rc=0
${wrapper[@]+"${wrapper[@]}"} make -j"${JOBS:-$(nproc)}" install DESTDIR="$DESTDIR" || rc=$?

ccache -s || true

if [ "$rc" -ne 0 ]; then
  if [ "$rc" -eq 124 ]; then
    echo "build-arangodb: stopped by BUILD_TIMEOUT=${BUILD_TIMEOUT}; ccache keeps finished work, re-run to continue" >&2
  fi
  exit "$rc"
fi

find "$DESTDIR" -type f \( -perm -u+x -o -name '*.so*' \) -exec sh -c \
  '[ "$(head -c4 "$1" | tail -c3)" = ELF ] && strip --strip-unneeded "$1"' _ {} \; 2>/dev/null || true

# Record build info (upstream tag/sha, patch set, time)
printf '{"upstreamTag":"%s","upstreamSha":"%s","patchSet":"%s","builtAt":"%s"}\n' \
  "${TAG:-unknown}" "$(git -C "$SRC" rev-parse HEAD)" "${PATCH_SET:-unknown}" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
  > "$DESTDIR/build-info.json"
