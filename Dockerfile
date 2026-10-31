# cn-collie — Collie (AltanS/collie) pinned release, unpacked into /opt/collie/current.
#
# The install is root-owned and outside $HOME on purpose: Collie then classifies itself
# as a "packaged" install and `collie update` refuses, which is right here — an upgrade
# is a COLLIE_VERSION bump in .env and an image rebuild (./collie.sh <name>).
# Release tarballs are glibc builds (linux-x64 / linux-arm64), hence Debian, not Alpine.
FROM debian:bookworm-slim

ARG COLLIE_VERSION
ARG TARGETARCH

# curl: healthcheck + download; git: Collie's read-only Changes view over the home mount.
RUN apt-get update \
 && apt-get install -y --no-install-recommends ca-certificates curl tar git \
 && rm -rf /var/lib/apt/lists/*

RUN set -eu; \
    case "$TARGETARCH" in \
      arm64) plat=linux-arm64 ;; \
      amd64) plat=linux-x64 ;; \
      *) echo "unsupported TARGETARCH=$TARGETARCH" >&2; exit 1 ;; \
    esac; \
    base="https://github.com/AltanS/collie/releases/download/v${COLLIE_VERSION}"; \
    tgz="collie-${COLLIE_VERSION}-${plat}.tar.gz"; \
    cd /tmp; \
    curl -fsSLO "$base/$tgz"; \
    curl -fsSLO "$base/$tgz.sha256"; \
    sha256sum -c "$tgz.sha256"; \
    mkdir -p "/opt/collie/versions/${COLLIE_VERSION}"; \
    tar -xzf "$tgz" --strip-components=1 -C "/opt/collie/versions/${COLLIE_VERSION}"; \
    ln -s "versions/${COLLIE_VERSION}" /opt/collie/current; \
    rm -f "$tgz" "$tgz.sha256"; \
    /opt/collie/current/bin/collie --version

# uid 1000 matches the owner socat gives the relayed Herdr socket (docker-compose.yml).
RUN useradd --uid 1000 --user-group --create-home --shell /usr/sbin/nologin collie \
 && mkdir -p /var/lib/collie/state /var/lib/collie/config \
 && chown -R collie:collie /var/lib/collie

ENV LANG=C.UTF-8 \
    COLLIE_PLUGIN_ROOT=/opt/collie/current \
    PATH="/opt/collie/current/bin:${PATH}"

USER collie
WORKDIR /var/lib/collie
# `_exec-bridge` runs the bridge in the foreground in this process (the systemd unit's
# ExecStart); `collie start` would look for a supervisor and `tailscale serve` instead.
ENTRYPOINT ["/opt/collie/current/bin/collie"]
CMD ["_exec-bridge"]
