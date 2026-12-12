# plexkubedev — Task Progress & Resumability Tracker

> **Purpose:** This file is the resumable checkpoint for the `newfeatures.md` task.
> If the session pauses or hits a token budget stop, re-read this file, then
> `newfeatures.md`, and continue from the first unchecked item in "Current Phase".

## Objective (from newfeatures.md)
Containerize + Helm-package the Plex Media Server app into a production-ready
Kubernetes application with a GitHub Actions CI/CD pipeline whose endpoint is
verified **Docker image + OCI Helm chart pushed to GHCR**. CD deployment is
built LAST and must be gated (manual / environment-protected).

## Phases (per spec "Expected Deliverables & Output Order")

| # | Phase | Status |
|---|-------|--------|
| 0 | Recon (repo state, tooling) | DONE |
| 1 | Architecture overview & storage justification (docs/ARCHITECTURE.md) | DONE |
| 2 | Dockerfile + entrypoint/mount/healthcheck scripts | DONE (unit tests 53/53 + 6/6 green) |
| 3 | Helm chart `charts/plexkubedev/` | DONE (lint + template permutations green) |
| 4 | Tests: container-structure-test.yaml, helm unittest matrix, ci values files | IN PROGRESS |
| 5 | Workflows: ci-test.yml, ci-build.yml, ci-publish.yml, cd-deploy.yml (gated last) | PENDING |
| 6 | README update + final local validation | PENDING |

## Credentials & config names (USER-CONFIRMED — do not change)
- GitHub **secrets** (on the remote repo `sharmasecureservicesusa/repo-bflgsw`):
  `S4_ACCESS_KEY`, `S4_SECRET_KEY`, `S4_ENDPOINT_URL`, `S4_MEDIA_BUCKET`
- GitHub **variable**: `PLEX_MEDIA_PATH` (path to mount for media → chart `plex.mediaMountPath`)
- K8s Secret keys are 1:1 with the GitHub secret names above.
- Entrypoint env knobs: `S4_ACCESS_KEY`, `S4_SECRET_KEY`, `S4_ENDPOINT_URL`,
  `S4_MEDIA_BUCKET`, `S4_REMOTE_PATH` (optional bucket subpath, no leading/trailing
  slash); AWS_ACCESS_KEY_ID/AWS_SECRET_ACCESS_KEY accepted as fallbacks.
- Sidecar tuning knob is `MERGERFS_EXTRA_ARGS` (renamed from _OPTS to match
  `RCLONE_EXTRA_ARGS`).

## Key Design Decisions (locked)
- Storage winner: **rclone VFS (`--vfs-cache-mode full`) + MergerFS** over S3-CSI
  (byte-range reads, stat() storm mitigation, Mega S4 endpoint support, no CSI driver).
- Sidecar pattern: privileged rclone+mergerfs sidecar, shared emptyDir `media` with
  `mountPropagation: Bidirectional` (sidecar) / `HostToContainer` (plex).
- 30Gi SSD PVC = VFS cache dir (/cache/vfs) + mergerfs local layer (/cache/local)
  + plex transcode dir (subPath `transcode`); separate 10Gi config PVC for /config.
- plex container `command: ["/bin/bash", "/usr/local/bin/wait-for-media.sh"]`
  (replaces image ENTRYPOINT; script ends with `exec /init`); script lives in ConfigMap.
- GPU: `gpu.enabled|vendor(nvidia\|intel)|count`, runtimeClassName, /dev/dri for Intel;
  resources composed in `_helpers.tpl` via dict/set + mergeOverwrite.
- Sidecar probes: `exec healthcheck.sh`; plex probes: `httpGet /identity:32400`.
- Deployment strategy: `Recreate`.
- Chart values schema: draft-07 with if/then (require endpointUrl+bucket when
  `storage.s4.existingSecret` empty).
- `existingSecret` + `existingClaim` supported for secret and both PVCs.
- Legacy `k8s/` manifests left untouched (superseded by chart; noted in README).
- Old monolithic `.github/workflows/ci-cd-ghcr.yml` replaced by 4 modular workflows
  (DELETE it in Phase 5; GHCR login uses GITHUB_TOKEN).
- Workflow names must be ASCII: "CI Stage 1 - Lint and Unit Test",
  "CI Stage 2 - Build and Structure Test", "CI Stage 3 - Publish to GHCR",
  "CD Stage 4 - Gated Deploy".
- ci-publish: `workflow_run` trigger (both CI stages, `types: [completed]`), gate
  `event == 'push'` + verify both runs succeeded on same `head_sha` via `gh run list`;
  `github.ref` is default branch in workflow_run context → compute image tags manually
  (tag `v*` → `{version}+{major.minor}+sha-<short>+latest`; main → `main+sha+latest`).
  Chart push: `helm push <tgz> oci://ghcr.io/${{ github.repository }}`.
