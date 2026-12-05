# Kubernetes Deployment Guide — Sample POC

## Overview

This guide covers deploying the Sample POC application (FastAPI backend + React frontend) to a 3-node GKE cluster using Google Container Registry.

**Stack:**
- Backend: FastAPI + SQLite (Python 3.11)
- Frontend: React + Vite (served via nginx)
- Cluster: GKE on GCP (3 × e2-medium nodes)
- Registry: Google Container Registry (GCR)
- IaC: Terraform (state in HCP Terraform / app.terraform.io)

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

### Option B — Build in GCP with Cloud Build (no Docker required)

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

---

> This only needs to be run once per cluster. Verify it worked by checking pods are `Running` after a rollout restart.

---

### Option B — Build in GCP with Cloud Build (no Docker required)

Cloud Build runs the Docker build in GCP itself — no local Docker installation needed:

```bash
# Build and push backend
gcloud builds submit \
  --tag gcr.io/project-2ebacf4c-df2d-4e62-b11/sample-poc-backend:latest \
  ./backend

# Build and push frontend
gcloud builds submit \
  --tag gcr.io/project-2ebacf4c-df2d-4e62-b11/sample-poc-frontend:latest \
  ./frontend
```

Each command uploads the source directory to GCP, builds the image using the `Dockerfile`, and pushes it to GCR automatically.

---

### Redeploying after code changes

When you update the backend or frontend code, rebuild and push the image then trigger a rolling restart:

```bash
# Rebuild and push
docker build -t gcr.io/project-2ebacf4c-df2d-4e62-b11/sample-poc-backend:latest ./backend
docker push gcr.io/project-2ebacf4c-df2d-4e62-b11/sample-poc-backend:latest

# Rolling restart — replaces pods one at a time with zero downtime
kubectl rollout restart deployment/backend-deployment

# Watch the rollout
kubectl rollout status deployment/backend-deployment
```

---

## Step 4 — Deploy to Kubernetes

Two deployment methods are available. Use either independently or both — they manage the same `k8s/` manifests.

---

### Option A — Manual Deployment (kubectl)

Best for: quick one-off deploys, testing, debugging.

```bash
kubectl apply -f k8s/
```

This creates:
| Resource | Kind | Details |
|---|---|---|
| `backend-deployment` | Deployment | 2 replicas, port 8000 |
| `backend-service` | Service | ClusterIP, port 8000 |
| `frontend-deployment` | Deployment | 2 replicas, port 80 |
| `frontend-service` | Service | NodePort 30080 |
| `sample-poc-ingress` | Ingress | nginx, routes `/api/*` → backend, `/*` → frontend |

Update a deployment after a new image push:
```bash
kubectl rollout restart deployment/backend-deployment
kubectl rollout restart deployment/frontend-deployment
```

---

### Option B — ArgoCD (GitOps, automated)

Best for: continuous deployment, audit trail, auto-healing.

See **Step 5** (Install and Authenticate ArgoCD) and **Step 6** (Configure ArgoCD GitOps) for the full setup. Once configured, deploying is:

```bash
# Build and push new image
docker build -t gcr.io/project-2ebacf4c-df2d-4e62-b11/sample-poc-backend:latest ./backend
docker push gcr.io/project-2ebacf4c-df2d-4e62-b11/sample-poc-backend:latest

# Commit and push — ArgoCD syncs automatically within ~3 minutes
git add k8s/
git commit -m "deploy: update backend"
git push

# Or trigger immediately
argocd app sync sample-poc
```

---

## Step 5 — Install and Authenticate ArgoCD

ArgoCD is installed directly on the GKE cluster and accessed via CLI and browser.

### 1. Create the ArgoCD namespace

```bash
kubectl create namespace argocd
```

### 2. Install ArgoCD

```bash
kubectl apply -n argocd -f https://raw.githubusercontent.com/argoproj/argo-cd/stable/manifests/install.yaml
```

> **Note:** On GKE you may see an error about `applicationsets.argoproj.io` CRD exceeding the annotation size limit (262144 bytes). This is a known GKE constraint and does not affect core ArgoCD functionality — ApplicationSets are the only feature unavailable.

Wait for the server to be ready:

```bash
kubectl wait --for=condition=available deployment/argocd-server -n argocd --timeout=120s
```

Verify all pods are running:

```bash
kubectl get pods -n argocd
```

Expected output — all 7 pods should show `1/1 Running`:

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

### 5. Port-forward the ArgoCD server

Port 8080 may already be in use — try 8443:

```bash
kubectl port-forward svc/argocd-server -n argocd 8443:443
```

Run this in a background terminal or use `&` to keep it running while you work.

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
argocd account update-password
```

### 9. (Optional) Expose ArgoCD with a LoadBalancer

Instead of port-forwarding every session, patch the service to use a LoadBalancer:

```bash
kubectl patch svc argocd-server -n argocd \
  -p '{"spec": {"type": "LoadBalancer"}}'

# Get the external IP (takes 1-2 minutes)
kubectl get svc argocd-server -n argocd
```

Then access at `https://<EXTERNAL_IP>` directly.

