################################################################
# ArangoDB packaging stage (run by GitHub Actions, build.yml).
#
# No compilation here: assembles the runtime image from the
# prebuilt dist image produced by Dockerfile.build (Oskar).
#
#   docker build \
#     --build-arg BUILD_IMAGE=<registry>/<org>/arangodb-build:<upstream-tag>-p<sha7> \
#     --build-arg TAG=<upstream-tag> \
#     -t <registry>/<org>/arangodb-source:<upstream-tag>-nc<sha7> .
################################################################
# Dist image produced by Dockerfile.build (must be pullable)
ARG BUILD_IMAGE

FROM ${BUILD_IMAGE} AS dist

FROM debian:12-slim
LABEL maintainer="Qubership <bot@qubership.com>"

# Upstream git tag (v-prefixed); ARANGO_VERSION drops the "v" like the official image
ARG TAG
ENV ARANGO_VERSION=${TAG#v}
ENV PATH="/usr/sbin:/usr/bin:/usr/local/sbin:/usr/local/bin:$PATH"
ENV GLIBCXX_FORCE_NEW=1

# 1. Install runtime dependencies
RUN apt-get update && apt-get install --no-install-recommends -y \
  bash gnupg pwgen binutils numactl libssl3 libatomic1 libomp5 nodejs npm && \
  npm install -g yarn && \
  yarn global add foxx-cli && \
  apt-get clean && rm -rf /var/lib/apt/lists/**

# 2. Create the arangodb user and group
RUN groupadd --system arangodb && \
    useradd --system --gid arangodb --home-dir /var/lib/arangodb3 --shell /bin/false arangodb

# 3. Copy the installed binaries from the dist image
COPY --from=dist /opt/arangodb-dist/usr /usr
COPY --from=dist /opt/arangodb-dist/build-info.json /opt/arangodb/build-info.json

# 4. Ensure symlinks and configuration are in place
RUN mkdir -p /etc/arangodb3 && \
    ln -sf /usr/etc/arangodb3/arangod.conf /etc/arangodb3/arangod.conf && \
    ln -sf /usr/sbin/arangod /usr/bin/arangod

# 5. Permissions and volumes
RUN mkdir -p /var/lib/arangodb3 /var/lib/arangodb3-apps /var/log/arangodb3 && \
    chgrp -R 0 /var/lib/arangodb3 /var/lib/arangodb3-apps /var/log/arangodb3 && \
    chmod -R 775 /var/lib/arangodb3 /var/lib/arangodb3-apps /var/log/arangodb3 && \
    echo "UTC" > /etc/timezone

VOLUME ["/var/lib/arangodb3", "/var/lib/arangodb3-apps"]

# 6. Entrypoint
COPY docker-entrypoint.sh /entrypoint.sh
COPY docker-foxx.sh       /usr/bin/foxx
RUN chmod +x /entrypoint.sh /usr/bin/foxx

EXPOSE 8529
ENTRYPOINT ["/entrypoint.sh"]
CMD ["arangod"]
