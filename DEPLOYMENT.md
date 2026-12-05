# Kubernetes Deployment Guide — Sample POC

## Overview

This guide covers deploying the Sample POC application (FastAPI backend + React frontend) to a 3-node GKE cluster using Artifact Registry and ArgoCD for GitOps continuous deployment.

**Stack:**
- Backend: FastAPI + PostgreSQL (Python 3.11)
- Frontend: React + Vite (served via nginx)
- Database: PostgreSQL 16 in a separate pod with PersistentVolumeClaim
- Cluster: GKE on GCP (3 × e2-medium nodes)
- Registry: Artifact Registry (`us-central1-docker.pkg.dev`)
- GitOps: ArgoCD (watches `k8s/` in GitHub, auto-syncs to cluster)
- CI/CD: GitHub Actions (builds images, updates manifests, triggers ArgoCD)
- IaC: Terraform (state in HCP Terraform / app.terraform.io)

**Full CI/CD + GitOps flow:**

```
Developer pushes code to main branch
        │
        ▼
GitHub Actions triggered (deploy.yaml)
        │
        ├── detects changed files (backend/ or frontend/)
        ├── builds Docker image (linux/amd64) → pushes to Artifact Registry
        └── updates image tag in k8s/backend-deployment.yaml → git push [skip ci]
        │
        ▼
ArgoCD detects manifest change (polls every ~3 min)
        │
        ▼
ArgoCD applies updated Deployment to GKE
        │
        ▼
GKE rolling restart — init container waits for postgres → backend starts → zero downtime
```

> GitHub Actions authenticates to GCP via **Workload Identity Federation** — no service account keys are created (blocked by org policy). ArgoCD watches **only** the `k8s/` manifests. The trigger is a changed image tag pushed to Git by the CI pipeline.

---

## Prerequisites

| Tool | Install |
|---|---|
| gcloud CLI | Already installed |
| kubectl | `gcloud components install kubectl` |
| Docker | `brew install colima docker` |
| Terraform | `brew install terraform` |
| ArgoCD CLI | `brew install argocd` (Step 5) |

---

## GCP Project Setup (First Time Only)

### 1. Authenticate gcloud
```bash
gcloud auth login
gcloud config set project project-2ebacf4c-df2d-4e62-b11
```

### 2. Enable required GCP APIs
```bash
gcloud services enable \
  container.googleapis.com \
  compute.googleapis.com \
  iam.googleapis.com \
  iamcredentials.googleapis.com \
  sts.googleapis.com \
  containerregistry.googleapis.com \
  cloudbuild.googleapis.com \
  --project=project-2ebacf4c-df2d-4e62-b11
```

| API | Purpose |
|---|---|
| `container.googleapis.com` | GKE — create and manage Kubernetes clusters |
| `compute.googleapis.com` | Compute Engine — provision VMs as K8s nodes |
| `iam.googleapis.com` | IAM — manage service accounts and roles |
| `iamcredentials.googleapis.com` | Allow service accounts to generate tokens |
| `sts.googleapis.com` | Security Token Service — required for Workload Identity Federation |
| `containerregistry.googleapis.com` | GCR — store Docker images |
| `cloudbuild.googleapis.com` | Cloud Build — build images without local Docker |

### 3. Verify APIs are enabled
```bash
gcloud services list --enabled --project=project-2ebacf4c-df2d-4e62-b11 \
  --filter="name:(container OR compute OR iam OR sts OR containerregistry OR cloudbuild)"
```

---

## Terraform Setup (First Time Only)

This only needs to be done once. Skip to Step 1 if the cluster already exists.

### 1. Install Terraform
```bash
brew install terraform
```

### 2. Login to HCP Terraform (app.terraform.io)
```bash
terraform login
```
Opens a browser — sign in to `app.terraform.io` under org **Dinkosaur** and generate a token.

### 3. Create the workspace
- Go to `app.terraform.io` → org `Dinkosaur` → **New Workspace**
- Choose **API-driven workflow**
- Name it `sample-poc-gke`
- Note the workspace ID (e.g. `ws-oYe5PgUcz3QmKr4d`) from Settings → General

### 4. Set up GCP Workload Identity Federation (no key file needed)

Run the setup scripts:
```bash
# Create workload identity pool
gcloud iam workload-identity-pools create "terraform-pool" \
  --project=project-2ebacf4c-df2d-4e62-b11 \
  --location="global" \
  --display-name="Terraform Cloud Pool"

# Create OIDC provider
chmod +x terraform/setup-wif.sh && terraform/setup-wif.sh

# Enable required GCP APIs
gcloud services enable sts.googleapis.com container.googleapis.com \
  --project=project-2ebacf4c-df2d-4e62-b11
```

