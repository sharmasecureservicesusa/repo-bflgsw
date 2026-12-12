# plexkubedev — Architecture Overview & Storage Justification

## Pod Topology

```mermaid
graph TD
    subgraph Pod ["plexkubedev pod (Deployment, strategy Recreate)"]
        P["plex container<br/>plexinc/pms-docker"]
        S["storage sidecar (privileged)<br/>entrypoint.sh supervisor"]
        subgraph Vol ["shared emptyDir 'media'"]
            M["/mnt/media<br/>mergerfs mount"]
        end
        S -- "mountPropagation: Bidirectional" --> M
        P -- "mountPropagation: HostToContainer (ro)" --> M
        S -- "/cache (30Gi SSD PVC)" --> CACHE["VFS cache + local write layer"]
        P -- "/transcode (30Gi SSD PVC)" --> CACHE
        P -- "/config (config DB PVC)" --> CFG["Plex config DB"]
    end
    S -- "S3 API (byte-range reads)" --> S4["MEGA S4 bucket<br/>(S3-compatible object storage)"]
```

## Storage Evaluation: Rclone VFS + MergerFS vs. S3-CSI

The workload characteristics of Plex on cloud object storage are:

| Plex behavior | What it demands from the mount |
|---|---|
| Streaming playback | Partial byte-range reads with aggressive seeking (client scrubbing), sustained high throughput for remux bitrates (80–160 Mbps) |
| Library scans | Extremely high `stat()`/`readdir` rates across large trees, repeated metadata probes |
| Watched-state writes, Optimized Versions, intro markers | Random writes and appends into media folders; small-file churn |
| Transcoding | Disk-backed transcoding buffers (not in-memory) that behave as high-throughput scratch space |

| Criterion | `rclone VFS` + `mergerfs` (chosen) | S3-CSI (Mountpoint-for-S3 style / s3fs CSI) |
|---|---|---|
| Byte-range partial reads | VFS streaming reader with `--vfs-read-chunk-size` growth and `--vfs-cache-mode full` — cached ranges served from SSD, seeks are cheap | Reads whole objects/sequential-only model in many drivers; seeks can force re-download |
| `stat()` storms | `--dir-cache-time` caches directory metadata client-side; scans hit the SSD cache instead of S3 LIST | Metadata calls translate to S3 LIST per directory; scans are slow and API-chatty |
| Random writes / appends | Full POSIX semantics via FUSE; writes land in the local layer, uploads handled by rclone | Mountpoint-for-S3 does not support random writes (append-only model); s3fs random-write performance is poor |
| MEGA S4 support | rclone speaks any S3-compatible endpoint natively (`type = s3`, `provider = Other`) — no driver-side provider allow-lists | CSI drivers often test against AWS S3 only; non-AWS endpoints (MEGA S4) are unsupported or untested |
| Transcode scratch | Same 30Gi SSD PVC serves VFS cache + mergerfs local layer + `/transcode` | CSI volumes are read-only-ish content stores; a separate scratch volume is still required |
| Cluster ops | Self-contained privileged sidecar — no cluster CSI driver installation, RBAC, or controller pods | Requires installing/maintaining the CSI driver, its controller, and node plugin RBAC cluster-wide |
| Failure blast radius | Sidecar restart re-mounts one pod's stack; no cluster-wide storage dependency | CSI driver outage affects every pod using the driver |

**Decision:** For a single-tenant media streaming workload backed by MEGA S4, **rclone VFS + MergerFS** is the superior architecture. S3-CSI designs optimize for many-pods-sharing-many-buckets on AWS-native stacks, which is not this workload.

## Data Flow

1. `entrypoint.sh` (sidecar supervisor) exports the S4 backend config as
   `RCLONE_CONFIG_<NAME>_*` env vars sourced from Kubernetes Secrets
   (`AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY`, `S4_ENDPOINT`, `S4_BUCKET`).
2. `rclone mount <remote>:<bucket> /mnt/remote` runs with
   `--vfs-cache-mode full --vfs-cache-max-size 30G --vfs-read-chunk-size 128M
   --vfs-read-chunk-size-limit 1G --buffer-size 64M --vfs-read-ahead 512M`
   (all Helm-configurable). The VFS cache lives on the 30Gi SSD PVC.
3. `mergerfs /cache/local:/mnt/remote /mnt/media` presents one unified tree:
   new writes go to the SSD local layer, reads fall through to the remote mount.
4. The Plex container bind-mounts `/mnt/media` read-only via FUSE mount
   propagation (`Bidirectional` on the sidecar, `HostToContainer` on Plex).
5. Health checks assert both mounts exist in `/proc/mounts` and the rclone
   metrics endpoint (`:5572/metrics`) answers; the supervisor tears the stack
   down cleanly on SIGTERM and exits non-zero if either process dies (pod restarts).

## Security Notes

- The sidecar runs **privileged** (`securityContext.privileged: true`) — required
  for FUSE mounting with bidirectional propagation. It exposes only the rclone
  control/metrics listener bound to `127.0.0.1` inside the pod. Credentials are
  injected via Secrets and are never written to a config file
  (`rclone --config=/dev/null` forces env-only configuration).
- `serviceAccount.create` defaults to true with `automountServiceAccountToken: false`
  (no Kubernetes API access needed).
- The chart supports `storage.credentials.existingSecret` so credentials can be
  provisioned out-of-band (ExternalSecrets/SOPS) instead of living in `values.yaml`.
