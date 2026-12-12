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
| 4 | Tests: container-structure-test.yaml, helm unittest matrix, ci values files | DONE (unittest 8 suites/22 tests green on plugin 0.8.1; CST + 3 ci values validated) |
| 5 | Workflows: ci-test.yml, ci-build.yml, ci-publish.yml, cd-deploy.yml (gated last), e2e-charmed.yml | DONE (5 files written, YAML-validated, hardening review applied; ci-cd-ghcr.yml deleted) |
| 6 | README update + final local validation | DONE (README rewritten; validation block green — 53/53 + 6/6 unit tests, helm lint 0 failed, helm template ×3, YAML 20 files, schema JSON OK; re-verified 2026-12-11) |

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
  `s4.existingSecret` empty).
- `existingSecret` + `existingClaim` supported for secret and both PVCs.
- Legacy `k8s/` manifests left untouched (superseded by chart; noted in README).
- Old monolithic `.github/workflows/ci-cd-ghcr.yml` DELETED (Phase 5); replaced by 5
  modular workflows; GHCR login uses GITHUB_TOKEN.
- Workflow names must be ASCII: "CI Stage 1 - Lint and Unit Test",
  "CI Stage 2 - Build and Structure Test", "CI Stage 3 - Publish to GHCR",
  "CD Stage 4 - Gated Deploy".
- ci-publish: `workflow_run` trigger (both CI stages, `types: [completed]`), gate
  `event == 'push'` + verify both runs succeeded on same `head_sha` via `gh run list`;
  `github.ref` is default branch in workflow_run context → compute image tags manually
  (tag `v*` → `{VERSION}`, `{VERSION}-{MAJOR.MINOR}-sha-<short>`, `sha-<short>`, `latest`; main → `main-sha-<short>`, `sha-<short>`, `latest`;
  Docker/OCI tags cannot contain `+` → hyphens used).
  Chart push: `helm push <tgz> oci://ghcr.io/${{ github.repository }}`.
- cd-deploy: `workflow_dispatch` inputs (`confirm=deploy` required, chartVersion,
  namespace=plex, releaseName=plex, optional mediaPath/imageTag/plexClaim with
  `inputs.X || vars.X` fallbacks); gate `vars.CD_ENABLED == 'true'`;
  `environment: production`; kubeconfig from secret `KUBE_CONFIG_DATA`;
  S4 secret upsert via `kubectl create secret ... --dry-run=client -o yaml | kubectl apply -f -`;
  `helm upgrade --install oci://ghcr.io/${{ github.repository }}/plexkubedev --wait`.
- e2e-charmed.yml (5th workflow, user-confirmed): `workflow_dispatch`; ubuntu-24.04-16core
  runner (large hosted, user-specified) hosts Tailscale + LXD + Juju; bootstrap Charmed Kubernetes
  (`juju deploy charmed-kubernetes` with 1 etcd + 1 worker overlay), deploy chart
  (local or OCI from GHCR), verify pods/helm test/identity endpoint via localhost
  AND tailscale IP port-forward; Tailscale OAuth primary
  (TAILSCALE_OAUTH_CLIENT_ID/SECRET, tailscale/github-action@v4 (SHA-pinned), ephemeral node),
  authkey fallback (TAILSCALE_SETUP_AUTH_KEY, 90-day expiry); LXD profile needs
  `security.syscalls.intercept.fuse=true` + `mmount=true` for FUSE in containers;
  S4 creds from GH secrets injected as plex-s4 K8s secret.

## Credentials additions (user-confirmed)
- Secrets: `TAILSCALE_OAUTH_CLIENT_ID`, `TAILSCALE_OAUTH_CLIENT_SECRET`,
  `TAILSCALE_SETUP_AUTH_KEY` (90-day expiry — prefer OAuth, authkey as fallback)
- Secrets: `S4_ENDPOINT_URL`, `S4_MEDIA_BUCKET` (in addition to ACCESS/SECRET keys)
- Var: `PLEX_MEDIA_PATH` — chart `plex.mediaMountPath`
- E2E workflow name: "E2E Stage 5 - Charmed Kubernetes Deployment Test"

## E2E round (2026-12-12) — CI unblock, fixes applied
- Trigger: user set CD_ENABLED=true (repo var) and asked to run the rest of
  E2E testing. Stage 1 run 48928589007 + Stage 2 run 48928589049 (push main
  2026-12-12T04:03Z) both FAILED; Stage 3 (workflow_run) correctly skipped.
