# arangodb-patches

Custom ArangoDB 3.11.x (Community Edition) images for the ArangoDB operator:
upstream source at a pinned tag + our patches (security fixes, custom features).

## Layout

| Path | Purpose |
|---|---|
| `patches/` | `*.patch` applied on top of the upstream tag, in alphabetical order. Prefix names with `NNNN-` to control order. |
| `Dockerfile.build` | **Compile stage.** Uses upstream's pinned 3.11 build image (`arangodb/ubuntubuildarangodb-311`, by digest: Ubuntu 24.04, clang 16, static glibc, static OpenSSL 3.5). Clones upstream at `TAG`, applies `patches/`, builds **static** executables, stages the install tree in `/opt/arangodb-dist/` and writes `build-info.json`. Pushed to the registry as a slim intermediate *dist* image (install tree only, no toolchain). |
| `build-arangodb.sh` | The compile commands (cmake + make + `build-info.json`), shared by `Dockerfile.build` and CI. Do not switch to the Ninja generator (bundled libunwind uses `$(MAKE)`). |
| `.github/workflows/build-dist.yml`, `compile-stage.yml`, `build.config`, `validate-dist.sh` | **Compile on GitHub-hosted runners.** Four sequential time-limited stages sharing ccache; the stage that finishes validates the build and pushes the dist image to ghcr.io. See "Compiling on GitHub Actions". |
| `Dockerfile`, `docker-setup.sh` | **Packaging stage (`build.yml`).** No compilation: assembles an Alpine runtime image like upstream's official image (flattened, install tree unpacked at `/`, setup script, `/entrypoint.sh`) from the dist image via `COPY --from`. |
| `docker-entrypoint.sh`, `docker-foxx.sh` | Runtime scripts (ours: bash entrypoint with OpenShift uid handling; `foxx` wrapper around foxx-cli). |

## Parity with the official 3.11.14 image

Recipe source: upstream's Oskar, branch `release/arangodb-3.11.14` (`scripts/buildArangoDB311.fish`, `containers/arangodb311alpine.docker`).

