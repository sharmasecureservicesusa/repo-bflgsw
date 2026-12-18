# Plex on Kubernetes (`plexkubedev`)

Production-ready, Helm-deployable **Plex Media Server** for Kubernetes. Media
lives in a **MEGA S4** (S3-compatible) bucket and is streamed through an
**rclone VFS mount + MergerFS** sidecar backed by a **30Gi SSD cache
PersistentVolumeClaim** — no CSI driver required. CI builds, tests, and
publishes a verified Docker image + OCI Helm chart to GHCR; CD deploys through
a manually-gated production environment; an E2E workflow proves the whole
chart on a real **Charmed Kubernetes** cluster.

> Full storage-architecture rationale (rclone VFS + MergerFS vs. S3-CSI):
> [`docs/ARCHITECTURE.md`](docs/ARCHITECTURE.md)

## Helm installation (GitHub Pages chart repo)

The chart is published as a Helm repository tied to this GitHub repo:
`https://sharmasecureservicesusa.github.io/repo-bflgsw/`.

```sh
helm repo add plexkubedev https://sharmasecureservicesusa.github.io/repo-bflgsw/
helm repo update
helm search repo plexkubedev --versions --devel   # versions are 0.1.0-sha-<git sha> prereleases
helm show values plexkubedev/plexkubedev    # all configuration options

# Minimal install (chart-managed Mega S4 Secret); pin the published version
helm install plex plexkubedev/plexkubedev --version 0.1.0-sha-<git sha> \
  --namespace plex --create-namespace \
  --set s4.accessKey='<S4_ACCESS_KEY>' \
  --set s4.secretKey='<S4_SECRET_KEY>' \
  --set s4.endpointUrl='<S4_ENDPOINT_URL>' \
  --set s4.bucket='<S4_MEDIA_BUCKET>' \
  --set plex.mediaMountPath=/media/stream-media/

# Recommended when using a pre-created Secret
helm upgrade --install plex plexkubedev/plexkubedev \
  --namespace plex --create-namespace --wait \
  --set s4.existingSecret=plex-s4

helm uninstall plex -n plex               # also remove PVCs you no longer need
```

Optional components:
```sh
# GPU transcoding
--set gpu.enabled=true --set gpu.vendor=nvidia --set gpu.count=1
# Service / Ingress variants
--set service.type=LoadBalancer
--set ingress.enabled=true --set ingress.className=nginx
# Teldrive sidecar (Telegram cloud drive); API key generated in its web UI
--set teldrive.enabled=true --set teldrive.apiKey='<key>'
# Control sidecar with rclone + Tailscale SSH
--set control.enabled=true --set control.tailscale.oauthClientId='...' \
  --set control.tailscale.oauthClientSecret='...'
```

**Media mount prerequisite:** the default `Bidirectional`/`HostToContainer`
mount-propagation design requires the node's container runtime to have a
shared mount namespace. On runtimes that clone container mount namespaces
(e.g. hosted-runner k3s, managed DOKS/GKE), run rclone + MergerFS as a
node-level daemon and set `--set media.hostPath=/srv/plex-media`; the
dedicated-daemon pattern used by our E2E workflow is in
`.github/workflows/e2e-doks.yml` (and documented in chart NOTES.txt).
Set `--set plex.requireMergerfsMount=true` to fail loudly if the merged
FUSE mount does not reach Plex.

The same chart is also published as an OCI artifact for air-gapped or
registry-only workflows:
```sh
helm install plex oci://ghcr.io/sharmasecureservicesusa/repo-bflgsw/plexkubedev \
  --version 0.1.0-sha-<git sha>
```

## Repository layout

| Path | Purpose |
|------|---------|
| `Dockerfile` | Plex image + rclone/mergerfs/fuse3 sidecar binaries |
| `scripts/` | `entrypoint.sh`, `wait-for-media.sh`, `healthcheck.sh` (shellcheck-clean) |
| `charts/plexkubedev/` | Helm v3 chart (schema-validated, unittest-ed) |
| `charts/plexkubedev/ci/` | Template-permutation values used by CI |
| `charts/plexkubedev/tests/` | helm-unittest suites (8 suites / 22 tests) |
| `tests/` | Script unit tests + `container-structure-test.yaml` |
| `.github/workflows/` | The 5 pipeline workflows (below) |
| `k8s/` | ⚠️ **Legacy raw manifests — superseded by the Helm chart.** Kept for reference only; do not deploy from here. |

## CI/CD pipeline

```
 push (main / v*) or PR
        │
        ▼
┌─────────────────────────────────────────────────────────────────────────┐
│ Stage 1  ci-test.yml      shellcheck, sh -n, script unit tests,        │
│                           helm lint, helm-unittest, template matrix,   │
│                           kubeconform                                  │
│ Stage 2  ci-build.yml     buildx (gha cache) + container-structure-test│
│                           + rclone smoke test                          │
│ Stage 3  ci-publish.yml   (workflow_run gate: both stages succeeded on │
│                           the same commit) → push image + OCI chart    │
│                           to ghcr.io/sharmasecureservicesusa/repo-bflgsw│
└─────────────────────────────────────────────────────────────────────────┘
        │
        ▼  (manual, gated)
┌─────────────────────────────────────────────────────────────────────────┐
│ Stage 4  cd-deploy.yml    helm upgrade --install onto your cluster via │
│                           KUBE_CONFIG_DATA (3 gates, see below)        │
│ Stage 5  e2e-charmed.yml  (manual) full deployment test: Charmed        │
│                           Kubernetes via Juju+LXD on a runner, Tailscale│
│                           VPN, deploy chart, verify /identity          │
└─────────────────────────────────────────────────────────────────────────┘
```

