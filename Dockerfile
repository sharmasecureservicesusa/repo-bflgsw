# syntax=docker/dockerfile:1

# =============================================================================
# plexkubedev storage sidecar: rclone VFS mount (MEGA S4) + MergerFS unified
# media layer for the Plex Media Server pod.
#
# Runs as a PRIVILEGED sidecar in Kubernetes with mountPropagation: Bidirectional.
# Runs as root by default: FUSE mounting (rclone/mergerfs) with mount propagation
# requires root; credentials are injected via environment (no config files).
# =============================================================================

# Stage 1: upstream, statically-linked rclone binary (pinned for reproducible builds)
FROM rclone/rclone:1.68.2 AS rclone-bin

# Stage 1b: tgdrive/rclone fork — required for the native `teldrive` backend
# (not present in stock rclone). Pinned release + sha256 verification.
FROM alpine:3.21 AS rclone-teldrive-bin
RUN apk --no-cache add unzip \
    && wget -qO /tmp/rclone-teldrive.zip https://github.com/tgdrive/rclone/releases/download/v1.76.1/rclone-v1.76.1-linux-amd64.zip \
    && echo "37aae7e377518a2a68e2ccdd67a5d59342b06724e37abb5b4556097a403f28f6  /tmp/rclone-teldrive.zip" | sha256sum -c - \
    && unzip -j /tmp/rclone-teldrive.zip "*/rclone" -d /out \
    && rm -f /tmp/rclone-teldrive.zip

# Stage 2: hardened runtime
FROM alpine:3.21 AS final

LABEL org.opencontainers.image.title="plexkubedev-storage-sidecar" \
      org.opencontainers.image.description="Plex Media Server storage sidecar: rclone VFS mount (S3-compatible object storage) + MergerFS unified layer" \
      org.opencontainers.image.authors="sharmasecureservicesusa" \
      org.opencontainers.image.source="https://github.com/sharmasecureservicesusa/repo-bflgsw" \
      org.opencontainers.image.licenses="MIT"

# Runtime deps:
#   ca-certificates : TLS for S4/S3 endpoints
#   fuse3           : FUSE3 support incl. fusermount3
#   tzdata          : timezone data
#   wget            : healthcheck against rclone metrics endpoint
RUN apk --no-cache add ca-certificates fuse3 tzdata wget

# MergerFS: Alpine 3.21 has no mergerfs package, so install the upstream static
# build (no libfuse3 runtime dependency). Pinned release + sha256 verification.
RUN wget -qO /tmp/mergerfs.tgz https://github.com/trapexit/mergerfs/releases/download/2.42.0/mergerfs-2.42.0-static-linux_amd64.tar.gz \
    && echo "0cf8692e1687c8a1140c714966c6f5f4b498a1537f1a0bef5665082ecb35fc12  /tmp/mergerfs.tgz" | sha256sum -c - \
    && tar -xzf /tmp/mergerfs.tgz -C / usr sbin \
    && rm -f /tmp/mergerfs.tgz \
    && chmod 0755 /usr/local/bin/mergerfs /sbin/mount.mergerfs

# rclone binary from the pinned upstream image
COPY --from=rclone-bin /usr/local/bin/rclone /usr/local/bin/rclone

# rclone fork with the teldrive backend (used only when TELDRIVE_ENABLED=true)
COPY --from=rclone-teldrive-bin /out/rclone /usr/local/bin/rclone-teldrive

# Orchestration + healthcheck scripts
COPY scripts/entrypoint.sh /usr/local/bin/entrypoint.sh
COPY scripts/healthcheck.sh /usr/local/bin/healthcheck.sh

RUN chmod 0755 /usr/local/bin/entrypoint.sh /usr/local/bin/healthcheck.sh && \
    mkdir -p /cache/local /cache/vfs /mnt/remote /mnt/media

# rclone remote-control / metrics listener (bound to loopback at runtime)
EXPOSE 5572

HEALTHCHECK --interval=30s --timeout=10s --start-period=60s --retries=5 \
    CMD ["/usr/local/bin/healthcheck.sh"]

ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
