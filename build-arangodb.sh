#!/usr/bin/env bash
# Configure, compile and install ArangoDB (patched source tree) into DESTDIR.
# Single source of truth for the compile step: used by Dockerfile.build and by
# the CI workflow (.github/workflows/compile-stage.yml).
#
# The configuration follows upstream's Oskar recipe for 3.11 (scripts/
# buildArangoDB311.fish): static executables, install prefix /, clang + lld,
# static OpenSSL from /opt, Community edition, tests off, TARGET_ARCHITECTURE
# from the source tree's VERSIONS file. Deliberate deviations from upstream:
#   - CMAKE_BUILD_TYPE=Release (no debug info, -fomit-frame-pointer) instead of
#     RelWithDebInfo with -g1 (USE_MINIMAL_DEBUGINFO)
#   - ccache is used through CMAKE_<LANG>_COMPILER_LAUNCHER
#
# Environment:
#   TAG            upstream tag, recorded in build-info.json
#   PATCH_SET      sha of this repo, recorded in build-info.json
#   JOBS           parallel compile jobs (default: nproc)
#   BUILD_TIMEOUT  e.g. "280m"; stop make after this long (exit code 124) so a
#                  CI job can save the ccache and the next stage can continue
#   USE_IPO        1 (default) = LTO on, as upstream (IPO AUTO -> On for Release);
#                  0 = LTO off
#   USE_JEMALLOC   1 (default) = bundled jemalloc, as upstream; 0 = glibc malloc
#   USE_LLD        1 (default) = link with lld, as upstream; 0 = default linker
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
USE_IPO=${USE_IPO:-1}
USE_JEMALLOC=${USE_JEMALLOC:-1}
BUILD_TYPE=Release

if [ "$USE_IPO" = "1" ]; then ipo_cmake=On; ipo_expect=True; else ipo_cmake=Off; ipo_expect=False; fi
if [ "$USE_JEMALLOC" = "1" ]; then jemalloc_cmake=On; else jemalloc_cmake=Off; fi

# upstream's target architecture for release builds (VERSIONS: DEFAULT_ARCHITECTURE)
arch=$(awk '$1=="DEFAULT_ARCHITECTURE" {gsub(/"/,"",$2); print $2}' "$SRC/VERSIONS" 2>/dev/null || true)
arch=${arch:-sandy-bridge}

mkdir -p "$BUILD" "$DESTDIR"
cd "$BUILD"
rm -f "$DESTDIR/build-info.json"

linker_flags="-Wl,--build-id=sha1 -fno-stack-protector"
shared_linker_flags=""
if [ "$USE_LLD" = "1" ]; then
  # fail loudly if the toolchain cannot link with lld at all
  printf 'int main(void){return 0;}\n' | /usr/bin/clang -fuse-ld=lld -x c - -o /tmp/lld-check
  rm -f /tmp/lld-check
  linker_flags="$linker_flags -fuse-ld=lld"
  shared_linker_flags="-fuse-ld=lld"
fi

cmake "$SRC" \
  -DCMAKE_C_COMPILER=/usr/bin/clang \
  -DCMAKE_CXX_COMPILER=/usr/bin/clang++ \
  -DCMAKE_C_COMPILER_LAUNCHER=ccache \
  -DCMAKE_CXX_COMPILER_LAUNCHER=ccache \
  -DCMAKE_BUILD_TYPE=$BUILD_TYPE \
  -DCMAKE_INSTALL_PREFIX=/ \
  -DSTATIC_EXECUTABLES=On \
  -DUSE_ENTERPRISE=Off \
  -DUSE_MAINTAINER_MODE=Off \
  -DUSE_CATCH_TESTS=Off \
  -DUSE_GOOGLE_TESTS=Off \
  -DCMAKE_LIBRARY_PATH="/opt/lib64;/opt/lib" \
  -DOPENSSL_ROOT_DIR=/opt \
  -DTARGET_ARCHITECTURE="$arch" \
  -DUSE_IPO=$ipo_cmake \
  -DUSE_JEMALLOC=$jemalloc_cmake \
  -DCMAKE_EXE_LINKER_FLAGS="$linker_flags" \
  -DCMAKE_SHARED_LINKER_FLAGS="$shared_linker_flags" \
  -DCMAKE_C_FLAGS="-fno-stack-protector" \
  -DCMAKE_CXX_FLAGS="-fno-stack-protector" 2>&1 | tee cmake-configure.log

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