## Published artifacts (GHCR)

Registry: `ghcr.io/sharmasecureservicesusa/repo-bflgsw`

**Docker image** (sidecar: rclone + mergerfs) tags:

| Trigger | Tags |
|---------|------|
| Tag push `v1.2.3` | `1.2.3`, `1.2.3-1.2-sha-<short>`, `sha-<short>`, `latest` |
| Push to `main` | `main-sha-<short>`, `sha-<short>`, `latest` |

**OCI Helm chart** `plexkubedev` versions:

| Trigger | Chart version |
|---------|---------------|
| Tag push `v1.2.3` | `1.2.3` (also becomes `appVersion`) |
| Push to `main` | `0.1.0-sha-<short>` (Chart.yaml base + short SHA) |

## Quickstart

### 1. Create the S4 credentials Secret

Secret keys are **1:1 with the entrypoint environment names**:

```bash
kubectl create namespace plex
kubectl -n plex create secret generic plex-s4 \
  --from-literal=S4_ACCESS_KEY='<access-key-id>' \
  --from-literal=S4_SECRET_KEY='<secret-access-key>' \
  --from-literal=S4_ENDPOINT_URL='https://s3.us-east-1.s4.mega.io' \
  --from-literal=S4_MEDIA_BUCKET='<bucket-name>'
```

Alternatively let the chart create the Secret from values
(`s4.accessKey`, `s4.secretKey`, `s4.endpointUrl`, `s4.bucket` — the schema
requires `endpointUrl` + `bucket` when `s4.existingSecret` is empty).

### 2. Create the GHCR image pull Secret

The sidecar image lives in (a potentially private) GHCR repo:

```bash
kubectl -n plex create secret docker-registry ghcr-regcred \
  --docker-server=ghcr.io \
  --docker-username='<github-username>' \
  --docker-password='<github-PAT-with-read:packages>' \
  --docker-email='<you@example.com>'
```

### 3. Install the chart from GHCR (OCI)

```bash
helm registry login ghcr.io -u '<github-username>' -p '<github-PAT>'

helm install plex \
  oci://ghcr.io/sharmasecureservicesusa/repo-bflgsw/plexkubedev \
  --version 0.1.0 \
  --namespace plex \
  --set s4.existingSecret=plex-s4 \
  --set imagePullSecrets[0].name=ghcr-regcred \
  --set plex.mediaMountPath=/media \
  --set persistence.cache.storageClass=fast-ssd
```

Plex starts once the rclone/mergerfs mount is healthy — the chart injects
`wait-for-media.sh` (up to `plex.mediaWaitTimeout`, default 300s) before
handing over to Plex's own `/init`.

### 4. Verify

```bash
kubectl -n plex exec deploy/plex-plexkubedev -c rclone -- ls /mnt/media
kubectl -n plex run -it --rm curl --image=curlimages/curl -- \
  curl http://plex-plexkubedev:32400/identity
```

## Key chart values