### 5. Create and bind the GCP service account
```bash
# Create service account
gcloud iam service-accounts create terraform-sa \
  --display-name="Terraform Service Account" \
  --project=project-2ebacf4c-df2d-4e62-b11

# Grant required roles
gcloud projects add-iam-policy-binding project-2ebacf4c-df2d-4e62-b11 \
  --member="serviceAccount:terraform-sa@project-2ebacf4c-df2d-4e62-b11.iam.gserviceaccount.com" \
  --role="roles/container.admin"

gcloud projects add-iam-policy-binding project-2ebacf4c-df2d-4e62-b11 \
  --member="serviceAccount:terraform-sa@project-2ebacf4c-df2d-4e62-b11.iam.gserviceaccount.com" \
  --role="roles/compute.networkAdmin"
```

### 6. Set workspace variables in app.terraform.io

Go to workspace `sample-poc-gke` → **Variables** and add:

**Terraform variables** — passed directly into `variables.tf` as input values:

| Key | Value | Purpose |
|---|---|---|
| `project_id` | `project-2ebacf4c-df2d-4e62-b11` | GCP project to deploy into |
| `region` | `us-central1` | GCP region for the cluster |
| `zone` | `us-central1-a` | GCP zone for the node pool |
| `node_count` | `3` | Number of worker nodes |
| `machine_type` | `e2-medium` | VM size per node |

> These map 1:1 to the `variable` blocks in `terraform/variables.tf`. Setting them here means you don't need a local `terraform.tfvars` file.

**Environment variables** — set as OS-level env vars in the Terraform Cloud runner, used by the Google provider for authentication via Workload Identity Federation:

| Key | Value | Purpose |
|---|---|---|
| `TFC_GCP_PROVIDER_AUTH` | `true` | Tells Terraform Cloud to use GCP dynamic credentials instead of a static key |
| `TFC_GCP_SERVICE_ACCOUNT_EMAIL` | `terraform-sa@project-2ebacf4c-df2d-4e62-b11.iam.gserviceaccount.com` | The GCP service account Terraform impersonates |
| `TFC_GCP_WORKLOAD_PROVIDER_NAME` | `projects/346069403420/locations/global/workloadIdentityPools/terraform-pool/providers/terraform-cloud` | The full path to the Workload Identity pool provider — tells GCP which OIDC issuer to trust |

> **How it works:** When a plan runs, Terraform Cloud generates a short-lived OIDC token signed by `app.terraform.io`. It exchanges this token with GCP's Security Token Service (`sts.googleapis.com`) using the workload identity pool. GCP verifies the token matches the `org-Cz8mo2pReqaUYwLT` condition, then issues temporary GCP credentials for `terraform-sa`. No static JSON key is ever created or stored.

**Important:** All three `TFC_GCP_*` variables must be set as **Environment variable** category (not Terraform variable) or authentication will fail.

### 7. Set workspace execution mode to local
Go to workspace → **Settings → General** → Execution Mode → set to **Local**

> This runs Terraform on your machine using `gcloud` credentials while storing state remotely in HCP Terraform.

---

## Step 1 — Provision the GKE Cluster (Terraform)

### How it works

Terraform provisions Kubernetes on GCP using the `google` provider. The `terraform/` directory contains:

```
terraform/
├── main.tf          # defines the GKE cluster and node pool resources
├── variables.tf     # input variables (project, region, zone, node count, machine type)
├── outputs.tf       # outputs cluster name, endpoint, kubectl command
├── terraform.tfvars # variable values (do not commit — in .gitignore)
└── setup-wif.sh     # one-time workload identity federation setup script
```

**`main.tf` creates two GCP resources:**

1. `google_container_cluster` — the GKE control plane
   - Managed by GCP (no need to manage etcd, kube-apiserver yourself)
   - Release channel: `REGULAR` (stable K8s versions, auto-upgraded by GCP)
   - No default node pool (node pool managed separately)

2. `google_container_node_pool` — the 3 worker nodes
   - 3 × `e2-medium` VMs (2 vCPU, 4 GB RAM each)
   - 20 GB standard disk per node
   - Container-Optimized OS with containerd runtime
   - Auto-repair and auto-upgrade enabled

### Run

```bash
cd terraform

# Authenticate gcloud (required for local execution mode)
gcloud auth application-default login

# Download provider plugins
terraform init

# Preview what will be created
terraform plan

# Create the cluster (~5–10 minutes)
terraform apply
```

Terraform creates:
- GKE cluster `sample-poc-cluster` in `us-central1-a`
- Node pool with 3 × `e2-medium` worker nodes

### Customising the cluster

Edit `terraform/terraform.tfvars` to change defaults:

```hcl
node_count   = 3           # number of worker nodes
machine_type = "e2-medium" # VM size per node
zone         = "us-central1-a"
```

Then run `terraform apply` again to apply changes.

---

## Step 2 — Configure kubectl