- ROOT CAUSE 1 (Stage 1 helm): `.gitignore` pattern `secret.yaml` silently
  excluded `charts/plexkubedev/templates/secret.yaml` from the commit → CI
  checkout lacked the template → `no template ... associated with "gotpl"`.
  FIX: `.gitignore` negation `!charts/plexkubedev/templates/secret.yaml`.
- ROOT CAUSE 2 (Stage 2 docker): Alpine 3.21 has NO `mergerfs` apk package →
  `apk add mergerfs` fails. FIX: static tarball install from trapexit/mergerfs
  release 2.42.0 (`mergerfs-2.42.0-static-linux_amd64.tar.gz`, sha256
  0cf8692e1687c8a1140c714966c6f5f4b498a1537f1a0bef5665082ecb35fc12, verified),
  extracted via `tar -xzf ... -C / usr sbin`; static build needs no libfuse3.
- LOCAL VALIDATION (all green): git check-ignore shows negation rule matching,
  template file now untracked (will be committed); helm lint ×3 ci values OK;
  helm template ×3 OK; entrypoint_test 53/53; healthcheck_test 6/6; docker
  build smoke OK (25.5s) and in-image verify: mergerfs v2.42.0,
  fusermount3 3.16.2, rclone v1.68.2, all binaries 0755, all dirs present.
- NEXT: user commits/pushes these 2 fixes + secret.yaml template → CI green →
  dispatch e2e-charmed.yml (chart_source=ghcr) → monitor to completion.

## Delivery round (2026-12-12, session 2) — publish green, E2E dispatched
- 4 commits pushed this session (standing authorization: user imperative mode):
  `4037512` verify workflow + unignore secret.yaml + static mergerfs + e2e
  port-forward `disown`; `bc81171` CST isDirectory removal + SSH diagnostics;
  `7d3d01d` setup-buildx-action in Stage 3 + wider SSH user candidates;
  `5579583` Stage 3 logins → `secrets.GHCR_PAT` (docker + helm).
- Stage 1 + Stage 2 green on every push. Two "skipped" Stage 3 runs per push are
  NORMAL (one races Stage 2 gate; Dependabot-triggered skip on event!=push).
- **Stage 3 SUCCESS**: run `48933919462` published image
  `ghcr.io/sharmasecureservicesusa/repo-bflgsw` (tags `sha-5579583`,
  `main-sha-5579583`, `latest`) + OCI chart `0.1.0-sha-5579583`.
- Resolved: `KUBE_CONFIG_DATA` repo secret present; `CD_ENABLED=true` repo var
  set by user → CD Stage 4 gate passes.
- Verify #1 (run `48933254392`, workflow-concluded success): SSH root@43.173.97.135
  works (earlier denials transient; candidates root debian admin ubuntu lighthouse
  nebius user); Debian joined tailnet as `plexkubedev-debian` = 100.84.171.0;
  peers: iphone 100.70.4.28, **media-stream-ubuntu 100.64.44.15** (exit node),
  opnsense 100.100.65.0, ryzensvr 100.126.131.28, sfrc2go-dev 100.83.124.92
  (offline), win-uqo9v6l5483 100.73.175.28. **RESULT: NO_PLEX_FOUND** — no Plex
  anywhere on tailnet (all :32400 probes HTTP 000) → E2E-deployed Plex is the
  verification target; verify #2 must pass `-f extra_probes=<e2e-runner-ts-ip>:32400`.
- E2E dispatched: run `48934709490` (`chart_source=ghcr`, main@5579583),
  workflow_dispatch 2026-12-12T05:10Z. Grab `Tailscale IPv4:` log line mid-run.
- Remaining: verify #2 (PLEX_HIT expected), CD Stage 4
  (`gh workflow run cd-deploy.yml --ref main -f confirm=deploy`; approve pending
  deployment via `gh api -X POST .../pending_deployments -f environment_ids[]=<id>
  -f state=approved` if gated), streaming depth L1-L4 (L4 needs X-Plex-Token from
  in-pod Preferences.xml `plexOnlineToken` or mergerfs byte-flow proof),
  PROGRESS.md final update, Dependabot PRs last.

## Current Phase
→ ALL PHASES DONE — task complete (Phase 6 validation re-run green 2026-12-11).
  Delivery round in progress (see "Delivery round" section): Stage 3 published,
  verify #1 done (NO_PLEX_FOUND → E2E Plex is target), E2E run 48934709490 in
  flight, then verify #2 + CD Stage 4 + streaming depth L1-L4.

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

