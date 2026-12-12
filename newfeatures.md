# Role & Objective
You are a Principal Kubernetes Architect and DevSecOps Engineer. Your objective is to containerize, architect, test, and package a Plex Media Server application currently in development (`plexkubedev`) into a production-ready, Helm-deployable Kubernetes application with an automated GitHub Actions CI/CD pipeline targeting GitHub Container Registry (GHCR).

# Critical Execution Constraint (READ FIRST)
Follow a strict phased approach. **DO NOT implement automated cluster deployment first.** Your primary endpoint for the CI/CD pipeline is building, unit testing, container structure testing, Helm linting, and pushing the verified Docker image and OCI Helm chart artifacts to **GitHub Container Registry (`ghcr.io`)**. The actual CD deployment stage must be gated/disabled until all build and verification stages pass 100%.

---

# Core Technical Requirements

## 1. Storage Architecture: Mega S4 Object Storage + 30GB SSD Cache
- **Storage Backend:** Mega S4 (S3-compatible object storage) where media is primarily stored in the cloud.
- **Architectural Evaluation & Implementation (Rclone + MergerFS vs. S3-CSI):**
  - Briefly evaluate `rclone` + `mergerfs` against `s3-csi` specifically for Plex media streaming workloads (partial byte-range reads, high `stat()` calls during library scans, and transcoding buffer behavior).
  - Implement the superior solution for cloud media streaming: an **Rclone VFS mount + MergerFS** architecture (either as a privileged sidecar container with `mountPropagation: Bidirectional` or a dedicated daemon/init pattern) backed by a **30Gi SSD PersistentVolumeClaim (`storageClassName` configurable)** acting as the local read/write cache.
  - Configure Rclone specifically for Mega S4 endpoints with `--vfs-cache-mode full`, `--vfs-cache-max-size 30G`, `--vfs-read-chunk-size`, and `--vfs-read-chunk-size-limit` tuned for high-bitrate video streaming, merged cleanly with local write layers via `mergerfs`.
  - Store Mega S4 credentials (`AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY`, endpoint URL, bucket) securely via Kubernetes Secrets (with support for `existingSecret`).

## 2. Optional GPU Hardware Acceleration
- Make GPU acceleration for Plex transcoding **100% optional and dynamically toggled** via Helm `values.yaml` (e.g., `gpu.enabled: true/false`, `gpu.vendor: nvidia | intel`, `gpu.count: 1`).
- **When `gpu.enabled: true`:**
  - Inject appropriate `resources.limits` and `resources.requests` (e.g., `nvidia.com/gpu: 1` or `gpu.intel.com/i915: 1`).
  - Support optional `runtimeClassName: nvidia` and inject necessary environment variables (`NVIDIA_VISIBLE_DEVICES: all`, `NVIDIA_DRIVER_CAPABILITIES: compute,video,utility`) or `/dev/dri` device mounts.
- **When `gpu.enabled: false`:**
  - Omit all GPU resource requests, runtime classes, and device mounts so the pod schedules cleanly on standard CPU-only nodes.

## 3. Flexible Kubernetes Networking & Ingress
- **Service Configuration:** Parameterize the Kubernetes `Service` in Helm to support `LoadBalancer`, `NodePort`, or `ClusterIP` via `service.type`.
  - Expose primary Plex port (`32400/TCP`) and make auxiliary discovery/DLNA ports optional.
  - Support custom annotations, `externalTrafficPolicy`, and fixed `nodePort` or `loadBalancerIP` when applicable.
- **Ingress Integration:** Provide a toggleable `ingress.enabled` template.
  - When enabled, support custom `ingressClassName` (e.g., `nginx`, `traefik`), custom annotations (for TLS/cert-manager and proxy body/buffering tweaks required for Plex streaming), TLS secret bindings, and host routing rules.

## 4. Packaging via Helm Chart
- Structure a complete, best-practice Helm v3 chart under `charts/plexkubedev/`:
  - `Chart.yaml`, `values.yaml`, `values.schema.json` (for input validation), `_helpers.tpl`, `Deployment.yaml` (or `StatefulSet.yaml`), `Service.yaml`, `Ingress.yaml`, `PVC.yaml` (for the 30Gi SSD cache and Plex config DB), `Secret.yaml`, and `ConfigMap.yaml`.

## 5. Testing Suite (Unit, Container, & Chart Validation)
- **Application/Config Unit Tests:** Write unit tests validating configuration generation, entrypoint scripts, Rclone/MergerFS mount health checks, and environment variable parsing.
- **Container & Helm Tests:**
  - Include a `container-structure-test.yaml` (or goss/dgoss test) verifying binaries (`plexmediaserver`, `rclone`, `mergerfs`, `fuse3`), permissions, and exposed ports inside the built Docker image.
  - Include `helm unittest` specs or `chart-testing` (`ct lint`) configurations to verify template rendering across all permutations:
    1. CPU-only + `ClusterIP` + Ingress enabled
    2. NVIDIA GPU + `LoadBalancer` + Ingress disabled
    3. `NodePort` + Custom 30Gi SSD StorageClass

## 6. GitHub Actions CI/CD Workflows (`.github/workflows/`)
Design modular, production-grade workflows:
- **Stage 1: Lint & Unit Test (`ci-test.yml`):** Run shellcheck on entrypoint/mount scripts, unit tests, and Helm chart linting (`helm lint` & `helm template` matrix tests across GPU/Service/Ingress combinations).
- **Stage 2: Docker Build & Structure Test (`ci-build.yml`):** Build the multi-layer Docker image using Docker Buildx with GitHub Actions cache (`type=gha`), then run container smoke/structure tests against the built image.
- **Stage 3: Publish Verified Artifacts to GHCR (`ci-publish.yml`):**
  - **CRITICAL ENDPOINT:** Only when Stages 1 and 2 pass completely, log in to `ghcr.io` using `GITHUB_TOKEN`, tag with Semantic Versioning + Git SHA, and push both the verified **Docker Image** and **OCI Helm Chart** to `ghcr.io/<org>/<repo>`.
- **Stage 4: CD Deployment (`cd-deploy.yml` - LAST & GATED):**
  - Create the Helm deployment workflow last. Configure it with `workflow_dispatch` (manual trigger) or a strict environment protection gate so it **never** deploys automatically until the GHCR artifact pipeline is verified in production.

---

# Expected Deliverables & Output Order
Provide the implementation cleanly in the following sequence:
1. **Architecture Overview & Storage Justification:** Brief breakdown of the Rclone VFS + MergerFS + 30GB SSD cache setup for Mega S4 vs. S3-CSI.
2. **Dockerfile & Entrypoint/Mount Scripts:** Multi-stage or optimized Dockerfile with Rclone/MergerFS integration and health checks.
3. **Complete Helm Chart (`charts/plexkubedev/`):** All YAML templates and a well-documented `values.yaml`.
4. **Unit & Validation Tests:** Test scripts, container structure tests, and Helm template test matrices.
5. **GitHub Actions Workflows (`.github/workflows/`):** The CI pipeline culminating in the verified GHCR artifact push, followed lastly by the gated CD deployment workflow.