```bash
gcloud container clusters get-credentials sample-poc-cluster \
  --zone us-central1-a \
  --project project-2ebacf4c-df2d-4e62-b11
```

Verify nodes are ready:
```bash
kubectl get nodes
```

Expected output:
```
NAME                STATUS   ROLES    AGE   VERSION
gke-sample-poc-...  Ready    <none>   Xm    v1.xx.x
gke-sample-poc-...  Ready    <none>   Xm    v1.xx.x
gke-sample-poc-...  Ready    <none>   Xm    v1.xx.x
```

---

## Step 3 — Build and Push Docker Images

### How it works

Kubernetes pulls container images from a registry — it cannot use locally built images directly. The flow is:

```
Local source code
      │
      ▼
docker buildx build --platform linux/amd64  →  builds for GKE's CPU arch
      │
      ▼
docker push  →  uploads image to Artifact Registry
      │
      ▼
kubectl apply  →  GKE pulls image from Artifact Registry into each pod
```

**Artifact Registry** (not GCR — see note below) stores images at:
- `us-central1-docker.pkg.dev/project-2ebacf4c-df2d-4e62-b11/sample-poc/backend:latest`
- `us-central1-docker.pkg.dev/project-2ebacf4c-df2d-4e62-b11/sample-poc/frontend:latest`

> **Why Artifact Registry and not GCR (`gcr.io`)?**
> GCR is deprecated. GKE nodes reliably authenticate to Artifact Registry with the `roles/artifactregistry.reader` IAM role. Using GCR resulted in persistent 403 Forbidden errors even with `storage.objectViewer` granted.

> **Why `--platform linux/amd64`?**
> GKE nodes run on AMD64 (x86_64). Building on Apple Silicon (ARM64) without specifying the platform produces an ARM image that GKE cannot run — pods fail with `no match for platform in manifest`.

---

### 1. Create the Artifact Registry repository (once)

```bash
gcloud artifacts repositories create sample-poc \
  --repository-format=docker \
  --location=us-central1 \
  --project=project-2ebacf4c-df2d-4e62-b11
```

### 2. Authenticate Docker to push to Artifact Registry

```bash
gcloud auth configure-docker us-central1-docker.pkg.dev
```

### 3. Grant GKE nodes permission to pull images (once)

```bash
gcloud projects add-iam-policy-binding project-2ebacf4c-df2d-4e62-b11 \
  --member="serviceAccount:346069403420-compute@developer.gserviceaccount.com" \
  --role="roles/artifactregistry.reader"
```

> This only needs to be run once per cluster.

### 4. Build and push the backend image

```bash
docker buildx build \
  --platform linux/amd64 \
  --push \
  -t us-central1-docker.pkg.dev/project-2ebacf4c-df2d-4e62-b11/sample-poc/backend:latest \
  ./backend
```

### 5. Build and push the frontend image

The frontend `Dockerfile` is a **multi-stage build**:
- Stage 1: `node:20-alpine` — runs `npm install` and `npm run build` to produce static files
- Stage 2: `nginx:alpine` — serves the built static files, discards the node build tools

```bash
docker buildx build \
  --platform linux/amd64 \
  --push \
  -t us-central1-docker.pkg.dev/project-2ebacf4c-df2d-4e62-b11/sample-poc/frontend:latest \
  ./frontend
```

### 6. Verify images are in Artifact Registry

```bash
gcloud artifacts docker images list \
  us-central1-docker.pkg.dev/project-2ebacf4c-df2d-4e62-b11/sample-poc
```

Expected output:
```
IMAGE                                                                        DIGEST        TAGS    CREATE_TIME
us-central1-docker.pkg.dev/.../sample-poc/backend                           sha256:...    latest  ...
us-central1-docker.pkg.dev/.../sample-poc/frontend                          sha256:...    latest  ...
```

---

### Option B — Build in GCP with Cloud Build (no Docker required locally)

Cloud Build runs the build in GCP itself — no local Docker needed and always produces AMD64 images:

```bash
# Build and push backend
gcloud builds submit \
  --tag us-central1-docker.pkg.dev/project-2ebacf4c-df2d-4e62-b11/sample-poc/backend:latest \
  ./backend

# Build and push frontend
gcloud builds submit \
  --tag us-central1-docker.pkg.dev/project-2ebacf4c-df2d-4e62-b11/sample-poc/frontend:latest \
  ./frontend
```

Each command uploads the source directory to GCP, builds the image using the `Dockerfile`, and pushes it to Artifact Registry automatically. Always produces AMD64 images — no `--platform` flag needed.

> For ongoing code changes with ArgoCD, see **Step 7**. For manual redeploys, see **Step 8**.

---

## Step 4 — Deploy to Kubernetes

Two deployment methods are available. Use either independently or both — they manage the same `k8s/` manifests.

**k8s/ manifest inventory:**

