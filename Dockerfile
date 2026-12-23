# check=skip=InvalidDefaultArgInFrom
################################################################
# ArangoDB packaging stage (run by GitHub Actions, build.yml).
#
# No compilation here: assembles the runtime image from the
# prebuilt dist image produced by Dockerfile.build / build-dist.yml.
#
# Follows upstream's official image (Oskar, containers/
# arangodb311alpine.docker): Alpine base, flattened, the install tree
# unpacked at /, setup script, /entrypoint.sh. The binaries are static,
# so nothing but the Alpine userland is needed at runtime.
#
#   docker build \
#     --build-arg BUILD_IMAGE=<registry>/<org>/arangodb-build:<upstream-tag>-p<sha7> \
#     --build-arg TAG=<upstream-tag> \
#     -t <registry>/<org>/arangodb:<upstream-tag>-nc<sha7> .
################################################################
# Dist image produced by Dockerfile.build (must be pullable)
ARG BUILD_IMAGE

FROM ${BUILD_IMAGE} AS dist

FROM alpine:3.24 AS base
RUN apk update --no-cache && apk upgrade --no-cache
# bash: docker-entrypoint.sh; nodejs/yarn: foxx-cli behind /usr/bin/foxx
RUN apk add --no-cache bash pwgen numactl numactl-tools nodejs yarn && \
    yarn global add foxx-cli \
      --global-folder /usr/local/share/.config/yarn/global --prefix /usr/local && \
    rm -f /usr/local/bin/foxx && \
    yarn cache clean && \
    test -x /usr/local/share/.config/yarn/global/node_modules/.bin/foxx

# Flatten: no layer keeps the outdated packages of the base image
FROM scratch
COPY --from=base / /
ENV PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
LABEL maintainer="Qubership <bot@qubership.com>"

# Upstream git tag (v-prefixed); ARANGO_VERSION drops the "v" like the official image
ARG TAG
ENV ARANGO_VERSION=${TAG#v}
ENV GLIBCXX_FORCE_NEW=1

# The install tree (usr/, etc/, var/) comes from the dist image; build-info.json moves aside
COPY --from=dist /opt/arangodb-dist/ /
COPY docker-setup.sh /setup.sh
RUN mkdir -p /opt/arangodb && mv /build-info.json /opt/arangodb/build-info.json && \
    chmod +x /setup.sh && /setup.sh && rm /setup.sh

# Adjust TZ by default since tzdata package isn't present (BTS-913)
RUN echo "UTC" > /etc/timezone

# Containers in OpenShift by default run with a random UID but with GID 0,
# and we want that they can access the database and doc directories even
# without a volume mount:
RUN chgrp 0 /var/lib/arangodb3 /var/lib/arangodb3-apps && \
    chmod 775 /var/lib/arangodb3 /var/lib/arangodb3-apps

COPY docker-entrypoint.sh /entrypoint.sh
COPY docker-foxx.sh       /usr/bin/foxx
RUN chmod +x /entrypoint.sh /usr/bin/foxx

EXPOSE 8529
ENTRYPOINT ["/entrypoint.sh"]
CMD ["arangod"]
