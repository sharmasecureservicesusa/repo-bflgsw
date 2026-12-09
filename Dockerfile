# Stage 1: Upstream rclone source binary
FROM rclone/rclone:latest AS source

# Stage 2: Hardened, production-ready runtime environment
FROM alpine:3.21 AS final

LABEL org.opencontainers.image.title="plexkubedev-rclone" \
      org.opencontainers.image.description="Plex Media Server rclone S4 sidecar container for Kubernetes" \
      org.opencontainers.image.authors="sharmasecureservicesusa"

# Install runtime dependencies: ca-certificates for TLS, tzdata for timezone, fuse3 for FUSE mounts, and wget for health checks
RUN apk --no-cache add ca-certificates fuse3 tzdata wget

# Create dedicated non-root user and group with explicit UID/GID
RUN addgroup -g 10001 -S rclone && \
    adduser -u 10001 -S -G rclone -h /home/rclone -s /bin/sh rclone

# Set up required directory hierarchy and grant ownership to non-root user
RUN mkdir -p /config/rclone /data /cache /mnt/media /home/rclone && \
    chown -R rclone:rclone /config /data /cache /mnt/media /home/rclone

# Copy statically compiled rclone binary from source stage
COPY --from=source /usr/local/bin/rclone /usr/local/bin/rclone

# Enforce non-root execution
USER rclone:rclone
WORKDIR /home/rclone

# Expose remote control and metrics endpoint
EXPOSE 5572

# Health check against rclone metrics endpoint
HEALTHCHECK --interval=30s --timeout=5s --start-period=5s --retries=3 \
    CMD wget -qO- http://127.0.0.1:5572/metrics > /dev/null || exit 1

ENTRYPOINT ["rclone"]
CMD ["rcd", "--rc-addr", ":5572", "--rc-no-auth", "--rc-enable-metrics"]