| File | Kind | Details |
|---|---|---|
| `configmap.yaml` | ConfigMap | `DB_HOST`, `DB_PORT` for backend |
| `postgres-secret.yaml` | Secret | DB credentials |
| `postgres-deployment.yaml` | PVC + Deployment | PostgreSQL 16, 5Gi persistent disk |
| `postgres-service.yaml` | Service | ClusterIP `:5432` — internal only |
| `backend-deployment.yaml` | Deployment | 2 replicas, init container, resource limits |
| `backend-service.yaml` | Service | ClusterIP `:8000` |
| `frontend-deployment.yaml` | Deployment | 2 replicas, resource limits |
| `frontend-service.yaml` | Service | NodePort `:30080` |
| `ingress.yaml` | Ingress | nginx, `/api` → backend, `/` → frontend |
| `hpa.yaml` | HorizontalPodAutoscaler | backend 2–5 replicas, frontend 2–4 replicas |
| `network-policy.yaml` | NetworkPolicy | Only backend pods can reach postgres |

> **Deploy order matters** — PostgreSQL must be ready before the backend starts (backend calls `init_db()` on startup). The init container handles this automatically, but on first deploy apply postgres resources first.

---

### Option A — Manual Deployment (kubectl)

Best for: quick one-off deploys, testing, debugging.

```bash
# First apply — postgres must come up before backend
kubectl apply -f k8s/postgres-secret.yaml
kubectl apply -f k8s/configmap.yaml
kubectl apply -f k8s/postgres-deployment.yaml
kubectl apply -f k8s/postgres-service.yaml
kubectl wait --for=condition=ready pod -l app=postgres --timeout=60s

# Apply everything else
kubectl apply -f k8s/
```

Update a deployment after a new image push:
```bash
kubectl rollout restart deployment/backend-deployment
kubectl rollout restart deployment/frontend-deployment
```

---

### Option B — ArgoCD (GitOps, automated)

Best for: continuous deployment, audit trail, auto-healing.

ArgoCD watches the `k8s/` folder in Git and automatically syncs any manifest changes to the cluster. See **Step 5** (Install ArgoCD) and **Step 6** (Configure GitOps) for full setup.

Once configured, deploying a code change is:

```
Edit code → build image (versioned tag) → update k8s manifest → git push → ArgoCD syncs
```

With the CI/CD pipeline (Step 11), the build and manifest update happen automatically on every `git push`.

See **Step 7 — Deploy a Code Change** for the full workflow.

---

## Step 5 — Install and Authenticate ArgoCD

ArgoCD runs **inside the GKE cluster** as a set of pods. The CLI and browser UI on your machine connect to it via a port-forward tunnel — ArgoCD is not running locally.

```
Your machine (argocd CLI / browser)
        │  kubectl port-forward localhost:8443
        ▼
argocd-server pod (GKE)  ──→  clones repo, syncs k8s manifests
```

### 1. Create the ArgoCD namespace

```bash
kubectl create namespace argocd
```

### 2. Install ArgoCD

```bash
kubectl apply -n argocd -f https://raw.githubusercontent.com/argoproj/argo-cd/stable/manifests/install.yaml
```

> **Note:** On GKE you may see an error about `applicationsets.argoproj.io` CRD exceeding the annotation size limit (262144 bytes). This is a known GKE constraint — core ArgoCD functionality is unaffected.

Wait for the server to be ready:

```bash
kubectl wait --for=condition=available deployment/argocd-server -n argocd --timeout=120s
```

Verify all 7 pods are running:

```bash
kubectl get pods -n argocd
```

Expected:
```
NAME                                               READY   STATUS    RESTARTS
argocd-application-controller-0                    1/1     Running   0
argocd-applicationset-controller-...               1/1     Running   0
argocd-dex-server-...                              1/1     Running   0
argocd-notifications-controller-...                1/1     Running   0
argocd-redis-...                                   1/1     Running   0
argocd-repo-server-...                             1/1     Running   0
argocd-server-...                                  1/1     Running   0
```

### 3. Install the ArgoCD CLI

```bash
brew install argocd
```

### 4. Retrieve the initial admin password

```bash
kubectl -n argocd get secret argocd-initial-admin-secret \
  -o jsonpath="{.data.password}" | base64 -d && echo
```

Save this password — you'll need it to log in.

### 5. Port-forward the ArgoCD server

Port 8080 may already be in use — use 8443:

```bash
kubectl port-forward svc/argocd-server -n argocd 8443:443
```

Run this in a background terminal. The port-forward must stay running for CLI and UI access. It drops when the terminal closes — restart it the same way each session.

### 6. Log in via CLI

```bash
argocd login localhost:8443 \
  --username admin \
  --password <password-from-step-4> \
  --insecure
```

Expected output:
```
'admin:login' logged in successfully
Context 'localhost:8443' updated
```

Verify:
```bash
argocd account get-user-info
```