- cd-deploy: `workflow_dispatch` inputs (`confirm=deploy` required, chartVersion,
  namespace=plex, releaseName=plex, optional mediaPath/imageTag/plexClaim with
  `inputs.X || vars.X` fallbacks); gate `vars.CD_ENABLED == 'true'`;
  `environment: production`; kubeconfig from secret `KUBE_CONFIG_DATA`;
  S4 secret upsert via `kubectl create secret ... --dry-run=client -o yaml | kubectl apply -f -`;
  `helm upgrade --install oci://ghcr.io/${{ github.repository }}/plexkubedev --wait`.

## Current Phase
→ Phase 4: helm-unittest specs, container-structure-test.yaml, ci values files

## Phase 3 checklist (chart files) — ALL DONE
- [x] Chart.yaml  - [x] values.yaml  - [x] values.schema.json  - [x] .helmignore
- [x] templates/_helpers.tpl  - [x] templates/serviceaccount.yaml  - [x] templates/secret.yaml
- [x] templates/configmap.yaml  - [x] templates/pvc.yaml  - [x] templates/deployment.yaml
- [x] templates/service.yaml  - [x] templates/ingress.yaml  - [x] templates/NOTES.txt
- [x] templates/tests/test-connection.yaml

Phase 3 validation results (helm v3.19.0):
- `helm lint` OK (0 failed; validates NOTES.txt syntax too)
- `helm template` OK for: default, nvidia+LB, intel+NodePort+SC+discovery+DLNA,
  ingress+extraPorts, existingSecret+existingClaims
- Verified rendered: checksums, runtimeClassName, NVIDIA env + nvidia.com/gpu in
  requests+limits, gpu.intel.com/i915 + /dev/dri hostPath, mountPropagation
  Bidirectional(sidecar)/HostToContainer(plex), quoted storageClassName,
  claimName existing-cache/config, secretRef my-s4-secret, hook test pod
- PITFALL FIXED: .helmignore `tests/` matched `templates/tests/` at ANY depth
  (gitignore semantics) → hook pod was excluded. Changed to anchored `/tests/` + `/ci/`.
- NOTES.txt is NOT printed by `helm template` but IS syntax-validated by `helm lint`.
  `helm install --dry-run=client` needs cluster contact (fails locally) — skip.

## Next Steps (resumption pointers)
1. Finish Phase 3 chart files (checklist above). Plex image: `plexinc/plexmediaserver:latest`
   (`plex.image.*`); sidecar image `storage.image.*` (default ghcr.io/sharmasecureservicesusa/repo-bflgsw).
2. Phase 4: helm-unittest specs under `charts/plexkubedev/tests/` (deployment default/no-GPU,
   nvidia, intel, existingSecret; service ClusterIP/LB/NodePort+discovery+DLNA+extraPorts;
   ingress on/off; storage PVC sizes/SC; secret create/skip) covering the 3 spec-mandated
   permutations; `tests/container-structure-test.yaml`; `charts/plexkubedev/ci/values-*.yaml` (3 files).
3. Phase 5: 4 workflow files; delete `.github/workflows/ci-cd-ghcr.yml`.
4. Phase 6: README rewrite (secrets table: S4_ACCESS_KEY, S4_SECRET_KEY, S4_ENDPOINT_URL,
   S4_MEDIA_BUCKET, KUBE_CONFIG_DATA; vars: PLEX_MEDIA_PATH, CD_ENABLED; legacy k8s/ note),
   run local validations listed below, mark all phases DONE.

## Validation Commands (run at Phase 6 / whenever resuming)
```sh
sh -n scripts/entrypoint.sh scripts/healthcheck.sh
sh tests/entrypoint_test.sh          # 53 assertions, green
sh tests/healthcheck_test.sh         # 6 assertions, green (python stub used for /metrics)
python -c "import yaml,glob;[list(yaml.safe_load_all(open(f,encoding='utf-8'))) for f in glob.glob('**/*.y*ml',recursive=True)]"
python -m json.tool charts/plexkubedev/values.schema.json > /dev/null
helm lint charts/plexkubedev
helm template charts/plexkubedev -f charts/plexkubedev/ci/values-cpu-clusterip-ingress.yaml
helm template charts/plexkubedev -f charts/plexkubedev/ci/values-gpu-loadbalancer.yaml
helm template charts/plexkubedev -f charts/plexkubedev/ci/values-nodeport-ssd.yaml
```
(CI additionally runs shellcheck, helm unittest, kubeconform, CST, docker smoke.)