# The official binaries are static executables; refuse to publish anything else
if ldd "$DESTDIR/usr/sbin/arangod" >/dev/null 2>&1; then
  echo "build-arangodb: arangod is dynamically linked, expected a static executable" >&2
  ldd "$DESTDIR/usr/sbin/arangod" >&2 || true
  exit 1
fi

# Checksums of the installed JS files (as upstream's build does)
jsdir="$DESTDIR/usr/share/arangodb3/js"
if [ -d "$jsdir" ]; then
  (cd "$jsdir" && rm -f JS_FILES.txt JS_SHA1SUM.txt \
    && find . -type f | sort | xargs sha1sum > JS_FILES.txt \
    && sha1sum JS_FILES.txt > JS_SHA1SUM.txt \
    && rm -f JS_FILES.txt)
fi

# Strip the executables like upstream's installTargets does
strip "$DESTDIR/usr/sbin/arangod"
for f in arangoimport arangosh arangovpack arangoexport arangobench arangodump arangorestore arangobackup; do
  if [ -f "$DESTDIR/usr/bin/$f" ]; then strip "$DESTDIR/usr/bin/$f"; fi
done

# ArangoDB Starter: a separate project, shipped in the official install tree
# (upstream's Oskar downloads it, revision pinned in VERSIONS: STARTER_REV).
starter_rev=$(awk '$1=="STARTER_REV" {gsub(/"/,"",$2); print $2}' "$SRC/VERSIONS" 2>/dev/null || true)
[ -n "$starter_rev" ] || { echo "build-arangodb: STARTER_REV not found in $SRC/VERSIONS" >&2; exit 1; }
starter_url="https://github.com/arangodb-helper/arangodb/releases/download/${starter_rev}/arangodb-linux-amd64"
echo "build-arangodb: downloading starter ${starter_rev} from ${starter_url}"
curl -fsSL --retry 5 --retry-delay 5 -o "$DESTDIR/usr/bin/arangodb" "$starter_url" \
  || { echo "build-arangodb: cannot download the starter" >&2; exit 1; }
chmod 755 "$DESTDIR/usr/bin/arangodb"
[ "$(stat -c %s "$DESTDIR/usr/bin/arangodb")" -gt 1000000 ] \
  || { echo "build-arangodb: downloaded starter is too small" >&2; exit 1; }
"$DESTDIR/usr/bin/arangodb" --version

# Record build info (written last = success marker)
UPSTREAM_SHA=$(git -C "$SRC" rev-parse HEAD) \
BUILT_AT=$(date -u +%Y-%m-%dT%H:%M:%SZ) \
CLANG_VERSION=$(/usr/bin/clang --version | head -n1) \
CMAKE_VERSION=$(cmake --version | head -n1) \
LINKER=$([ "$USE_LLD" = "1" ] && echo lld || echo default) \
STARTER_REV=$starter_rev \
IPO=$ipo_expect \
JEMALLOC=$([ "$USE_JEMALLOC" = "1" ] && echo true || echo false) \
ARCH_TARGET=$arch \
BUILD_TYPE=$BUILD_TYPE \
python3 - "$DESTDIR/build-info.json" <<'PY'
import json, os, sys
info = {
    "upstreamTag": os.environ.get("TAG", "unknown"),
    "upstreamSha": os.environ["UPSTREAM_SHA"],
    "patchSet": os.environ.get("PATCH_SET", "unknown"),
    "builtAt": os.environ["BUILT_AT"],
    "buildImage": os.environ.get("BUILD_BASE_IMAGE", "unknown"),
    "starter": os.environ["STARTER_REV"],
    "toolchain": {
        "compiler": os.environ["CLANG_VERSION"],
        "cmake": os.environ["CMAKE_VERSION"],
        "linker": os.environ["LINKER"],
        "buildType": os.environ["BUILD_TYPE"],
        "targetArchitecture": os.environ["ARCH_TARGET"],
        "static": True,
        "ipo": os.environ["IPO"] == "True",
        "jemalloc": os.environ["JEMALLOC"] == "true",
    },
}
with open(sys.argv[1], "w") as f:
    json.dump(info, f, indent=2)
    f.write("\n")
PY