Expected:
```
Logged In: true
Username: admin
Issuer: argocd
```

### 7. Access the ArgoCD UI

Open `https://localhost:8443` in your browser, accept the self-signed cert warning, and log in with `admin` and the password from step 4.

### 8. (Optional) Change the admin password

```bash
argocd account update-password --grpc-web
```

### 9. (Optional) Expose ArgoCD with a LoadBalancer

Instead of port-forwarding every session, expose ArgoCD permanently:

```bash
kubectl patch svc argocd-server -n argocd \
  -p '{"spec": {"type": "LoadBalancer"}}'

# Get the external IP (takes 1-2 minutes)
kubectl get svc argocd-server -n argocd
```

Then access at `https://<EXTERNAL_IP>` directly — no port-forward needed.

---

## Step 6 — Configure ArgoCD GitOps

ArgoCD is installed (Step 5). This step connects it to the GitHub repo and creates the Application that auto-syncs `k8s/` to the cluster.

### How it works

```
github.com/vignesh-cybertek/devops  (k8s/ folder)
        │
        │  ArgoCD polls every ~3 minutes
        ▼
argocd-repo-server pulls latest manifests
        │
        ▼
argocd-application-controller diffs Git vs cluster
        │  if different →
        ▼
kubectl apply — cluster matches Git
```

> **Important:** ArgoCD's repo-server pod (running in GKE) is what clones the repo — not your machine. The repo must be reachable from GCP. This is why we use a public GitHub repo (`github.com`) rather than the internal SAP GitHub (`github.tools.sap`) which is not accessible from GCP.

### 1. Push the project to GitHub

```bash
git init
git add .
git commit -m "initial commit"
git remote add origin https://github.com/vignesh-cybertek/devops.git
git branch -M main
git push -u origin main
```

Verify `k8s/` is visible at `https://github.com/vignesh-cybertek/devops`.

### 2. Connect the repo to ArgoCD

For a **public** repo no credentials are needed:

```bash
argocd repo add https://github.com/vignesh-cybertek/devops.git --grpc-web
```

Verify:
```bash
argocd repo list --grpc-web
```

Expected:
```
TYPE  REPO                                              STATUS      MESSAGE
git   https://github.com/vignesh-cybertek/devops.git  Successful
```

### 3. Create the ArgoCD Application

```bash
argocd app create sample-poc \
  --repo https://github.com/vignesh-cybertek/devops.git \
  --path k8s \
  --dest-server https://kubernetes.default.svc \
  --dest-namespace default \
  --sync-policy automated \
  --auto-prune \
  --self-heal \
  --grpc-web
```

| Flag | What it does |
|---|---|
| `--path k8s` | Watch the `k8s/` folder only |
| `--dest-namespace default` | Deploy into the `default` namespace |
| `--sync-policy automated` | Auto-deploy on every Git change detected |
| `--auto-prune` | Delete cluster resources removed from Git |
| `--self-heal` | Re-sync if cluster state drifts from Git |

### 4. Trigger the first sync

```bash
argocd app sync sample-poc --grpc-web
```

Watch progress:
```bash
argocd app wait sample-poc --health --grpc-web
```

### 5. Verify

```bash
argocd app get sample-poc --grpc-web
```

Expected:
```
Name:               argocd/sample-poc
Repo:               https://github.com/vignesh-cybertek/devops.git
Path:               k8s
Sync Policy:        Automated (Prune)
Sync Status:        Synced to  (cb75fc1)
Health Status:      Healthy

GROUP              KIND        NAMESPACE  NAME                 STATUS  HEALTH
                   Service     default    backend-service      Synced  Healthy
                   Service     default    frontend-service     Synced  Healthy
apps               Deployment  default    backend-deployment   Synced  Healthy
apps               Deployment  default    frontend-deployment  Synced  Healthy
networking.k8s.io  Ingress     default    sample-poc-ingress   Synced  Healthy
```

---

## Step 7 — Deploy a Code Change (ArgoCD GitOps)

This is the ongoing workflow for every backend or frontend change after ArgoCD is configured.

### Why `:latest` tag doesn't work with ArgoCD

ArgoCD detects changes by **diffing the Git manifest against the cluster**. If you rebuild and push `:latest` without changing the manifest, the YAML is identical — ArgoCD sees no diff and does nothing. You must use a **versioned tag** so the manifest changes on every deploy.

```
❌ Wrong:  image: .../backend:latest   (same tag every time — ArgoCD ignores it)
✅ Correct: image: .../backend:a1b2c3d  (new tag every deploy — ArgoCD detects the diff)
```

### Backend deploy flow