## Phase 5 checklist — ALL DONE
5 workflow files in `.github/workflows/`; legacy `ci-cd-ghcr.yml` DELETED; all files
YAML-validated via python `yaml.safe_load_all`; github-actions-hardening review RUN +
findings APPLIED (injection / permissions / workflow_run audit CLEAN):
- ci-test.yml "CI Stage 1 - Lint and Unit Test": push main/v* + PR (paths-ignore);
  shellcheck -x; sh -n; entrypoint_test.sh (53) + healthcheck_test.sh (6);
  helm lint; helm-unittest 0.8.1 (8 suites / 22 tests); helm template matrix ×3
  ci values; kubeconform v0.8.0 -strict.
- ci-build.yml "CI Stage 2 - Build and Structure Test": buildx type=gha cache +
  load:true; container-structure-test v1.22.1 against built image; rclone smoke.
- ci-publish.yml "CI Stage 3 - Publish to GHCR": `workflow_run` [completed] on both
  CI stages; gate `event=='push' && conclusion=='success'`; verify both runs on same
  head_sha via `gh run list`; checkout pinned head_sha; IMAGE_TAGS + CHART_VERSION
  computed into GITHUB_ENV (v* → `{VERSION}`, `{VERSION}-{MAJOR.MINOR}-sha-SHORT`,
  `sha-SHORT`, `latest`; main → `main-sha-SHORT`, `sha-SHORT`, `latest`); buildx push
  linux/amd64 + OCI source label; helm package + helm push oci://ghcr.io/${REPO_LC}.
- cd-deploy.yml "CD Stage 4 - Gated Deploy": NO checkout (deploys OCI chart, by
  design → 6 checkout steps total across the 5 workflows); workflow_dispatch
  (confirm input must literally be "deploy"); gate `vars.CD_ENABLED == 'true'`;
  `environment: production`; KUBE_CONFIG_DATA base64 -d → RUNNER_TEMP chmod 600;
  upsert ghcr-regcred + plex-s4; helm upgrade --install --wait --timeout 20m with
  SET_ARGS (imagePullSecrets[0].name=ghcr-regcred, s4.existingSecret=plex-s4,
  plex.mediaMountPath input||var, storage.image.tag, optional plex.claim); helm test;
  summary if:always().
- e2e-charmed.yml "E2E Stage 5 - Charmed Kubernetes Deployment Test":
  workflow_dispatch inputs (chart_source local|ghcr, chart_version, image_tag,
  juju_channel 3.5/stable, ck_channel 1.32/stable, tailscale_tags tag:ci);
  runs-on ubuntu-24.04-16core (user-specified large hosted runner), timeout 120;
  free disk pre-clean; Tailscale: OAuth (TAILSCALE_OAUTH_CLIENT_ID/SECRET, requires
  `tags` input) primary continue-on-error → authkey fallback (TAILSCALE_SETUP_AUTH_KEY)
  fails hard if both missing; tailscale status + TS_IP → GITHUB_ENV; LXD snap +
  init --auto + lxdbr0 ipv6 none + fuse/mmount syscalls + usermod -aG lxd; juju snap
  classic + `sg lxd -c "juju bootstrap localhost plex-e2e-ctrl --bootstrap-constraints
  'mem=4G cores=2'"` + add-model plex-e2e; ck overlay (etcd/ckp/worker ×1) +
  deploy --trust; python3 poll 2700s/30s (machines started, units+subordinates
  juju-started, workload active); juju scp kubeconfig (control-plane/0:config,
  fallback .kube/config); kubectl from dl.k8s.io stable-<CK major>; local-path
  v0.0.38 + default-SC patch BEFORE helm install; NS + regcred + plex-s4; helm
  login only if chart_source=ghcr; deploy local ./charts/plexkubedev or OCI;
  pods ready 15m; helm test; media ls/df; port-forward svc/${RELEASE}-plexkubedev
  curl /identity localhost (30×2s) AND via TS_IP --address + Tailnet URL;
  diagnostics if:failure; sudo tailscale logout if:always().
