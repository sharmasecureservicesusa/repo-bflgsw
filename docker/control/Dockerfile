# syntax=docker/dockerfile:1

# =============================================================================
# plexkubedev control sidecar: Debian SSH box with rclone CLI + Tailscale.
#
# Runs as a PRIVILEGED sidecar next to Plex. Operators reach it over the
# tailnet with `tailscale ssh root@<hostname>` and use rclone to move files
# manually between the teldrive remote (Telegram-backed drive) and the Mega
# S4 media bucket. authorized_keys are seeded from the configured Launchpad /
# GitHub accounts at startup.
# =============================================================================

FROM debian:12-slim

# tgdrive/rclone fork (native `teldrive` backend, not present in stock rclone).
# Pinned release + sha256 verification (same artifact as the storage sidecar).
ARG RCLONE_FORK_VERSION=1.76.1
ARG RCLONE_FORK_SHA256=37aae7e377518a2a68e2ccdd67a5d59342b06724e37abb5b4556097a403f28f6

LABEL org.opencontainers.image.title="plexkubedev-control-sidecar" \
      org.opencontainers.image.description="Plex Media Server control sidecar: SSH + rclone (teldrive backend) + Tailscale for manual data moves" \
      org.opencontainers.image.authors="sharmasecureservicesusa" \
      org.opencontainers.image.source="https://github.com/sharmasecureservicesusa/repo-bflgsw" \
      org.opencontainers.image.licenses="MIT"

# Runtime deps:
#   bash, curl, unzip      : entrypoint + key fetching + fork archive
#   ca-certificates, gnupg : TLS + Tailscale repo keyring
#   openssh-server/client  : the SSH service (client for tailscale ssh checks)
#   rclone                 : stock rclone (kept at /usr/bin; the fork shadows it)
#   procps, psmisc         : pgrep/pkill for the supervisor and probes
#   iputils-ping           : connectivity debugging inside the pod
RUN apt-get update \
    && apt-get install -y --no-install-recommends \
        bash ca-certificates curl unzip gnupg \
        openssh-server openssh-client rclone \
        procps psmisc iputils-ping \
    && rm -rf /var/lib/apt/lists/*

# Tailscale from the official Debian repo (bookworm)
RUN curl -fsSL https://pkgs.tailscale.com/stable/debian/bookworm.noarmor.gpg \
      -o /usr/share/keyrings/tailscale-archive-keyring.gpg \
    && curl -fsSL https://pkgs.tailscale.com/stable/debian/bookworm.tailscale-keyring.list \
      -o /etc/apt/sources.list.d/tailscale-keyring.list \
    && apt-get update \
    && apt-get install -y --no-install-recommends tailscale \
    && rm -rf /var/lib/apt/lists/*

# tgdrive/rclone fork -> /usr/local/bin/rclone-teldrive, symlinked as the
# default `rclone`. It is a full newer rclone, so it drives BOTH remotes;
# Debian's stock /usr/bin/rclone stays for comparison.
RUN curl -fsSLo /tmp/rclone-fork.zip \
      "https://github.com/tgdrive/rclone/releases/download/v${RCLONE_FORK_VERSION}/rclone-v${RCLONE_FORK_VERSION}-linux-amd64.zip" \
    && echo "${RCLONE_FORK_SHA256}  /tmp/rclone-fork.zip" | sha256sum -c - \
    && unzip -j /tmp/rclone-fork.zip "*/rclone" -d /out \
    && install -m 0755 /out/rclone /usr/local/bin/rclone-teldrive \
    && ln -sf rclone-teldrive /usr/local/bin/rclone \
    && rm -f /tmp/rclone-fork.zip

COPY docker/control/entrypoint.sh /usr/local/bin/entrypoint.sh
COPY docker/control/probe.sh /usr/local/bin/probe.sh

RUN chmod 0755 /usr/local/bin/entrypoint.sh /usr/local/bin/probe.sh \
    && mkdir -p /run/sshd /root/.ssh /root/.config/rclone /var/lib/tailscale \
    && chmod 0700 /root/.ssh /root/.config/rclone

EXPOSE 22

ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