| | Official | This repo |
|---|---|---|
| Build image | `arangodb/ubuntubuildarangodb-311:12-x86_64` | same, pinned by digest |
| Compiler / linker | clang 16.0.6, lld | same |
| Executables | static (`STATIC_EXECUTABLES=On`), prefix `/` | same; the build fails if `arangod` is dynamic |
| Edition | Community and Enterprise | Community only |
| LTO / jemalloc | on (IPO AUTO, jemalloc On) | on (fixed in `build-arangodb.sh`; validation fails if `arangod --version` does not report `ipo: true` and `jemalloc: true`) |
| Target architecture | `DEFAULT_ARCHITECTURE` from upstream `VERSIONS` | same (read at build time) |
| Build type | `RelWithDebInfo`, `-g1` minimal debug info; every executable but `arangod` stripped | same (`USE_MINIMAL_DEBUGINFO=On`); `arangod` is about 160 MB because it keeps the debug info |
| Runtime base | Alpine, flattened, `ENV GLIBCXX_FORCE_NEW=1`, no `VOLUME`, no `arangodb` user | same |
| Entrypoint | upstream `entrypoint.sh` (`#!/bin/sh`) | our `docker-entrypoint.sh` (needs bash, installed) |
| Extras in the install tarball | ArangoDB starter (`/usr/bin/arangodb`), rclone | starter, same revision (`STARTER_REV` in upstream's `VERSIONS`), downloaded at build time; rclone not included (Hot Backup is Enterprise-only) |
| Runtime packages | `pwgen numactl numactl-tools` (and foxx-cli in older images) | those plus `bash`, `nodejs`, `yarn`, foxx-cli |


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
3. **Package (GitHub Actions)** - done automatically after a successful compile on `buildImage` (`package` job in `build-dist.yml` calls `build.yml`); or run `build.yml` (workflow_dispatch) with `dist-image` set to the step 2 ref and the final image `tag` (the `IMAGE_VERSION` from `build.config`, e.g. `3.11.14.7`).

## Compiling on GitHub Actions (from the `buildImage` branch)

Everything runs from `buildImage`; nothing has to exist on `main` and no admin rights are needed.
`build-dist.yml` has a `push` trigger (the workflow file at the pushed commit is used) and calls
`compile-stage.yml` by relative path, so the whole chain is resolved from the same commit.

### Start a build

Edit `build.config` and push to `buildImage` (the push must change one of: `build.config`, `patches/**`,
`Dockerfile.build`, `build-arangodb.sh`, `validate-dist.sh`, or the two workflow files):

```
ARANGO_TAG=v3.11.14.6   # exact upstream tag
BUILD_TIMEOUT=60m       # per stage; 60m for first tests, 280m recommended for real builds (max 310m)
BUILD_JOBS=4            # clamped to runner CPUs and RAM/3 GB
IMAGE_VERSION=3.11.14.7 # release version of the final image; bump by hand
```

```bash
git commit -am "build: start compile"        # or any change under the paths above
git push origin buildImage
gh run list --workflow build-dist.yml --branch buildImage
gh run watch                                   # follow the run
```

`workflow_dispatch` (inputs `arango-tag`, `build-timeout`) also exists, but GitHub only offers it once the file is on the default branch.

### How the four stages work

`config` -> `stage1` -> `stage2` -> `stage3` -> `stage4`, each stage a separate job on a **fresh** `ubuntu-24.04` runner:

| Result of a stage (make exit code) | Effect |
|---|---|
| `0` build finished | install verified, `build-info.json` written, dist validated (`validate-dist.sh`), image pushed; later stages are skipped |
| `124` stopped by `BUILD_TIMEOUT` | intentional; ccache is saved; the next stage starts |
| anything else | job fails; nothing is published; ccache is still saved |
| `124` in stage 4 | run fails with "build incomplete"; ccache is saved |

Only ccache survives between stages. The CMake build directory (`~/arangodb-ci/build`) is **not** persisted, so every stage re-runs
`cmake` and `make` and ccache supplies the already-compiled objects; objects are replayed from cache, not rebuilt.
A dist image is never pushed unless make exited 0, the install tree was verified, and validation passed.

### ccache

- Key: `ccache-<upstream commit, 12 chars>-<hash of Dockerfile.build + build-arangodb.sh>-s<stage>-<run id>-<attempt>`;
  restore uses the prefix without the last part, i.e. the newest cache for the same source revision and build recipe.
  Patches are not in the key (ccache is content-addressed).
- Max size `CCACHE_MAXSIZE=6G`, compression on (level 6). Stage N > 1 fails fast if it finds no ccache at all.
- Saved after every stage, also after a timeout or a failure. Old caches are not deleted by the workflow; GitHub evicts the least recently used
  entries when the 10 GB per-repo quota is exceeded, and entries unused for 7 days.
- Every stage prints `ccache -s` after the restore and after the compile (also in the job summary).
  If "cache size" sits at the 6 GB maximum while the build is still unfinished, ccache is evicting objects and later stages may not converge.

### Inspect progress and diagnose disk exhaustion

```bash
gh run view <run-id>                       # stage results
gh run view <run-id> --log --job <job-id>  # full log of one stage
gh cache list --key ccache-                # saved ccache entries and sizes
```

Each stage has a "Diagnostics" step (runs even after failure or timeout) with `df -h`, `df -i`, `du` of the build dir, dist and ccache,
`docker system df` and `ccache -s`. The "Check disk and choose parallelism" step prints free disk, CPUs and RAM and fails below 30 GB free. "No space left on device" in the compile log: compare these numbers, or reduce `BUILD_JOBS`.

### Find the dist image and package the final image

The finishing stage prints the image and the exact packaging command in its job summary. The image is
`ghcr.io/<owner-lowercase>/arangodb-build:<tag>-p<7-char commit sha>` (Packages tab of the repo/org, or `docker pull` it).

```bash
gh workflow run build.yml --ref buildImage \
  -f arango-tag=v3.11.14.6 \
  -f dist-image=ghcr.io/<owner>/arangodb-build:v3.11.14.6-p<sha7> \
  -f tag=<IMAGE_VERSION> -f custom-image-name=arangodb
```

`build.yml` already exists on `main`, so GitHub runs the `buildImage` version of it with `--ref buildImage` (or "Use workflow from: buildImage" in the UI).
It first checks that the dist image can be pulled and contains `usr/sbin/arangod` and `build-info.json`.

### Restart an incomplete or failed build

- Final stage ended with "build incomplete" or a stage failed: **Re-run failed jobs** on the run (the cache from the previous stages is restored), or push again.
- A new run restores the newest cache for the same upstream commit and recipe, so work is kept as long as it was used within 7 days and was not evicted.
- Changing `Dockerfile.build` or `build-arangodb.sh` changes the cache key prefix: the first run after that starts cold.

### Required GitHub permissions (no admin needed)

- Workflows: `contents: read`, `packages: write` (declared in the workflows; the default `GITHUB_TOKEN` is used).
- If the org restricts the default token to read-only, the workflow-level `permissions:` block above is what grants `packages: write` for these jobs;
  an org policy that forbids it, or an existing package that does not grant this repo write access, can still make the push fail -
  that is reported as a failed "Package and push dist image" step. The image carries `org.opencontainers.image.source`, which links a newly created package to this repo.
- `actions: write` is **not** required.

### Limits

- A runner needs about 30 GB free disk and 3 GB RAM per compile job; 6 h per job. A standard GitHub-hosted runner for a public repo has 4 vCPU and 16 GB RAM; the disk size depends on the runner (the last run showed 145 GB).
- Actions cache: 10 GB per repo; the ccache for this build must stay below that (and below `CCACHE_MAXSIZE`).
- Not measured yet: build tree size, ccache size for a full build and total stages needed. Read them from the first run's diagnostics.

## Versioning

The custom identity is the **patch set** — the git SHA of this repo at build time.
Every commit to `patches/` is a new patch set, a new dist image and a new final tag.

- **Dist image** — `arangodb-build:<upstream-tag>-p<patch sha7>`, e.g. `arangodb-build:v3.11.14.6-p1a2b3c4` (one per (upstream tag, patch set) pair).
- **Final image** — on `main`: `IMAGE_VERSION` from `build.config` (e.g. `3.11.14.7`, one more than the upstream `3.11.14.6`) **only when the push edits that line**; any other push to `main` publishes `<IMAGE_VERSION>-main-<sha7>`. Every other branch, including `buildImage`, publishes `<branch>-<sha7>` (e.g. `buildImage-3989f5e`; characters not allowed in a tag become `-`). So a dev run never overwrites a release tag. Bump `IMAGE_VERSION` for each release; pushing the same value in a later edit would overwrite that tag.
- **Binary** — `arangod --version` / `_api/version` report the stock upstream version (`3.11.14-6`); the custom identity is carried by the image tag and `build-info.json` (deliberately no version-string changes, so nothing downstream has to parse a non-stock version).
- **Provenance** — the final image ships `/opt/arangodb/build-info.json` with upstream tag/SHA, patch set SHA and build time.

## Notes

- `TAG` must be an exact upstream git tag; upstream tags are `v`-prefixed (e.g. `v3.11.14.6`). `v3.11.14.6` is the last release of the 3.11 series — later fixes must come from `patches/`. Keep the `Dockerfile.build` default and the `build.yml` `arango-tag` default in sync.
- The packaging build pulls the dist image; keep it slim (it is, by design — toolchain and source stay in the throwaway `builder` stage).