```
1. Edit backend/main.py
        │
        ▼
2. Build image tagged with git commit SHA
        │
        ▼
3. Push image to Artifact Registry
        │
        ▼
4. Update image tag in k8s/backend-deployment.yaml
        │
        ▼
5. git commit + git push
        │
        ▼
6. ArgoCD detects manifest change (~3 min) → applies to GKE
        │
        ▼
7. GKE rolling restart — new pods start before old ones stop (zero downtime)
```

### Commands

```bash
# 1. Get the current commit SHA as the image tag
TAG=$(git rev-parse --short HEAD)

# 2. Build and push for linux/amd64 (required for GKE nodes)
docker buildx build --platform linux/amd64 --push \
  -t us-central1-docker.pkg.dev/project-2ebacf4c-df2d-4e62-b11/sample-poc/backend:$TAG \
  ./backend

# 3. Update the image tag in the manifest
sed -i "" "s|sample-poc/backend:.*|sample-poc/backend:$TAG|" k8s/backend-deployment.yaml

# 4. Commit and push — this is what triggers ArgoCD
git add k8s/backend-deployment.yaml
git commit -m "deploy: backend $TAG"
git push

# ArgoCD syncs automatically within ~3 minutes
# To deploy immediately:
argocd app sync sample-poc --grpc-web
```

### Frontend deploy flow

```bash
TAG=$(git rev-parse --short HEAD)

docker buildx build --platform linux/amd64 --push \
  -t us-central1-docker.pkg.dev/project-2ebacf4c-df2d-4e62-b11/sample-poc/frontend:$TAG \
  ./frontend

sed -i "" "s|sample-poc/frontend:.*|sample-poc/frontend:$TAG|" k8s/frontend-deployment.yaml

git add k8s/frontend-deployment.yaml
git commit -m "deploy: frontend $TAG"
git push
```

### Monitor the rollout

```bash
# Watch ArgoCD sync status
argocd app get sample-poc --grpc-web

# Watch pods roll over
kubectl get pods -w

# Watch rollout complete
kubectl rollout status deployment/backend-deployment
```

### Rollback

Since every deploy is a git commit, rollback is just reverting the manifest change:

```bash
# Revert the last commit
git revert HEAD
git push

# ArgoCD detects the revert and re-applies the previous image tag automatically
```

---

## Step 8 — Manual Deployment (Without ArgoCD)

Use this approach when ArgoCD is not set up or you need to deploy directly without committing to Git.

### How it works

```
You push code change
        │
        ▼
Build & push image to Artifact Registry
        │
        ▼
kubectl set image (or kubectl apply) — directly updates the cluster
        │
        ▼
GKE rolling restart — no git required
```

### Backend (manual)

```bash
# Build and push (use :latest or a specific tag)
docker buildx build --platform linux/amd64 --push \
  -t us-central1-docker.pkg.dev/project-2ebacf4c-df2d-4e62-b11/sample-poc/backend:latest \
  ./backend

# Option A: Force pods to restart and pull the latest image
kubectl rollout restart deployment/backend-deployment

# Option B: Explicitly set a versioned tag in the deployment
kubectl set image deployment/backend-deployment \
  backend=us-central1-docker.pkg.dev/project-2ebacf4c-df2d-4e62-b11/sample-poc/backend:v2

# Watch the rollout
kubectl rollout status deployment/backend-deployment
```

### Frontend (manual)

```bash
docker buildx build --platform linux/amd64 --push \
  -t us-central1-docker.pkg.dev/project-2ebacf4c-df2d-4e62-b11/sample-poc/frontend:latest \
  ./frontend

kubectl rollout restart deployment/frontend-deployment
kubectl rollout status deployment/frontend-deployment
```

### Apply manifest changes manually

If you've edited YAML files in `k8s/` and want to apply them directly:

```bash
kubectl apply -f k8s/

# Or a single file:
kubectl apply -f k8s/backend-deployment.yaml
```

### Manual rollback

```bash
# Roll back to the previous ReplicaSet
kubectl rollout undo deployment/backend-deployment

# Roll back to a specific revision
kubectl rollout history deployment/backend-deployment   # find revision number
kubectl rollout undo deployment/backend-deployment --to-revision=2
```

### Comparison

| | Manual (`kubectl`) | ArgoCD (GitOps) |
|---|---|---|
| Deploy trigger | Run command manually | Git push |
| Audit trail | `kubectl rollout history` only | Full Git history |
| Rollback | `kubectl rollout undo` | `git revert` + auto-sync |
| Drift detection | None | Alerts + auto-heals |
| Visibility | Terminal only | Visual UI + health graph |
| Source of truth | Cluster state | Git |
| Best for | Quick fixes, testing | Production GitOps |

---

## Step 9 — Install nginx Ingress Controller

The nginx ingress controller is a pod running inside the cluster that watches `Ingress` resources and provisions a GCP LoadBalancer with an external IP. Without it, `kubectl get ingress` shows no `ADDRESS`.

### 1. Install the controller