---

## Step 6 — Configure ArgoCD GitOps

ArgoCD is installed and authenticated (Step 5). This step connects it to your Git repository and creates the Application that auto-syncs the `k8s/` manifests to the cluster.

### Prerequisites

- A GitHub account
- A GitHub Personal Access Token (PAT) with `repo` scope
  - Go to GitHub → Settings → Developer settings → Personal access tokens → Tokens (classic) → Generate new token
  - Select scope: `repo` (full control of private repositories)
  - Copy the token — you won't see it again

---

### 1. Push the project to GitHub

The project is not yet in a Git repository. Initialise one and push to GitHub.

```bash
# From the project root
git init
git add .
git commit -m "initial commit"
```

Create a new repository on GitHub (do not initialise it with a README), then:

```bash
git remote add origin https://github.com/<your-username>/sample_poc.git
git branch -M main
git push -u origin main
```

Verify the `k8s/` folder is visible on GitHub — ArgoCD will watch it.

---

### 2. Connect the Git repository to ArgoCD

```bash
argocd repo add https://github.com/<your-username>/sample_poc \
  --username <your-github-username> \
  --password <your-github-pat>
```

Verify the repo was added:

```bash
argocd repo list
```

Expected output:

```
TYPE  NAME  REPO                                            INSECURE  STATUS      MESSAGE
git         https://github.com/<your-username>/sample_poc  false     Successful
```

---

### 3. Create the ArgoCD Application

This tells ArgoCD to watch the `k8s/` folder and sync it to the cluster:

```bash
argocd app create sample-poc \
  --repo https://github.com/<your-username>/sample_poc \
  --path k8s \
  --dest-server https://kubernetes.default.svc \
  --dest-namespace default \
  --sync-policy automated \
  --auto-prune \
  --self-heal
```

| Flag | What it does |
|---|---|
| `--path k8s` | Watch the `k8s/` folder in the repo |
| `--dest-namespace default` | Deploy resources into the `default` namespace |
| `--sync-policy automated` | Auto-deploy whenever Git changes are detected |
| `--auto-prune` | Delete cluster resources that are removed from Git |
| `--self-heal` | Re-sync if someone manually modifies the cluster |

---

### 4. Trigger the first sync

ArgoCD auto-syncs on a ~3-minute poll interval. Trigger it immediately:

```bash
argocd app sync sample-poc
```

Watch the sync progress:

```bash
argocd app wait sample-poc --health
```

---

### 5. Verify the application

```bash
argocd app get sample-poc
```

Expected output:

```
Name:               argocd/sample-poc
Project:            default
Server:             https://kubernetes.default.svc
Namespace:          default
URL:                https://localhost:8443/applications/sample-poc
Repo:               https://github.com/<your-username>/sample_poc
Target:
Path:               k8s
Sync Policy:        Automated (Prune)
Sync Status:        Synced to  (xxxxx)
Health Status:      Healthy

GROUP  KIND        NAMESPACE  NAME                  STATUS  HEALTH   HOOK  MESSAGE
       Service     default    backend-service        Synced  Healthy        service unchanged
       Service     default    frontend-service       Synced  Healthy        service unchanged
apps   Deployment  default    backend-deployment     Synced  Healthy        deployment unchanged
apps   Deployment  default    frontend-deployment    Synced  Healthy        deployment unchanged
       Ingress     default    sample-poc-ingress     Synced  Healthy        ingress unchanged
```

You can also view the visual resource graph in the UI at `https://localhost:8443`.

---

### 6. Ongoing deployment workflow

From this point on, deploying a code change is:

**Backend:**
```bash
# 1. Rebuild and push (linux/amd64 required for GKE)
docker buildx build --platform linux/amd64 --push \
  -t us-central1-docker.pkg.dev/project-2ebacf4c-df2d-4e62-b11/sample-poc/backend:latest ./backend

# 2. Restart the deployment to pull the new image
kubectl rollout restart deployment/backend-deployment

# 3. Commit and push (keeps Git as source of truth)
git add k8s/
git commit -m "deploy: update backend"
git push
```

**Frontend:**
```bash
docker buildx build --platform linux/amd64 --push \
  -t us-central1-docker.pkg.dev/project-2ebacf4c-df2d-4e62-b11/sample-poc/frontend:latest ./frontend
kubectl rollout restart deployment/frontend-deployment
git add k8s/
git commit -m "deploy: update frontend"
git push
```

ArgoCD detects the Git push and syncs within ~3 minutes. To deploy immediately:

```bash
argocd app sync sample-poc
```

---

### ArgoCD vs manual kubectl

| | Manual (`kubectl apply`) | ArgoCD (GitOps) |
|---|---|---|
| Deploy | Run command manually | Auto on Git push |
| Audit trail | None | Full Git history |
| Rollback | `kubectl rollout undo` | `git revert` + auto-sync |
| Drift detection | None | Alerts + auto-heals |
| Visibility | Terminal only | Visual UI + health status |

---

## Step 7 — Install nginx Ingress Controller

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

## Step 8 — Access the Frontend in a Browser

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
