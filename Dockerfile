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
#   mergerfs        : unified local-write-layer + remote-mount overlay (pulls libfuse3)
#   tzdata          : timezone data
#   wget            : healthcheck against rclone metrics endpoint
RUN apk --no-cache add ca-certificates fuse3 mergerfs tzdata wget

# rclone binary from the pinned upstream image
COPY --from=rclone-bin /usr/local/bin/rclone /usr/local/bin/rclone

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
