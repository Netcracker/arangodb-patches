#!/usr/bin/env bash
# Build (and optionally push) the Oskar dist image for the current patch set.
# Usage: ./build-dist.sh <upstream-tag> <registry>/<org> [--push]
set -euo pipefail
TAG=${1:?usage: $0 <upstream-tag> <registry>/<org> [--push]}
REPO=${2:?usage: $0 <upstream-tag> <registry>/<org> [--push]}
cd "$(dirname "$0")"
if [ -n "$(git status --porcelain patches)" ]; then
  echo "error: uncommitted changes in patches/ - commit first so the tag matches the patch set" >&2
  exit 1
fi
SHA=$(git rev-parse HEAD)
IMAGE="$REPO/arangodb-build:$TAG-p${SHA:0:7}"
docker build -f Dockerfile.build --build-arg TAG="$TAG" --build-arg PATCH_SET="$SHA" -t "$IMAGE" .
[ "${3:-}" = "--push" ] && docker push "$IMAGE"
echo "$IMAGE"
