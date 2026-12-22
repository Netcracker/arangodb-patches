#!/usr/bin/env bash
# Validate a staged ArangoDB install tree (DESTDIR) inside a clean Alpine
# runtime (the base of the final image): layout, version, startup and a few
# basic DB operations. The binaries are static, so no extra libraries are needed.
# Usage: validate-dist.sh <dist-dir> <expected-version, e.g. 3.11.14> [expected-ipo: true|false] [expected-jemalloc: true|false]
# bash and curl must be installed (apk add bash curl numactl).
set -euo pipefail
DIST=${1:?usage: $0 <dist-dir> <expected-version>}
EXPECTED=${2:?usage: $0 <dist-dir> <expected-version>}
EXPECT_IPO=${3:-}
EXPECT_JEMALLOC=${4:-}
PORT=18529
WORK=$(mktemp -d)
pid=

fail() { echo "VALIDATION FAILED: $*" >&2; exit 1; }
cleanup() {
  [ -n "$pid" ] && kill "$pid" 2>/dev/null || true
  [ -n "$pid" ] && wait "$pid" 2>/dev/null || true
}
trap 'rc=$?; cleanup; if [ $rc -ne 0 ] && [ -f "$WORK/arangod.log" ]; then echo "--- arangod.log (tail) ---"; tail -n 60 "$WORK/arangod.log"; fi' EXIT

echo "== install layout =="
(cd "$DIST" && find . -maxdepth 3 \( -type d -o -type f -o -type l \) | sort | head -n 80)

for f in usr/sbin/arangod usr/bin/arangosh; do
  [ -x "$DIST/$f" ] || fail "missing $f"
done
# install prefix is /, so the config is expected at etc/arangodb3/arangod.conf
# (the final image's setup script edits /etc/arangodb3/arangod.conf)
[ -f "$DIST/etc/arangodb3/arangod.conf" ] || fail "missing etc/arangodb3/arangod.conf (docker-setup.sh depends on it)"
[ -d "$DIST/usr/share/arangodb3/js" ] || fail "missing usr/share/arangodb3/js (javascript startup directory)"
[ -f "$DIST/build-info.json" ] || fail "missing build-info.json"
[ -x "$DIST/usr/bin/arangodb" ] || fail "missing usr/bin/arangodb (ArangoDB Starter)"
for f in arangodump arangorestore arangoimport arangoexport arangobackup arangobench arangovpack; do
  [ -x "$DIST/usr/bin/$f" ] && echo "found usr/bin/$f" || echo "::warning::usr/bin/$f not found in dist"
done

echo "== version =="
cp -a "$DIST/." /
rm -f /build-info.json
ver=$(arangod --version)
echo "$ver"
echo "$ver" | grep -q "$EXPECTED" || fail "arangod --version does not contain $EXPECTED"
arangosh --version | head -n 3
arangodb --version || fail "the starter (arangodb) does not run"
if [ -n "$EXPECT_IPO" ]; then
  arangod --version | grep -q "^ipo: $EXPECT_IPO" || fail "arangod reports a different ipo setting than expected ($EXPECT_IPO)"
fi
if [ -n "$EXPECT_JEMALLOC" ]; then
  arangod --version | grep -q "^jemalloc: $EXPECT_JEMALLOC" || fail "arangod reports a different jemalloc setting than expected ($EXPECT_JEMALLOC)"
fi

echo "== startup and basic operations =="
mkdir -p "$WORK/data" "$WORK/apps"
arangod -c none \
  --database.directory "$WORK/data" \
  --javascript.startup-directory /usr/share/arangodb3/js \
  --javascript.app-path "$WORK/apps" \
  --server.endpoint "tcp://127.0.0.1:$PORT" \
  --server.authentication false \
  --log.file "$WORK/arangod.log" \
  --log.foreground-tty false \
  > "$WORK/stdout.log" 2>&1 &
pid=$!

base="http://127.0.0.1:$PORT"
for i in $(seq 1 120); do
  curl -fs "$base/_api/version" > "$WORK/version.json" 2>/dev/null && break
  kill -0 "$pid" 2>/dev/null || { cat "$WORK/stdout.log" || true; fail "arangod exited during startup"; }
  sleep 1
done
[ -s "$WORK/version.json" ] || fail "arangod did not answer on $base within 120s"
cat "$WORK/version.json"; echo
grep -q "\"$EXPECTED" "$WORK/version.json" || fail "_api/version does not report $EXPECTED"

curl -fs -X POST "$base/_api/collection" -d '{"name":"validate"}' > /dev/null || fail "create collection"
curl -fs -X POST "$base/_api/document/validate" -d '{"a":1}' > /dev/null || fail "insert document"
out=$(curl -fs -X POST "$base/_api/cursor" -d '{"query":"FOR d IN validate RETURN d.a"}') || fail "AQL query"
echo "$out" | grep -q '\[1\]' || fail "AQL result unexpected: $out"
echo "VALIDATION OK"