| Value | Default | Notes |
|-------|---------|-------|
| `plex.mediaMountPath` | `/media` | Where Plex sees the merged media tree |
| `plex.mediaWaitTimeout` | `300` | Seconds to wait for the mount before failing |
| `plex.claim` | `""` | [plex.tv/claim](https://plex.tv/claim) token (4-min validity) |
| `plex.timezone` | `UTC` | |
| `gpu.enabled` / `gpu.vendor` / `gpu.count` | `false` / `nvidia` / `1` | `nvidia` → `nvidia.com/gpu` + NVIDIA env + optional `gpu.runtimeClassName`; `intel` → `gpu.intel.com/i915` + `/dev/dri` |
| `storage.image.repository/tag` | `ghcr.io/sharmasecureservicesusa/repo-bflgsw` / `latest` | Sidecar image (rclone + mergerfs) |
| `s4.existingSecret` | `""` | Prefer this; Secret keys 1:1 with `S4_*` env names |
| `s4.accessKey/secretKey/endpointUrl/bucket` | `""` | Used only when `s4.existingSecret` is empty |
| `s4.remotePath` | `""` | Optional bucket sub-path (no leading/trailing slash) |
| `persistence.cache` | `30Gi` | VFS cache + mergerfs local layer + transcode (SSD class recommended) |
| `persistence.config` | `10Gi` | Plex database/config |
| `service.type` | `ClusterIP` | `LoadBalancer` / `NodePort` supported; `discovery.*` / `dlna.*` / `extraPorts` optional |
| `ingress.enabled` | `false` | className/annotations/hosts/TLS supported |
| `imagePullSecrets` | `[]` | e.g. `[ghcr-regcred]` |
| `storage.vfsCacheMaxSize` | `30G` | Keep ≤ `persistence.cache.size` |

Existing claims are supported via `persistence.cache.existingClaim` and
`persistence.config.existingClaim`.

## GitHub Actions configuration

Configured on the remote repo (`sharmasecureservicesusa/repo-bflgsw`) under
Settings → Secrets and variables → Actions.

**Secrets**

| Secret | Used by | Purpose |
|--------|---------|---------|
| `S4_ACCESS_KEY`, `S4_SECRET_KEY` | CD, E2E | MEGA S4 credentials (upserted into the `plex-s4` K8s Secret) |
| `S4_ENDPOINT_URL` | CD, E2E | MEGA S4 endpoint (e.g. `https://s3.us-east-1.s4.mega.io`) |
| `S4_MEDIA_BUCKET` | CD, E2E | Bucket name |
| `KUBE_CONFIG_DATA` | CD | **Base64-encoded** kubeconfig of the target cluster |
| `TAILSCALE_OAUTH_CLIENT_ID` / `TAILSCALE_OAUTH_CLIENT_SECRET` | E2E | Tailscale OAuth (primary auth). The OAuth client needs the `auth_keys` write scope and the E2E run passes node tags (`tag:ci` by default) — tags are mandatory with OAuth |
| `TAILSCALE_SETUP_AUTH_KEY` | E2E | Fallback auth key. ⚠️ **Expires every 90 days** — refresh this secret when it lapses; the workflow prefers OAuth and only falls back to this key |

**Variables**

| Variable | Purpose |
|----------|---------|
| `PLEX_MEDIA_PATH` | In-pod media mount path → chart `plex.mediaMountPath` (CD dispatch input can override) |
| `CD_ENABLED` | Set to `true` to allow the CD workflow to run at all |

## Gated CD deployment (Stage 4)

`cd-deploy.yml` never deploys automatically. Three gates must open:

1. **Manual dispatch** — `workflow_dispatch` only, and the `confirm` input
   must be typed exactly: `deploy`.
2. **Variable gate** — repo variable `CD_ENABLED` must equal `true`.
3. **Environment gate** — job runs in the protected `production` GitHub
   environment (configure required reviewers under Settings → Environments).

Run it from the Actions tab or:

```bash
gh workflow run cd-deploy.yml \
  -f confirm=deploy \
  -f chart_version=0.1.0 \
  -f image_tag=latest
# optional inputs: namespace=plex, release_name=plex, media_path, plex_claim
```

The workflow writes `KUBE_CONFIG_DATA` to a `chmod 600` file under
`$RUNNER_TEMP`, upserts `ghcr-regcred` + `plex-s4` secrets in the target
namespace, runs `helm upgrade --install --wait` against the OCI chart in
GHCR, then runs `helm test` (in-cluster `/identity` check).

## E2E deployment test on Charmed Kubernetes (Stage 5)

`e2e-charmed.yml` is a self-contained, manual-only integration test. On a
`ubuntu-24.04-16core` hosted runner it:

1. Joins the **Tailscale** tailnet (OAuth primary, auth key fallback) —
   the node is ephemeral and is logged out even on failure.
2. Installs **LXD** (FUSE syscalls enabled) + **Juju**, bootstraps a
   localhost controller, and deploys **Charmed Kubernetes**
   (1 etcd, 1 control plane, 1 worker) — channels default
   `juju 3.5/stable`, `kubernetes 1.32/stable`.
3. Scrapes the kubeconfig from the controller, installs
   `local-path` as the default StorageClass (the runner has no real SSD
   class; cache PVCs are backed by the runner disk here).
4. Deploys this chart — `chart_source: local` (repo checkout) or
   `ghcr` (the published OCI chart; requires Stage 3 to have run at least
   once) — with the real `S4_*` secrets.
5. Waits for all pods, runs `helm test`, lists the S4 media mount, and
   finally curls `/identity` **twice**: via localhost port-forward and via a
   port-forward bound to the node's **Tailscale IP** (Tailnet URL printed to
   the step summary).

Dispatch inputs: `chart_source` (`local`|`ghcr`), `chart_version`,
`image_tag`, `juju_channel`, `ck_channel`, `tailscale_tags` (default
`tag:ci`). Expect **~30–45 minutes** of runner time (workflow timeout 120
min). On failure the workflow uploads cluster/juju diagnostics automatically.

> ⚠️ First-time users: run CI Stage 3 once (push `main` or a `v*` tag)
> before choosing `chart_source: ghcr`.

## Local validation

```sh
sh -n scripts/entrypoint.sh scripts/healthcheck.sh
sh tests/entrypoint_test.sh            # 53 assertions
sh tests/healthcheck_test.sh           # 6 assertions
helm lint charts/plexkubedev
helm unittest charts/plexkubedev       # 8 suites / 22 tests (plugin ≥ 0.8.1)
container-structure-test test --driver docker \
  --image <sidecar-image> --config tests/container-structure-test.yaml
```