- Hardening remediation: all third-party actions SHA-pinned (verified via
  git ls-remote, ^{}-peeled for annotated tags): actions/checkout
  11d5960a326750d5838078e36cf38b85af677262 # v4; docker/setup-buildx-action
  8d2750c68a42422c14e847fe6c8ac0403b4cbd6f # v3; docker/build-push-action
  10e90e3645eae34f1e60eeb005ba3a3d33f178e8 # v6; docker/login-action
  c94ce9fb468520275223c153574b00df6fe4bcc9 # v3; azure/setup-helm
  1a275c3b69536ee54be43f2070a358922e12c8d4 # v4 (peeled annotated tag);
  tailscale/github-action 064b10558093f38325e838ddea35486bdc6b1d5c # v4.
  persist-credentials: false on all 6 checkout steps; .github/dependabot.yml added
  (github-actions ecosystem, weekly) to keep the pins fresh.
- BUG FIXED (this session): cd-deploy.yml + e2e-charmed.yml SET_ARGS used
  storage.s4.existingSecret (nonexistent — chart key is TOP-LEVEL s4.*) →
  corrected to s4.existingSecret=plex-s4; also runs-on of e2e changed to
  ubuntu-24.04-16core (user-specified). Verified vs values.schema.json if/then
  (targets top-level s4) + helm template renders.
- Accepted INFO (by design, ephemeral hosted runners): secrets passed via env/argv;
  tailscale_tags dispatch input usable only by write-access dispatcher; helm login
  uses --password-stdin; kubeconfig chmod 600 in RUNNER_TEMP.

## Next Steps (resumption pointers)
1. ~~Phases 3-4~~ DONE (see checklists above).
2. ~~Phase 5~~ DONE — see Phase 5 checklist above.
3. Phase 6: README rewrite — architecture link (docs/ARCHITECTURE.md); chart
   quickstart (helm install oci:// ref + required --set args); secrets table
   (S4_ACCESS_KEY, S4_SECRET_KEY, S4_ENDPOINT_URL, S4_MEDIA_BUCKET,
   KUBE_CONFIG_DATA, TAILSCALE_OAUTH_CLIENT_ID, TAILSCALE_OAUTH_CLIENT_SECRET,
   TAILSCALE_SETUP_AUTH_KEY w/ 90-day expiry note + OAuth requires `tags` input
   (writable auth_keys scope) + tag:ci node tags); vars table (PLEX_MEDIA_PATH,
   CD_ENABLED); imagePullSecrets / ghcr-regcred explanation; image + chart tag
   scheme; E2E section (16-core runner, runtime/cost, local-path SC note,
   chart_source=ghcr requires CI Stage 3 published first, ephemeral Tailscale
   node); gated CD 3-gate explanation; CI pipeline description; legacy k8s/
   superseded note.
4. ~~Run full Validation block~~ DONE (re-run green 2026-12-11 — see Current Phase);
   all phases marked DONE; final summary delivered. USER handles git commit/push.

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


## Session 11 status (2026-12-12, pause)
- HEAD 3dc88f6 pushed; publish run 48973137666 SUCCESS — chart oci://ghcr.io/sharmasecureservicesusa/repo-bflgsw/plexkubedev:0.1.0-sha-3dc88f6 + 3 images (plex verified, teldrive from source, control sidecar).
- E2E k3s DISPATCHED: run 48974106268 (chart_source=ghcr, chart_version=0.1.0-sha-3dc88f6, image_tag=latest). In progress at pause.
- Pending after e2e green: verify-plex-tailscale.yml, then cd-deploy.yml -f confirm=deploy.
- See HANDOFF.md (untracked) for full resume state.

## Resume status (2026-12-12, stopped at user request)
- E2E run 48974106268 completed with failure; new fixes below have not been deployed.
- Corrected the earlier diagnosis: Teldrive's DATA key was double-base64-encoded, not its signing key. Removed b64enc after randBytes 32; signing-key generation unchanged. Existing keys are preserved, not automatically rotated.
- Added MergerFS -f so the supervisor tracks the foreground process instead of mistaking normal daemonization for a crash. No speculative version, use_ino, or memory changes.
- Regression tests added for generated/configured data keys and foreground MergerFS.
- Validation passed: 28 Helm tests / 9 suites, Helm lint with both sidecars, 56 entrypoint assertions, 6 healthcheck assertions, shell syntax, git diff --check, strict rendered-key decode to 32 bytes.
- Changes remain uncommitted and unpublished. No new remote E2E, streaming verification, or CD deployment started. Full corrected diagnosis and next steps are in HANDOFF.md.
