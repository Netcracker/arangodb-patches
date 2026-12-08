# arangodb-patches

Custom ArangoDB 3.11.x (Community Edition) images for the ArangoDB operator:
upstream source at a pinned tag + our patches (security fixes, custom features).

## Layout

| Path | Purpose |
|---|---|
| `patches/` | `*.patch` applied on top of the upstream tag, in alphabetical order. Prefix names with `NNNN-` to control order. |
| `Dockerfile.build` | **Compile stage (Oskar).** Clones upstream at `TAG`, applies `patches/`, compiles with clang-16, stages the install tree in `/opt/arangodb-dist/` and writes `build-info.json`. Pushed to the registry as a slim intermediate *dist* image (install tree only, no toolchain). |
| `Dockerfile` | **Packaging stage (GitHub Actions, `build.yml`).** No compilation: assembles the runtime image from the dist image via `COPY --from`. |
| `docker-entrypoint.sh`, `docker-foxx.sh` | Runtime scripts; image layout matches the official ArangoDB image so the operator can use it as a drop-in base. |

## Build flow

1. **Patches** — add `NNNN-<name>.patch` to `patches/` and push. A patch must apply to the upstream tag with `git apply -p1`; a broken patch fails the compile stage *before* the expensive `make` step.
2. **Compile (Oskar)** — rebuild and push the dist image; needed when `patches/` or `TAG` change:
   ```bash
   docker build -f Dockerfile.build \
     --build-arg TAG=v3.11.14.6 \
     --build-arg PATCH_SET=$(git rev-parse HEAD) \
     -t <registry>/<org>/arangodb-build:v3.11.14.6-p$(git rev-parse --short=7 HEAD) .
   docker push <registry>/<org>/arangodb-build:v3.11.14.6-p<sha7>
   ```
3. **Package (GitHub Actions)** — run `build.yml` (workflow_dispatch) with `dist-image` set to the step 2 ref and the final image `tag` (e.g. `3.11.14.6-nc1a2b3c4`).

## Versioning

The custom identity is the **patch set** — the git SHA of this repo at build time.
Every commit to `patches/` is a new patch set, a new dist image and a new final tag.

- **Dist image** — `arangodb-build:<upstream-tag>-p<patch sha7>`, e.g. `arangodb-build:v3.11.14.6-p1a2b3c4` (one per (upstream tag, patch set) pair).
- **Final image** — `<upstream version>-nc<patch sha7>`, e.g. `3.11.14.6-nc1a2b3c4`.
- **Binary** — `arangod --version` / `_api/version` report the stock upstream version (`3.11.14-6`); the custom identity is carried by the image tag and `build-info.json` (deliberately no version-string changes, so nothing downstream has to parse a non-stock version).
- **Provenance** — the final image ships `/opt/arangodb/build-info.json` with upstream tag/SHA, patch set SHA and build time.

## Notes

- `TAG` must be an exact upstream git tag; upstream tags are `v`-prefixed (e.g. `v3.11.14.6`). `v3.11.14.6` is the last release of the 3.11 series — later fixes must come from `patches/`. Keep the `Dockerfile.build` default and the `build.yml` `arango-tag` default in sync.
- The packaging build pulls the dist image; keep it slim (it is, by design — toolchain and source stay in the throwaway `builder` stage).