```bash
kubectl apply -f https://raw.githubusercontent.com/kubernetes/ingress-nginx/controller-v1.10.0/deploy/static/provider/cloud/deploy.yaml
```

This creates the `ingress-nginx` namespace and deploys the controller pod.

### 2. Wait for the controller to be ready

```bash
kubectl wait --namespace ingress-nginx \
  --for=condition=ready pod \
  --selector=app.kubernetes.io/component=controller \
  --timeout=120s
```

Expected output:
```
pod/ingress-nginx-controller-... condition met
```

### 3. Re-apply the ingress manifest

```bash
kubectl apply -f k8s/ingress.yaml
```

### 4. Wait for the external IP

GCP takes 1–2 minutes to provision a LoadBalancer. Poll until the `ADDRESS` field is populated:

```bash
kubectl get ingress sample-poc-ingress -w
```

Once assigned, the output looks like:
```
NAME                 CLASS   HOSTS   ADDRESS           PORTS   AGE
sample-poc-ingress   nginx   *       35.188.133.180    80      2m
```

> **Current external IP:** `35.188.133.180`

---

## Step 10 — Access the Frontend in a Browser

### Prerequisites

Before the app is accessible, Docker images must be built and pushed to GCR (Step 3). If pods show `ImagePullBackOff`, the images are missing — complete Step 3 first.

Check pod status:
```bash
kubectl get pods
```

All pods must show `1/1 Running` before the app will serve traffic.

### Access URLs

Once pods are running and the ingress has an external IP:

| URL | What it serves |
|---|---|
| `http://35.188.133.180/` | React frontend |
| `http://35.188.133.180/api/health` | Backend health check |
| `http://35.188.133.180/api/items` | Items API |

Open `http://35.188.133.180` in your browser to access the frontend.

### Verify backend is responding

```bash
curl http://35.188.133.180/api/health
```

Expected: `{"status":"ok","message":"Backend is running"}`

```bash
curl http://35.188.133.180/api/items
```

### Troubleshooting

**503 Service Temporarily Unavailable** — nginx is up but pods are not ready. Check:
```bash
kubectl get pods
kubectl describe pod <pod-name>   # look at Events section
```

Common causes:

**`ImagePullBackOff` with 403 Forbidden** — GKE nodes lack permission to pull from Artifact Registry. Grant it once:
```bash
gcloud projects add-iam-policy-binding project-2ebacf4c-df2d-4e62-b11 \
  --member="serviceAccount:346069403420-compute@developer.gserviceaccount.com" \
  --role="roles/artifactregistry.reader"
```
Then restart pods:
```bash
kubectl rollout restart deployment/backend-deployment deployment/frontend-deployment
```

**`ImagePullBackOff` with `no match for platform in manifest`** — image was built for the wrong CPU architecture (ARM64 on Apple Silicon). Rebuild with `--platform linux/amd64`:
```bash
docker buildx build --platform linux/amd64 --push \
  -t us-central1-docker.pkg.dev/project-2ebacf4c-df2d-4e62-b11/sample-poc/backend:latest ./backend
docker buildx build --platform linux/amd64 --push \
  -t us-central1-docker.pkg.dev/project-2ebacf4c-df2d-4e62-b11/sample-poc/frontend:latest ./frontend
kubectl rollout restart deployment/backend-deployment deployment/frontend-deployment
```

**`ImagePullBackOff` with 404** — images haven't been pushed yet. Run Step 3.

**API returns 404 for `/api/health`** — the ingress `rewrite-target` annotation is stripping the `/api` prefix. The correct ingress uses `pathType: Prefix` with no rewrite annotation (see `k8s/ingress.yaml`).

**`CrashLoopBackOff`** — container is crashing after start. Check logs:
```bash
kubectl logs <pod-name>
```

**`Pending`** — not enough cluster resources. Check nodes:
```bash
kubectl get nodes
```

---

## Step 11 — CI/CD Pipeline (GitHub Actions)

The CI/CD pipeline automates everything that was previously done manually: build Docker images, push to Artifact Registry, update image tags in manifests, and push to Git — which triggers ArgoCD to deploy.

### How it works

```
git push to main
        │
        ▼
GitHub Actions: deploy.yaml triggered
        │
        ├── Job 1: detect changed paths (backend/ or frontend/)
        │
        ├── Job 2: build-backend (if backend/ changed)
        │     Authenticates to GCP via Workload Identity Federation (no key file)
        │     docker buildx build --platform linux/amd64 → push to Artifact Registry
        │
        ├── Job 3: build-frontend (if frontend/ changed)
        │     same as above for frontend
        │
        └── Job 4: update-manifests
              sed image tag in k8s/*.yaml
              git commit -m "ci: update image tags [skip ci]"
              git push → ArgoCD detects change → deploys to GKE
```

### Authentication — Workload Identity Federation

