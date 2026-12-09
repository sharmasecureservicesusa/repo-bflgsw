# Plex Media Server on Kubernetes

Minimal Kubernetes deployment for Plex Media Server backed by a MEGA S4 (S3-compatible) bucket mounted via an rclone sidecar container with local SSD caching.

## Prerequisites

1. Kubernetes cluster with nodes allowing FUSE access (`/dev/fuse` accessible to privileged containers).
2. A fast SSD StorageClass (replace `fast-ssd` placeholder in `k8s/pvc.yaml` with your cluster's SSD storage class name).
3. MEGA S4 bucket credentials (endpoint, region, access key, secret key).

## Setup & Deployment

### 1. Configure Secrets

Copy the example secret file:

```bash
cp k8s/secret.example.yaml k8s/secret.yaml
```

Edit `k8s/secret.yaml`:
- Replace `<REGION>` with your S4 region.
- Replace `<YOUR_ACCESS_KEY_ID>` and `<YOUR_SECRET_ACCESS_KEY>`.
- Set `PLEX_CLAIM`: Claim token from [https://plex.tv/claim](https://plex.tv/claim) (valid for 4 minutes; optional if claiming manually or using an existing config).

Update `k8s/kustomization.yaml` to reference `secret.yaml` instead of `secret.example.yaml`.
In `k8s/deployment.yaml`, update `<BUCKET_NAME>` with your bucket name and set `ADVERTISE_IP` to your accessible IP/domain.

### 2. Service Type Note

`k8s/service.yaml` defaults to `type: LoadBalancer`. If your cluster lacks an external load balancer integration (e.g., MetalLB or cloud provider LB), change `type: LoadBalancer` to `type: NodePort` to expose TCP 32400 via a node port.

### 3. Deploy

Deploy using Kustomize:

```bash
kubectl apply -k k8s/
```

### 4. Verify the Mount

Inspect the rclone FUSE mount:

```bash
kubectl exec -n plex deploy/plex -c rclone -- ls /mnt/media
```