Service account key creation is blocked by org policy (`constraints/iam.disableServiceAccountKeyCreation`). The pipeline uses **Workload Identity Federation (WIF)** — keyless authentication via GitHub's OIDC token.

```
GitHub Actions job starts
        │  GitHub issues short-lived OIDC token
        │  (proves: "I am repo vignesh-cybertek/devops, branch main")
        ▼
GCP WIF Provider (terraform-pool/github-actions)
        │  validates token, exchanges for GCP access token
        ▼
GitHub Actions can call Artifact Registry API
        │  no key file, no secret in GitHub, no long-lived credential
```

| Component | Value |
|---|---|
| WIF Pool | `terraform-pool` (shared with Terraform Cloud) |
| WIF Provider | `projects/346069403420/locations/global/workloadIdentityPools/terraform-pool/providers/github-actions` |
| Service Account | `github-actions-cicd@project-2ebacf4c-df2d-4e62-b11.iam.gserviceaccount.com` |
| SA Role | `roles/artifactregistry.writer` |

### One-time setup

```bash
bash scripts/setup-github-actions.sh
```

This creates the GitHub OIDC provider in the WIF pool and binds it to the service account. No GitHub secrets need to be configured — authentication is fully keyless.

### Pipeline files

| File | Purpose |
|---|---|
| `.github/workflows/deploy.yaml` | Main CI/CD — build, push, update manifests |
| `.github/workflows/pr-validate.yaml` | PR checks — lint, k8s manifest validation, frontend build |

### Trigger the pipeline

```bash
git add .
git commit -m "feat: your change"
git push
```

Monitor at: `https://github.com/vignesh-cybertek/devops/actions`

After Job 4 completes, ArgoCD detects the manifest change and deploys within ~3 minutes.

### Path-based filtering

The pipeline only rebuilds what changed — saves 2–3 minutes per push:

| Files changed | Jobs that run |
|---|---|
| `backend/**` only | build-backend + update-manifests |
| `frontend/**` only | build-frontend + update-manifests |
| Both | build-backend + build-frontend + update-manifests |
| `k8s/**` only | No build — ArgoCD syncs directly |

### GitHub Actions and ArgoCD — how they work together

A common question: **if GitHub Actions is the CI/CD pipeline, is ArgoCD still needed?**

Yes — they serve different roles and hand off at a specific point:

```
GitHub Actions (Build side)        ArgoCD (Deploy side)
────────────────────────────       ──────────────────────────────
Triggered by: git push             Triggered by: manifest change in Git
Builds Docker image                Watches k8s/ folder in GitHub
Pushes to Artifact Registry        Detects changed image tag
Updates image tag in YAML   ──→    Runs kubectl apply inside GKE
Commits + pushes to Git            Rolling update — zero downtime
```

**The handoff point is Job 4** — when GitHub Actions pushes the updated `k8s/backend-deployment.yaml` to Git, ArgoCD picks it up and does the actual deployment. GitHub Actions never touches the cluster directly.

**Why not have GitHub Actions run `kubectl apply` directly?**

| | kubectl from GitHub Actions | ArgoCD (GitOps) |
|---|---|---|
| Cluster credentials in pipeline | Needs kubeconfig secret in GitHub | Not needed — ArgoCD runs inside GKE |
| Source of truth | Pipeline run | Git repo |
| Drift detection | None | Detects + auto-reverts manual changes |
| Rollback | Re-run pipeline with old tag | `git revert` → auto-syncs |
| Visibility | GitHub Actions logs only | ArgoCD UI + health graph |

The key security benefit: **GitHub Actions never has direct cluster access**. No kubeconfig, no GKE credentials stored in GitHub. ArgoCD (running inside the cluster) pulls changes from Git — the pipeline only writes to Git and Artifact Registry.

---

## Useful kubectl Commands

```bash
# Watch pods in real time
kubectl get pods -w

# View pod logs
kubectl logs -l app=backend
kubectl logs -l app=frontend

# Describe a pod (for debugging)
kubectl describe pod <pod-name>

# Scale replicas
kubectl scale deployment backend-deployment --replicas=3

# Rolling restart
kubectl rollout restart deployment/backend-deployment

# Check rollout status
kubectl rollout status deployment/backend-deployment
```

---

## Teardown

### Delete app resources only
```bash
kubectl delete -f k8s/
```

### Destroy the entire cluster (stops GCP billing)
```bash
cd terraform
terraform destroy
```

---

## Architecture Diagram

```
Internet
    │
    ▼
nginx Ingress (LoadBalancer IP)
    │
    ├── /api/*  ──► backend-service (ClusterIP:8000)
    │                   ├── backend pod 1 (node-1)
    │                   └── backend pod 2 (node-2)
    │
    └── /*      ──► frontend-service (NodePort:30080)
                        ├── frontend pod 1 (node-1)
                        └── frontend pod 2 (node-2)
```

---
