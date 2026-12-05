# Infrastructure Implementation — Interview Preparation

This document explains how Terraform and Kubernetes are implemented in this project, covering the design decisions, what each piece does, and how to answer interview questions about it.

---

## Project Overview

A full-stack app (Python FastAPI + React) deployed on Google Kubernetes Engine (GKE) with:
- **Terraform** — provisions the GKE cluster on GCP
- **Kubernetes** — runs the app as containers inside the cluster
- **PostgreSQL** — separate pod with PersistentVolumeClaim for durable storage
- **ArgoCD** — GitOps controller that auto-deploys on every manifest change in Git
- **GitHub Actions** — CI/CD pipeline that builds images, pushes to Artifact Registry, and updates manifests
- **Artifact Registry** — stores Docker images
- **Workload Identity Federation** — keyless GCP authentication for GitHub Actions (no service account keys)
- **nginx Ingress** — single external IP routes traffic to backend/frontend

---

## Part 1 — Terraform

### What Terraform does here

Terraform provisions the GKE cluster infrastructure on GCP. It creates:
1. A GKE cluster (control plane managed by Google)
2. A node pool — 3 worker VMs that run the pods

Terraform does **not** deploy the app itself — that is handled by `kubectl` / ArgoCD.

### File structure

```
terraform/
├── main.tf        # Provider, cluster, node pool resources
├── variables.tf   # Input variables with defaults
├── outputs.tf     # Outputs: cluster name, endpoint, kubectl command
└── terraform.tfvars  # Actual values (gitignored for secrets)
```

### main.tf — annotated

```hcl
terraform {
  required_version = ">= 1.5"

  required_providers {
    google = {
      source  = "hashicorp/google"
      version = "~> 5.0"           # GCP provider, locked to major version 5
    }
  }

  cloud {
    organization = "Dinkosaur"
    workspaces {
      name = "sample-poc-gke"      # State stored in HCP Terraform (remote backend)
    }
  }
}

provider "google" {
  project = var.project_id         # GCP project
  region  = var.region             # us-central1
}

# The GKE cluster — just the control plane
resource "google_container_cluster" "primary" {
  name     = var.cluster_name      # sample-poc-cluster
  location = var.zone              # us-central1-a (zonal, not regional)

  initial_node_count = 0           # Nodes managed by the node pool below, not here

  release_channel {
    channel = "REGULAR"            # Google auto-upgrades the cluster on a regular cadence
  }

  network    = "default"
  subnetwork = "default"           # Uses default VPC — no custom networking needed for POC

  deletion_protection = false      # Allows terraform destroy without manual override
}

# Node pool — the actual VMs that run pods
resource "google_container_node_pool" "primary_nodes" {
  name       = "${var.cluster_name}-node-pool"
  location   = var.zone
  cluster    = google_container_cluster.primary.name
  node_count = var.node_count      # 3 nodes

  node_config {
    machine_type = var.machine_type   # e2-medium: 2 vCPU, 4GB RAM — cost-effective for POC
    disk_size_gb = 20
    disk_type    = "pd-standard"      # HDD, cheaper than pd-ssd
    image_type   = "COS_CONTAINERD"   # Container-Optimized OS with containerd runtime

    oauth_scopes = [
      "https://www.googleapis.com/auth/cloud-platform",  # Allows nodes to call GCP APIs
    ]

    labels = { env = var.env }        # Kubernetes node labels
    tags   = [var.cluster_name]       # GCP network tags (for firewall rules)
  }

  management {
    auto_repair  = true    # Google replaces unhealthy nodes automatically
    auto_upgrade = true    # Google upgrades node OS/kubelet automatically
  }
}
```

### Why cluster and node pool are separate resources

GKE best practice separates the cluster (control plane) from node pools (worker VMs). This lets you:
- Add multiple node pools with different machine types (e.g., GPU pool, spot pool)
- Resize or delete a node pool without touching the control plane
- Set `initial_node_count = 0` on the cluster so nodes are entirely managed by the pool

### Remote state — HCP Terraform

```hcl
cloud {
  organization = "Dinkosaur"
  workspaces { name = "sample-poc-gke" }
}
```

Instead of storing `terraform.tfstate` locally (a file that must never be committed to git — it contains sensitive infrastructure details), state is stored remotely in HCP Terraform (app.terraform.io). This means:
- State is shared across machines and teammates
- Locking prevents concurrent applies
- No sensitive infrastructure data in the git repo

### Key design decisions

| Decision | Why |
|---|---|
| Zonal cluster (`us-central1-a`) | Cheaper than regional (1 control plane vs 3), fine for POC |
| `e2-medium` nodes | 2 vCPU, 4 GB RAM — cheapest general-purpose machine that runs multiple pods |
| `deletion_protection = false` | Allows `terraform destroy` during development without a manual unlock step |
| `COS_CONTAINERD` image type | GKE-recommended OS, hardened, containerd runtime (not Docker daemon) |
| `auto_repair = true` | Node self-healing — no manual intervention if a VM goes unhealthy |

### Common interview questions — Terraform

**Q: What is Terraform state and why does it matter?**
State is Terraform's record of what infrastructure it created. It maps your config (`main.tf`) to real GCP resources. Without state, Terraform cannot know what already exists — it would try to create everything again on the next apply. We store it remotely in HCP Terraform so it's shared and locked.

**Q: What is the difference between `terraform plan` and `terraform apply`?**
`plan` shows what Terraform *would* change (create/update/destroy) without touching anything. `apply` executes the plan. Always review the plan output before applying in production.

**Q: What is a provider in Terraform?**
A provider is a plugin that knows how to call a specific cloud API. `hashicorp/google` translates Terraform resources into GCP API calls. The version constraint `~> 5.0` means "5.x but not 6.x" — prevents breaking changes from major version upgrades.

**Q: How do you avoid hardcoding sensitive values like project IDs?**
Use `variables.tf` to declare variables with no default, and populate them via `terraform.tfvars` (gitignored) or environment variables (`TF_VAR_project_id=...`). Never commit `.tfvars` files that contain project IDs, credentials, or secrets.

**Q: What does `depends_on` do? Did you use it here?**
`depends_on` forces an explicit dependency when Terraform can't infer it automatically. We didn't need it here because `google_container_node_pool` references `google_container_cluster.primary.name` — Terraform infers from that reference that the cluster must be created first.

---

## Part 2 — Kubernetes

### What Kubernetes does here

Kubernetes runs the app containers as pods on the GKE nodes. The `k8s/` folder has 5 manifest files:

```
k8s/
├── backend-deployment.yaml    # Runs 2 FastAPI pods
├── backend-service.yaml       # Internal DNS for backend (ClusterIP)
├── frontend-deployment.yaml   # Runs 2 nginx/React pods
├── frontend-service.yaml      # Exposes frontend on node port (NodePort)
└── ingress.yaml               # Routes external traffic to backend or frontend
```

### How traffic flows

```
Browser → http://35.188.133.180/
        │
        ▼
GCP LoadBalancer (provisioned by nginx Ingress controller)
        │
        ▼
nginx Ingress pod (ingress-nginx namespace)
        │
        ├── path /api  → backend-service (ClusterIP :8000)
        │                       │
        │                       ▼
        │               backend pod 1 or 2 (FastAPI :8000)
        │
        └── path /     → frontend-service (NodePort :80)
                                │
                                ▼
                        frontend pod 1 or 2 (nginx :80)
```

### Deployments

#### backend-deployment.yaml

```yaml
apiVersion: apps/v1
kind: Deployment
metadata:
  name: backend-deployment
  labels:
    app: backend
spec:
  replicas: 2                        # 2 pods for availability
  selector:
    matchLabels:
      app: backend                   # This deployment manages pods with label app=backend
  template:
    metadata:
      labels:
        app: backend
    spec:
      containers:
        - name: backend
          image: us-central1-docker.pkg.dev/.../backend:latest
          imagePullPolicy: Always    # Always pull from registry (important for :latest)
          ports:
            - containerPort: 8000
          readinessProbe:            # Only send traffic when this passes
            httpGet:
              path: /api/health
              port: 8000
            initialDelaySeconds: 5
            periodSeconds: 10
          livenessProbe:             # Restart the container if this fails
            httpGet:
              path: /api/health
              port: 8000
            initialDelaySeconds: 15
            periodSeconds: 20
```

**Readiness vs Liveness probe:**
- **Readiness** — "is this pod ready to receive traffic?" — Kubernetes removes the pod from Service endpoints while it fails. Used during startup and rolling updates.
- **Liveness** — "is this pod still alive?" — Kubernetes kills and restarts the container if it fails. Used to recover from deadlocks or crashes.

Both hit `/api/health` which returns `{"status": "ok"}`.

#### frontend-deployment.yaml

Same structure — 2 replicas, readiness/liveness probes hitting `GET /` on port 80. The frontend container is a multi-stage Docker build: Node.js builds the React app to static files, then nginx serves them.

### Services

#### backend-service.yaml — ClusterIP

```yaml
apiVersion: v1
kind: Service
metadata:
  name: backend-service
spec:
  selector:
    app: backend       # Routes to pods labeled app=backend
  type: ClusterIP      # Internal only — no external access
  ports:
    - port: 8000
      targetPort: 8000
```

`ClusterIP` creates an internal DNS name: `backend-service.default.svc.cluster.local`. Other pods (and the ingress) can reach the backend at `http://backend-service:8000`. Not accessible from outside the cluster.

#### frontend-service.yaml — NodePort

```yaml
apiVersion: v1
kind: Service
metadata:
  name: frontend-service
spec:
  selector:
    app: frontend
  type: NodePort
  ports:
    - port: 80
      targetPort: 80
      nodePort: 30080    # Also reachable at <node-IP>:30080 (bypasses ingress)
```

`NodePort` exposes the service on port 30080 on every node's IP. This was initially used for direct browser access before the ingress was set up. In production you'd use `ClusterIP` for both and rely on the ingress exclusively.

### Service types comparison

| Type | Accessible from | Use case |
|---|---|---|
| `ClusterIP` | Inside cluster only | Internal services (backend, DB) |
| `NodePort` | Node IP + port (external) | Dev/testing, or when no ingress available |
| `LoadBalancer` | External IP from cloud | Direct external exposure (skips ingress) |

### Ingress

```yaml
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata:
  name: sample-poc-ingress
spec:
  ingressClassName: nginx          # Use the nginx Ingress controller
  rules:
    - http:
        paths:
          - path: /api
            pathType: Prefix       # Matches /api, /api/health, /api/items, etc.
            backend:
              service:
                name: backend-service
                port:
                  number: 8000
          - path: /
            pathType: Prefix       # Matches everything else
            backend:
              service:
                name: frontend-service
                port:
                  number: 80
```

The Ingress is just a routing rule. The actual load balancer is provisioned by the **nginx Ingress controller** — a pod in the `ingress-nginx` namespace that watches Ingress resources and tells GCP to create an external LoadBalancer.

**Important design decision — no `rewrite-target` annotation:**
An earlier version had:
```yaml
annotations:
  nginx.ingress.kubernetes.io/rewrite-target: /$2
```
This stripped the `/api` prefix before forwarding to the backend — so the backend received `GET /health` instead of `GET /api/health`. Since the FastAPI routes are defined as `/api/health`, `/api/items`, etc., this caused 404s. The fix was to remove the rewrite annotation and use `pathType: Prefix` — the full path including `/api` is passed through unchanged.

### ArgoCD — GitOps deployment

ArgoCD runs inside the cluster and watches the `k8s/` folder in GitHub. When a manifest changes (specifically an image tag), ArgoCD detects the diff and runs `kubectl apply` automatically.

```
git push (new image tag in backend-deployment.yaml)
        │
        ▼
ArgoCD repo-server polls GitHub every ~3 min
        │  detects manifest diff
        ▼
ArgoCD application-controller: kubectl apply -f k8s/
        │
        ▼
GKE rolling update: new pods start → old pods terminate
```

**Why versioned tags, not `:latest`:**
ArgoCD detects changes by diffing the YAML in Git against the cluster. If the image tag is always `:latest`, the YAML never changes — ArgoCD sees no diff and skips the sync. Using `backend:a1b2c3d` (git SHA) means every deploy changes the manifest, which triggers a sync.

### Rolling update strategy (default)

Kubernetes Deployments use `RollingUpdate` by default:
- Brings up new pods (with new image) before terminating old ones
- Controlled by `maxSurge` (extra pods during update) and `maxUnavailable` (pods allowed down)
- Default: `maxSurge=1`, `maxUnavailable=0` — zero downtime

The readiness probe ensures traffic only goes to pods that are healthy — a new pod isn't added to the Service endpoints until its readiness probe passes.

### Common interview questions — Kubernetes

**Q: What is a Pod vs a Deployment?**
A Pod is the smallest deployable unit — one or more containers that share network and storage. A Deployment manages a ReplicaSet, which manages multiple identical Pods. Deployments add self-healing (restart failed pods), rolling updates, and rollback.

**Q: What is a ReplicaSet?**
A ReplicaSet ensures a specified number of pod replicas are running at any time. If a pod dies, the ReplicaSet creates a new one. Deployments manage ReplicaSets — you rarely create a ReplicaSet directly.

**Q: How does Kubernetes route traffic to pods?**
Services use a `selector` (label match) to find pods. `kube-proxy` maintains iptables/IPVS rules that load-balance across matching pods. When a pod becomes unhealthy (readiness probe fails), the Endpoints controller removes it from the Service's endpoint list.

**Q: What happens during a rolling update?**
Kubernetes creates a new ReplicaSet with the updated pod spec. It scales up the new ReplicaSet one pod at a time, waiting for each new pod to pass its readiness probe before terminating one old pod. The old ReplicaSet stays at 0 replicas (not deleted) to allow rollback.

**Q: What is the difference between liveness and readiness probes?**
Readiness controls whether a pod receives traffic (removes it from Service endpoints). Liveness controls whether a pod is restarted (kills the container). A pod can fail readiness (removed from load balancer) without failing liveness (not restarted) — useful during slow startup.

**Q: How does the Ingress work?**
An Ingress resource is just a routing config — it does nothing by itself. An Ingress controller (we use nginx) watches Ingress resources and programs the actual load balancer. When you create the Ingress, the nginx controller tells GCP to provision a LoadBalancer service, which gets an external IP. Incoming requests hit nginx, which routes them based on path rules.

**Q: What is ClusterIP and why did you use it for the backend?**
ClusterIP is a virtual IP reachable only within the cluster. The backend doesn't need to be exposed externally — only the ingress needs to reach it internally. Using ClusterIP instead of LoadBalancer avoids creating an extra GCP load balancer (and its cost), and limits the attack surface.

**Q: How do you roll back a deployment?**
Two ways:
1. `kubectl rollout undo deployment/backend-deployment` — reverts to the previous ReplicaSet
2. With ArgoCD: `git revert HEAD && git push` — ArgoCD detects the manifest change and re-applies the previous image tag

**Q: What is a namespace in Kubernetes?**
A namespace is a logical partition of the cluster. We use the `default` namespace for the app, and `argocd` and `ingress-nginx` for infrastructure components. Namespaces provide resource isolation, separate RBAC policies, and prevent name collisions.

**Q: How does ArgoCD know what to deploy?**
ArgoCD Application defines the source (Git repo + path) and destination (cluster + namespace). ArgoCD's repo-server clones the repo and diffs the YAML against the live cluster state. If they differ, the application-controller applies the Git version to the cluster. `--self-heal` means it also reverts manual `kubectl` changes.

---

## Architecture in One Diagram

```
┌──────────────────────────────────────────────────────────────────┐
│  GCP Project: project-2ebacf4c-df2d-4e62-b11                    │
│                                                                  │
│  ┌──────────────────── GKE Cluster ──────────────────────────┐  │
│  │  sample-poc-cluster  (us-central1-a)                       │  │
│  │                                                            │  │
│  │  Node 1 (e2-medium)     Node 2 (e2-medium)     Node 3     │  │
│  │  ┌──────────────┐       ┌──────────────┐                  │  │
│  │  │ backend pod  │       │ backend pod  │  ← HPA 2–5       │  │
│  │  │ FastAPI:8000 │       │ FastAPI:8000 │    replicas      │  │
│  │  └──────┬───────┘       └──────┬───────┘                  │  │
│  │         └──────────┬───────────┘                          │  │
│  │                    │ ClusterIP (backend-service)           │  │
│  │                    ▼                                       │  │
│  │  ┌─────────────────────────┐                              │  │
│  │  │   postgres pod          │  ← NetworkPolicy:            │  │
│  │  │   PostgreSQL 16:5432    │    only backend can connect  │  │
│  │  │   PVC: 5Gi              │                              │  │
│  │  └─────────────────────────┘                              │  │
│  │  ┌──────────────┐       ┌──────────────┐                  │  │
│  │  │frontend pod  │       │frontend pod  │  ← HPA 2–4       │  │
│  │  │  nginx:80    │       │  nginx:80    │    replicas      │  │
│  │  └──────────────┘       └──────────────┘                  │  │
│  │  ┌────────────┐  ┌──────────────────┐                     │  │
│  │  │ argocd     │  │  ingress-nginx   │                     │  │
│  │  │  pods      │  │  controller pod  │                     │  │
│  │  └────────────┘  └──────────────────┘                     │  │
│  └────────────────────────────────────────────────────────────┘  │
│                              │                                   │
│  Artifact Registry           │  GCP LoadBalancer                │
│  (Docker images)             │  35.188.133.180                  │
└──────────────────────────────────────────────────────────────────┘
         ▲                                       ▲
         │ docker push (via GitHub Actions)      │ HTTP
         │                                       │
    GitHub Actions                       Browser / API client
    (WIF keyless auth)
         ▲
         │ git push to main
         │
    Developer machine
         │
         ▼
  github.com/vignesh-cybertek/devops
         │
         ├── GitHub Actions: build → push image → update k8s manifest → push
         │
         └── ArgoCD polls manifest change → kubectl apply → GKE rolling update
```

---

## Terraform vs Kubernetes — Responsibility Split

| Layer | Tool | What it manages |
|---|---|---|
| Infrastructure | Terraform | GKE cluster, node pool, GCP resources |
| Container runtime | Kubernetes | Pods, services, ingress, deployments, HPA, NetworkPolicy |
| Database | Kubernetes (PostgreSQL pod) | PVC-backed postgres, ClusterIP service |
| Deployment automation | ArgoCD | Keeps cluster in sync with Git manifests |
| CI/CD pipeline | GitHub Actions | Builds images, updates manifests, triggers ArgoCD |
| GCP authentication | Workload Identity Federation | Keyless auth for GitHub Actions → Artifact Registry |
| Image storage | Artifact Registry | Docker images (AMD64) |
| Image builds | Docker Buildx (in GitHub Actions) | linux/amd64 images for GKE |

Terraform creates the **platform**. Kubernetes runs the **app**. GitHub Actions **builds and ships**. ArgoCD **connects Git to the cluster**.

---

## Part 3 — PostgreSQL on Kubernetes

### Why PostgreSQL instead of SQLite

SQLite runs as a file inside the container — data is lost on every pod restart because container filesystems are ephemeral. With 2 backend replicas, each pod has its own `items.db` — writes to one pod are invisible to the other.

PostgreSQL runs in a **separate pod** backed by a **PersistentVolumeClaim** (a GCP persistent disk). Data survives pod restarts, and all backend replicas connect to the same database.

### Key manifests

**postgres-secret.yaml** — credentials stored as a Kubernetes Secret:
```yaml
apiVersion: v1
kind: Secret
metadata:
  name: postgres-secret
type: Opaque
stringData:
  POSTGRES_DB: itemsdb
  POSTGRES_USER: itemsuser
  POSTGRES_PASSWORD: itemspass
```

**postgres-deployment.yaml** — PVC + Deployment in one file:
```yaml
# PVC — requests a 5GB GCP persistent disk
kind: PersistentVolumeClaim
spec:
  accessModes: [ReadWriteOnce]   # one node at a time (fine for single postgres pod)
  resources:
    requests:
      storage: 5Gi
  storageClassName: standard-rwo  # GKE default — pd-standard (HDD)

# Deployment — postgres pod mounts the PVC
containers:
  - name: postgres
    image: postgres:16-alpine
    env:
      - name: PGDATA
        value: /var/lib/postgresql/data/pgdata  # sub-path avoids lost+found issue
    volumeMounts:
      - mountPath: /var/lib/postgresql/data
        name: postgres-storage
volumes:
  - name: postgres-storage
    persistentVolumeClaim:
      claimName: postgres-pvc
```

**network-policy.yaml** — restricts postgres access to backend pods only:
```yaml
kind: NetworkPolicy
spec:
  podSelector:
    matchLabels:
      app: postgres
  ingress:
    - from:
        - podSelector:
            matchLabels:
              app: backend   # only pods with app=backend can reach port 5432
      ports:
        - port: 5432
```

**backend-deployment.yaml** — init container waits for postgres before FastAPI starts:
```yaml
initContainers:
  - name: wait-for-postgres
    image: postgres:16-alpine
    command:
      - sh
      - -c
      - until pg_isready -h postgres-service -p 5432 -U itemsuser; do sleep 2; done
```

### Common interview questions — PostgreSQL on Kubernetes

**Q: What is a PersistentVolumeClaim?**
A PVC is a request for storage. Kubernetes fulfils it by binding a PersistentVolume (actual storage — a GCP persistent disk in this case). The pod mounts the PV via the PVC. If the pod is deleted and recreated, it gets the same PVC and all data is preserved.

**Q: Why `ReadWriteOnce` access mode?**
PostgreSQL does not support multiple writers on the same disk. `ReadWriteOnce` means only one node can mount the disk read-write at a time — correct for a single postgres pod. `ReadWriteMany` would require a network filesystem (NFS, Filestore) and is not needed here.

**Q: Why is postgres replicas set to 1?**
PostgreSQL does not support simple horizontal scaling — multiple postgres pods writing to the same PVC would corrupt data. For HA you'd use an operator (e.g. CloudNativePG) that manages primary/replica replication. For this POC, 1 replica is sufficient.

**Q: What happens if the postgres pod is deleted?**
Kubernetes recreates it (Deployment controller). The new pod mounts the same PVC — all data is intact. The only downtime is the few seconds it takes for the new pod to start and pass its readiness probe.

**Q: How does the backend know the postgres host?**
The backend reads `DB_HOST` from an environment variable (set to `postgres-service`). `postgres-service` is a Kubernetes ClusterIP Service with a DNS name resolvable inside the cluster. All pods in the `default` namespace resolve `postgres-service` → ClusterIP → postgres pod.

**Q: What is a NetworkPolicy?**
A NetworkPolicy is a firewall rule at the pod level. Without one, any pod in the cluster can reach postgres port 5432. The NetworkPolicy restricts ingress to only pods with label `app=backend` — frontend pods, ArgoCD, and anything else are blocked at the network level.

---

## Part 4 — GitHub Actions CI/CD Pipeline

### Pipeline overview

The pipeline has 4 jobs that run on every push to `main`:

```
Job 1: changes        — detects which files changed (backend/ or frontend/)
Job 2: build-backend  — builds and pushes backend Docker image (if backend changed)
Job 3: build-frontend — builds and pushes frontend Docker image (if frontend changed)
Job 4: update-manifests — updates image tags in k8s YAML, commits, pushes to Git
                           → ArgoCD detects the manifest change → deploys to GKE
```

### Why path-based filtering

Without filtering, every commit rebuilds both images even if only one line of Python changed. `dorny/paths-filter` checks which directories changed and skips unnecessary builds — saves 2–3 minutes per push.

### Why `[skip ci]` in the manifest commit

Job 4 commits and pushes the updated `k8s/*.yaml` back to the repo. Without `[skip ci]`, this push would trigger the pipeline again — causing an infinite loop. The `[skip ci]` tag in the commit message tells GitHub Actions to skip that run.

### Workload Identity Federation (WIF)

Service account key creation is blocked by the GCP org policy `constraints/iam.disableServiceAccountKeyCreation`. WIF is the keyless alternative:

```
GitHub Actions job
    │  GitHub issues short-lived OIDC token
    │  claims: { "repository": "vignesh-cybertek/devops", "ref": "refs/heads/main" }
    ▼
GCP WIF Provider (terraform-pool/providers/github-actions)
    │  validates token against https://token.actions.githubusercontent.com
    │  checks attribute condition: repository == 'vignesh-cybertek/devops'
    ▼
GCP issues short-lived access token for the service account
    │  valid for ~1 hour, scoped to artifactregistry.writer
    ▼
GitHub Actions pushes image to Artifact Registry
    │  no key file, no GitHub secret, no long-lived credential
```

The WIF pool (`terraform-pool`) already existed for Terraform Cloud — a second provider (`github-actions`) was added to the same pool for GitHub Actions. This avoids creating a new pool.

Required GitHub Actions permission:
```yaml
permissions:
  id-token: write   # allows GitHub to issue the OIDC token
  contents: read
```

### Common interview questions — CI/CD

**Q: What is the difference between CI and CD?**
CI (Continuous Integration) — automatically build and test code on every commit, catching errors early. CD (Continuous Deployment) — automatically deploy validated code to an environment. This pipeline does both: CI is the build/lint jobs, CD is the manifest update that triggers ArgoCD.

**Q: Why update the manifest and push to Git instead of running kubectl directly from the pipeline?**
Keeping Git as the single source of truth for the cluster state. If the pipeline ran `kubectl set image` directly, the cluster state would diverge from Git — ArgoCD would then revert it (self-heal). By pushing the manifest change to Git, ArgoCD's reconciliation loop is the deployment mechanism, not kubectl.

**Q: What is Workload Identity Federation and why use it over a service account key?**
A service account key is a long-lived JSON credential that never expires unless manually rotated — a leaked key gives permanent access. WIF tokens are short-lived (1 hour), scoped to a specific repo/branch, and issued by GitHub's OIDC provider. No credential to store, rotate, or leak. Required here because the GCP org policy blocks key creation.

**Q: How does GitHub Actions authenticate to GCP without a secret?**
The job requests an OIDC token from GitHub (`id-token: write` permission). This token contains claims about the repo, branch, and workflow. The GCP WIF provider validates the token against GitHub's JWKS endpoint, checks the `attribute-condition` (repo must match), then issues a short-lived GCP access token for the mapped service account.

**Q: What happens if the frontend build fails? Does the backend still deploy?**
Yes. Jobs 2 and 3 run in parallel independently. Job 4 (`update-manifests`) runs if either job succeeded (`needs.build-backend.result == 'success' || needs.build-frontend.result == 'success'`). It only updates the tag for the job that succeeded — a frontend build failure does not block a backend deploy.

**Q: How do you prevent secrets from being exposed in pipeline logs?**
The pipeline uses no secrets at all (WIF is keyless). Database credentials are in a Kubernetes Secret — they never touch the pipeline. The only sensitive data flowing through GitHub Actions is the short-lived GCP access token, which GitHub automatically masks in logs.

---

### GitHub Actions and ArgoCD — division of responsibility

A common interview question: **if you have a CI/CD pipeline, why do you still need ArgoCD?**

They are not alternatives — they handle different sides of the delivery process and hand off at a specific point:

```
GitHub Actions (Build side)              ArgoCD (Deploy side)
────────────────────────────             ──────────────────────────────
Trigger: git push to main                Trigger: manifest change in Git
Detects which files changed              Polls github.com/vignesh-cybertek/devops
Builds Docker image (linux/amd64)        Diffs k8s/ YAML vs live cluster state
Pushes image to Artifact Registry        Detects new image tag in deployment YAML
Updates image tag in k8s/*.yaml    ──→   Runs kubectl apply inside GKE cluster
git commit + git push [skip ci]          Rolling update — zero downtime
```

**The handoff is Job 4** — GitHub Actions commits the updated manifest to Git. ArgoCD detects the commit and does the actual deployment. GitHub Actions never touches the cluster directly.

**Why not just run `kubectl apply` from GitHub Actions directly?**

| Concern | kubectl from pipeline | ArgoCD GitOps |
|---|---|---|
| Cluster credentials in GitHub | Needs kubeconfig stored as secret | Not needed — ArgoCD runs inside GKE |
| Source of truth | Last pipeline run | Git repo — always inspectable |
| Drift detection | None — manual changes go unnoticed | Auto-detects + reverts cluster drift |
| Rollback | Re-run pipeline with previous tag | `git revert` + push — ArgoCD auto-syncs |
| Visibility | Pipeline logs only | ArgoCD UI with health graph per resource |
| Audit trail | GitHub Actions history | Full Git commit history |

**The critical security point:** GitHub Actions never has `kubectl` access to the cluster. It only writes to two things — Artifact Registry (images) and GitHub (manifests). ArgoCD, running inside the cluster, pulls the changes from Git. No cluster credentials ever leave the cluster or enter the CI pipeline.

**Q: What if ArgoCD is down — does deployment stop?**
Yes — if ArgoCD pods are down, manifest changes in Git won't be applied automatically. You can still deploy manually with `kubectl apply -f k8s/` as a fallback. ArgoCD self-heals via its own Deployment controller, so downtime is typically brief.

**Q: Can ArgoCD deploy something GitHub Actions didn't build?**
Yes — if you edit a manifest directly in Git (e.g. change a replica count or env var without changing the image), ArgoCD detects the diff and applies it without any GitHub Actions run. The pipeline is only triggered by code changes; ArgoCD watches all manifest changes regardless of source.

---

## Part 5 — Workload Identity Pool Design Decision

### What is a Workload Identity Pool

A Workload Identity Pool is a GCP resource that acts as a trusted container for external identity providers. It is the bridge between an external system (GitHub Actions, Terraform Cloud, AWS, etc.) and GCP IAM.

```
External system (GitHub Actions)
        │  presents OIDC token
        ▼
Workload Identity Pool  ←── you define which providers are trusted
        │  validates token, maps claims to GCP principal
        ▼
GCP Service Account     ←── you grant access here
        │
        ▼
GCP APIs (Artifact Registry, GCS, etc.)
```

A pool can have **multiple providers** — one per external system. Each provider has its own issuer URI, attribute mapping, and trust condition.

---

### This project's pool structure

```
terraform-pool  (Workload Identity Pool)
        │
        ├── providers/terraform-cloud   (Provider 1 — existed before this project)
        │     issuer: https://app.terraform.io
        │     maps: terraform_workspace_id, terraform_organization_id
        │     condition: org ID == 'org-Cz8mo2pReqaUYwLT'
        │     used by: HCP Terraform → GCP (provisions GKE cluster)
        │
        └── providers/github-actions    (Provider 2 — added for CI/CD)
              issuer: https://token.actions.githubusercontent.com
              maps: repository, ref
              condition: repository == 'vignesh-cybertek/devops'
              used by: GitHub Actions → GCP (pushes images to Artifact Registry)
```

---

### Why reuse the existing pool instead of creating a new one

Three options were considered:

**Option A — Create a new pool for GitHub Actions**
- Clean separation
- Extra cost: GCP charges per pool after the free tier
- Extra management: two pools to monitor and maintain

**Option B — Reuse `terraform-pool`, add a new provider**
- No additional cost
- Each provider has its own attribute condition — GitHub Actions cannot impersonate Terraform's service account and vice versa
- Single pool to manage
- Already trusted and working — adding a provider is low risk

**Option C — Reuse `terraform-pool` and the `terraform-cloud` provider**
- Dangerous — the Terraform Cloud provider's condition (`terraform_organization_id`) would not match GitHub's token claims
- GitHub tokens don't carry Terraform workspace attributes — authentication would fail

**Decision: Option B** — add a second provider to the existing pool.

---

### How the providers stay isolated despite sharing a pool

Each provider has an **attribute condition** — a CEL expression that must evaluate to `true` for authentication to succeed:

| Provider | Attribute condition | Effect |
|---|---|---|
| `terraform-cloud` | `assertion.terraform_organization_id == 'org-Cz8mo2pReqaUYwLT'` | Only HCP Terraform org tokens are accepted |
| `github-actions` | `assertion.repository == 'vignesh-cybertek/devops'` | Only tokens from this specific GitHub repo are accepted |

A GitHub Actions token does not contain `terraform_organization_id` — it would fail the Terraform provider's condition. A Terraform token does not contain `repository` — it would fail the GitHub provider's condition. The two providers cannot cross-authenticate.

Additionally, each provider is bound to a **different service account** via IAM:

| Provider | Service Account | Permissions |
|---|---|---|
| `terraform-cloud` | Terraform SA | `roles/container.admin`, `roles/iam.serviceAccountUser` etc. |
| `github-actions` | `github-actions-cicd` SA | `roles/artifactregistry.writer` only |

Even if a token somehow bypassed the attribute condition, the service account it maps to has minimal permissions.

---

### The full authentication chain (GitHub Actions)

```
1. Developer pushes to main
        │
2. GitHub Actions job starts
        │  GitHub issues OIDC token:
        │  {
        │    "iss": "https://token.actions.githubusercontent.com",
        │    "repository": "vignesh-cybertek/devops",
        │    "ref": "refs/heads/main",
        │    "workflow": "CI/CD — Build and Deploy"
        │  }
        ▼
3. google-github-actions/auth step calls GCP STS API
        │  POST https://sts.googleapis.com/v1/token
        │  body: { audience: WIF_PROVIDER, subject_token: <oidc_token> }
        ▼
4. GCP STS validates the token
        │  fetches JWKS from https://token.actions.githubusercontent.com/.well-known/jwks
        │  verifies signature
        │  checks attribute condition: repository == 'vignesh-cybertek/devops' ✓
        ▼
5. GCP STS issues federated access token for the pool principal
        │  principal: principalSet://iam.googleapis.com/.../attribute.repository/vignesh-cybertek/devops
        ▼
6. IAM checks: does this principal have workloadIdentityUser on github-actions-cicd SA?  ✓
        ▼
7. GCP issues short-lived access token for github-actions-cicd service account
        │  valid: ~1 hour
        │  scopes: artifactregistry.writer
        ▼
8. GitHub Actions uses the token to push Docker image to Artifact Registry
```

---

### Common interview questions — Workload Identity Pool

**Q: What is the difference between a Workload Identity Pool and a provider?**
A pool is the top-level container — it groups trusted external identity sources for a GCP project. A provider is a specific external IdP (identity provider) registered within the pool — it defines the issuer, attribute mappings, and trust conditions. One pool can have many providers. Think of the pool as a namespace and the provider as the actual trust configuration.

**Q: Why not create one pool per external system?**
GCP allows up to 10 pools per project (soft limit). More pools means more resources to manage and monitor. Since providers within a pool are fully isolated by their attribute conditions and IAM bindings, sharing a pool is both safe and practical. The existing `terraform-pool` was already set up and trusted — reusing it avoided creating and validating a new pool.

**Q: What is an attribute condition and why is it important?**
An attribute condition is a CEL expression that must be true for the external token to be accepted. Without it, any token from the issuer (all of GitHub Actions, all of app.terraform.io) would be trusted. With it, only tokens from a specific repo, org, or workspace are accepted. It is the primary security boundary that prevents other GitHub repos from authenticating as your service account.

**Q: What prevents another GitHub repository from using your WIF provider?**
The attribute condition: `assertion.repository == 'vignesh-cybertek/devops'`. GitHub includes the repository claim in every OIDC token. GCP evaluates this condition before issuing any access token — a token from `other-user/other-repo` would fail the condition and be rejected.

**Q: What is the GCP Security Token Service (STS)?**
STS is the GCP API that exchanges external tokens for GCP access tokens. It validates the OIDC token against the WIF provider configuration (signature, issuer, attribute condition) and, if valid, returns a short-lived GCP credential. The `google-github-actions/auth` action calls STS automatically — you just provide the provider resource name.

**Q: If the pool already existed for Terraform, how did you ensure adding a GitHub provider didn't break Terraform?**
Providers within a pool are independent — adding a new provider does not modify or affect existing providers. The `terraform-cloud` provider's attribute condition and service account binding are unchanged. The only shared resource is the pool itself, which is just a logical container. Terraform Cloud's authentication was tested after adding the GitHub provider and continued to work correctly.

---

## Part 6 — Security Practices

This section documents every security control implemented in the project, what problem each one solves, and what is intentionally not implemented because this is a POC.

---

### What is implemented

#### 1. Keyless authentication — Workload Identity Federation

**Where:** GitHub Actions → GCP Artifact Registry

**What:** No service account key file is ever created. GitHub Actions authenticates via a short-lived OIDC token exchanged for a temporary GCP access token (~1 hour lifetime).

**Why it matters:** Service account keys are long-lived credentials — a leaked key gives permanent access until manually rotated. WIF tokens expire automatically and are scoped to a specific repo.

**Enforced by:** GCP org policy `constraints/iam.disableServiceAccountKeyCreation` — key creation is blocked at the organisation level, not just by convention.

---

#### 2. Principle of least privilege — service account permissions

**Where:** `github-actions-cicd` service account

**What:** The CI/CD service account has only `roles/artifactregistry.writer` — the minimum needed to push Docker images. It cannot read secrets, modify the cluster, or access any other GCP service.

**Why it matters:** If the GitHub Actions pipeline is compromised, the blast radius is limited to Artifact Registry writes. It cannot delete the cluster, read the database, or escalate privileges.

---

#### 3. Secrets separated from config — Kubernetes Secret vs ConfigMap

**Where:** `k8s/postgres-secret.yaml` and `k8s/configmap.yaml`

**What:** Database credentials (`DB_NAME`, `DB_USER`, `DB_PASS`) are stored in a Kubernetes Secret. Non-sensitive config (`DB_HOST`, `DB_PORT`) is in a ConfigMap. Pods reference them via `secretKeyRef` and `configMapKeyRef` — credentials are never hardcoded in YAML.

**Why it matters:** Kubernetes Secrets are stored separately from other resources, can be RBAC-restricted, and are never printed in `kubectl describe deployment` output. Hardcoded credentials in YAML would be committed to Git.

---

#### 4. Network isolation — NetworkPolicy

**Where:** `k8s/network-policy.yaml`

**What:** A Kubernetes NetworkPolicy restricts ingress to the postgres pod — only pods with label `app=backend` can connect to port 5432. All other pods (frontend, ArgoCD, ingress controller) are blocked.

**Why it matters:** Without a NetworkPolicy, any pod in the cluster can reach the database — a compromised frontend pod could directly query or drop tables. The NetworkPolicy enforces that only the backend service layer can access the database.

```yaml
ingress:
  - from:
      - podSelector:
          matchLabels:
            app: backend    # only backend pods
    ports:
      - port: 5432          # only postgres port
```

---

#### 5. Resource limits on all pods

**Where:** All three deployments — backend, frontend, postgres

**What:** Every pod has both `requests` (guaranteed allocation) and `limits` (hard ceiling):

| Pod | CPU request | CPU limit | Memory request | Memory limit |
|---|---|---|---|---|
| backend | 100m | 500m | 128Mi | 256Mi |
| frontend | 50m | 200m | 64Mi | 128Mi |
| postgres | 100m | 500m | 256Mi | 512Mi |

**Why it matters:** Without limits, a single runaway pod can exhaust all node resources and starve other pods — effectively a denial-of-service within the cluster. Limits enforce a hard boundary. Requests ensure the scheduler places pods only on nodes with sufficient capacity.

---

#### 6. Sensitive files excluded from Git — .gitignore

**Where:** `.gitignore`

**What:** The following are explicitly excluded from the git repository:

```
terraform/*.tfvars        # project IDs, variable values
terraform/*.tfstate       # infrastructure state (contains resource IDs, sensitive outputs)
*.env                     # environment files
*.pem / *.key / *.p12     # certificate and key files
credentials.json          # GCP service account keys (if ever downloaded)
service-account*.json     # SA key files
backend/items.db          # SQLite runtime data (now replaced by postgres)
```

**Why it matters:** Terraform state files contain sensitive infrastructure details including cluster endpoints and sensitive outputs. Committing them exposes the entire infrastructure topology. Credential files committed to Git are a leading cause of cloud account compromise.

---

#### 7. Remote Terraform state — HCP Terraform

**Where:** `terraform/main.tf` — `cloud {}` block

**What:** Terraform state is stored in HCP Terraform (app.terraform.io), not locally. State is encrypted at rest, access-controlled, and locked during applies.

**Why it matters:** Local state files are frequently accidentally committed to Git or left on developer machines. Remote state with locking prevents concurrent applies that could corrupt infrastructure. HCP Terraform provides an audit trail of every plan and apply.

---

#### 8. GKE node auto-repair and auto-upgrade

**Where:** `terraform/main.tf` — node pool `management` block

**What:**
```hcl
management {
  auto_repair  = true   # Google replaces unhealthy nodes automatically
  auto_upgrade = true   # Google patches node OS and kubelet automatically
}
```

**Why it matters:** `auto_repair` removes nodes that fail health checks and replaces them — no manual intervention for node failures. `auto_upgrade` ensures nodes receive OS security patches and kubelet upgrades on the GKE REGULAR release channel — CVEs in the node OS are patched without manual action.

---

#### 9. Minimal GitHub Actions permissions

**Where:** `.github/workflows/deploy.yaml` — `permissions` block on each job

**What:** Each job declares only the permissions it needs:

| Job | Permissions | Why |
|---|---|---|
| build-backend / build-frontend | `contents: read`, `id-token: write` | Read code, request OIDC token for WIF |
| update-manifests | `contents: write` | Commit and push manifest changes |

**Why it matters:** GitHub Actions jobs run with `GITHUB_TOKEN` by default. Without explicit `permissions`, jobs inherit broad defaults. Declaring minimal permissions follows least privilege — a compromised build step cannot, for example, delete branches or modify repository settings.

---

#### 10. WIF attribute condition — repo-scoped trust

**Where:** WIF provider `github-actions`

**What:**
```
attribute-condition: assertion.repository == 'vignesh-cybertek/devops'
```

**Why it matters:** Without this condition, any GitHub Actions job across all of GitHub (any public repo, any fork) could authenticate as the GCP service account. The condition locks trust to exactly one repository. Even within the same GitHub organisation, other repos cannot authenticate.

---

### What is NOT implemented (POC trade-offs)

These are known gaps — acceptable for a POC but should be addressed before production:

| Gap | Risk | Production fix |
|---|---|---|
| `allow_origins: ["*"]` in CORS | Any website can call the API | Restrict to known frontend domain |
| Kubernetes Secrets stored as plaintext in Git | Credentials in repo | Use Sealed Secrets or GCP Secret Manager |
| No TLS / HTTPS on ingress | Traffic unencrypted | Add cert-manager + Let's Encrypt |
| No RBAC on cluster | Any authenticated user has broad access | Define Roles and RoleBindings per service |
| `deletion_protection = false` on GKE cluster | Cluster can be deleted by mistake | Set to `true` in production |
| Postgres password is weak (`itemspass`) | Brute-forceable | Generate a strong random password |
| No pod security context | Containers run as root by default | Add `securityContext: runAsNonRoot: true` |
| No audit logging on GKE | Cannot detect unauthorised kubectl access | Enable GKE audit logs in Cloud Logging |
| No Postgres backups | Data loss on PVC corruption | Schedule `pg_dump` to Cloud Storage |
| Single postgres replica | No HA for database | Use CloudNativePG operator |

---

### Security posture summary

| Layer | Control | Status |
|---|---|---|
| GCP authentication | Workload Identity Federation (keyless) | Implemented |
| IAM | Least privilege service account | Implemented |
| Secrets management | Kubernetes Secret (not in env vars) | Implemented |
| Network | NetworkPolicy — postgres isolated | Implemented |
| Resource protection | CPU/memory limits on all pods | Implemented |
| Git hygiene | .gitignore for credentials and state | Implemented |
| State security | Remote encrypted state (HCP Terraform) | Implemented |
| Node security | Auto-repair + auto-upgrade | Implemented |
| Pipeline permissions | Minimal GITHUB_TOKEN scopes | Implemented |
| API security | CORS open (`*`) | Gap — POC only |
| Transport security | No TLS | Gap — POC only |
| Secret encryption | Kubernetes Secret (base64, not encrypted) | Gap — POC only |
| Container security | Runs as root, no securityContext | Gap — POC only |

---

## Part 7 — Drift Detection and Hardening

### What is drift

**Drift** is when the actual state of the cluster no longer matches what is defined in Git. It happens when:
- Someone runs `kubectl scale`, `kubectl set image`, or `kubectl edit` manually on the live cluster
- A pod restarts and picks up a different config
- A node is replaced and a resource is not recreated correctly
- An operator or admission webhook modifies a resource after apply

Without drift detection, the cluster silently diverges from Git — you lose the guarantee that what's in Git is what's running.

---

### How drift is handled in this POC

ArgoCD is configured with two flags that together eliminate drift:

```bash
argocd app create sample-poc \
  --sync-policy automated \   # auto-deploy on every Git change
  --auto-prune \              # delete resources removed from Git
  --self-heal \               # re-sync if cluster state drifts from Git
  --grpc-web
```

#### `--self-heal` — continuous drift correction

ArgoCD continuously compares the live cluster state against the Git manifests. If they differ — regardless of how the drift happened — ArgoCD re-applies the Git version.

```
Someone runs: kubectl scale deployment backend-deployment --replicas=5
                        │
                        ▼
ArgoCD detects: live replicas=5, Git says replicas=2  → DRIFT
                        │
                        ▼
ArgoCD re-applies backend-deployment.yaml from Git
                        │
                        ▼
Cluster restored: replicas=2  (Git wins)
```

**Why this matters:** Manual changes to production are a leading cause of incidents — an untested `kubectl edit` that "fixes" one thing breaks another. `--self-heal` enforces Git as the single source of truth. Any change that isn't in Git is reverted.

#### `--auto-prune` — removes orphaned resources

If a manifest is deleted from Git (e.g. you remove `network-policy.yaml`), ArgoCD deletes the corresponding resource from the cluster. Without `--auto-prune`, deleted manifests leave orphaned resources running indefinitely.

```
Git: network-policy.yaml deleted → git push
                        │
                        ▼
ArgoCD detects: NetworkPolicy exists in cluster, not in Git
                        │
                        ▼
ArgoCD deletes NetworkPolicy from cluster
```

#### `--sync-policy automated` — continuous deployment

ArgoCD polls the Git repo every ~3 minutes. When a manifest changes (e.g. a new image tag from GitHub Actions), it applies the change immediately without manual intervention.

---

### Drift detection flow

```
Every ~3 minutes:

ArgoCD repo-server clones latest k8s/ from GitHub
        │
        ▼
ArgoCD application-controller diffs Git vs live cluster
        │
        ├── No diff → Status: Synced ✓  (nothing to do)
        │
        └── Diff found → Status: OutOfSync
                │
                └── self-heal enabled?
                        │
                        ├── Yes → auto-apply Git version → Status: Synced
                        │
                        └── No  → alert only, wait for manual sync
```

---

### What is hardening

**Hardening** is reducing the attack surface of a running system — making it harder for an attacker to exploit a vulnerability, escalate privileges, or move laterally. It operates at multiple layers:

| Layer | What hardening means |
|---|---|
| Node OS | Minimal OS, read-only root fs, verified boot |
| Container runtime | Non-root user, no extra capabilities, read-only filesystem |
| Kubernetes | RBAC, NetworkPolicy, PodSecurityContext |
| Application | Minimal CORS, TLS, input validation |
| Infrastructure | Deletion protection, audit logging, encrypted secrets |

---

### Hardening implemented in this POC

#### Node-level hardening — COS_CONTAINERD

```hcl
image_type = "COS_CONTAINERD"
```

Container-Optimized OS (COS) is Google's minimal, hardened OS for GKE nodes:

| COS feature | Security benefit |
|---|---|
| Read-only root filesystem | Attackers cannot write to the OS layer |
| Verified boot | Node firmware and OS are cryptographically verified at boot |
| Minimal package set | No SSH server, no package manager, no shell by default — tiny attack surface |
| containerd runtime | No Docker daemon — eliminates the Docker socket attack vector |
| Automatic kernel updates | Kernel CVEs patched via auto-upgrade |

#### Node auto-repair and auto-upgrade

```hcl
management {
  auto_repair  = true
  auto_upgrade = true
}
release_channel { channel = "REGULAR" }
```

| Setting | Hardening effect |
|---|---|
| `auto_repair` | Unhealthy nodes (failed health checks) are automatically replaced — no long-lived compromised nodes |
| `auto_upgrade` | Node OS and kubelet receive security patches on the REGULAR cadence (~2–4 weeks after release) |
| `REGULAR` channel | Tested cadence — not bleeding edge, not stale |

#### Network hardening — NetworkPolicy

Restricts lateral movement within the cluster. Even if the frontend pod is compromised, it cannot reach the database:

```
frontend pod  --X-->  postgres:5432   (blocked by NetworkPolicy)
backend pod   ──────> postgres:5432   (allowed)
```

#### Resource limits — DoS hardening

Prevents a compromised or buggy pod from exhausting node resources:

```yaml
resources:
  limits:
    cpu: 500m      # hard ceiling — throttled if exceeded
    memory: 256Mi  # hard ceiling — OOMKilled if exceeded
```

---

### Hardening NOT implemented (POC gaps)

#### Pod security context — containers run as root

**What's missing:**
```yaml
# Not present in any deployment
securityContext:
  runAsNonRoot: true
  runAsUser: 1000
  allowPrivilegeEscalation: false
  readOnlyRootFilesystem: true
  capabilities:
    drop: ["ALL"]
```

**Risk:** Containers default to running as root (UID 0). A code injection vulnerability in the FastAPI backend gives an attacker root inside the container. Combined with a container escape CVE, this could mean root on the node.

**Production fix:** Add `securityContext` to all three deployments (backend, frontend, postgres). Note: PostgreSQL requires `runAsUser: 999` (the postgres user in the official image).

---

#### No RBAC — all authenticated users have broad cluster access

**What's missing:** No `Role`, `ClusterRole`, `RoleBinding`, or `ClusterRoleBinding` resources are defined.

**Risk:** Any user or service account that can authenticate to the cluster API can read Secrets, exec into pods, or delete Deployments.

**Production fix:**
```yaml
kind: Role
metadata:
  name: backend-role
rules:
  - apiGroups: [""]
    resources: ["secrets"]
    verbs: ["get"]           # backend can read its own secret only
---
kind: RoleBinding
subjects:
  - kind: ServiceAccount
    name: backend-sa
roleRef:
  name: backend-role
```

---

#### No TLS — traffic is unencrypted

**What's missing:** The ingress serves HTTP only. No cert-manager, no TLS secret.

**Risk:** All API responses, form submissions, and session tokens between browser and GCP LoadBalancer are transmitted in plaintext and can be intercepted.

**Production fix:** cert-manager + Let's Encrypt:
```yaml
annotations:
  cert-manager.io/cluster-issuer: letsencrypt-prod
spec:
  tls:
    - hosts: [your-domain.com]
      secretName: tls-secret
```

---

### Drift vs hardening — summary

| Concept | What it protects against | How handled in POC |
|---|---|---|
| **Drift detection** | Cluster diverging from Git (manual changes, restarts) | ArgoCD `--self-heal` + `--auto-prune` |
| **Node hardening** | OS-level vulnerabilities, kernel CVEs | COS_CONTAINERD + auto_upgrade |
| **Network hardening** | Lateral movement between pods | NetworkPolicy — postgres isolated |
| **Resource hardening** | DoS from runaway pods | CPU/memory limits on all pods |
| **Container hardening** | Root privilege escalation inside containers | Not implemented — POC gap |
| **RBAC hardening** | Unauthorised cluster API access | Not implemented — POC gap |
| **Transport hardening** | Traffic interception (MITM) | Not implemented — POC gap |

### Common interview questions — drift and hardening

**Q: What is GitOps drift and how does ArgoCD handle it?**
Drift is when the live cluster state differs from the Git manifest. ArgoCD's `--self-heal` flag continuously compares Git to the cluster and re-applies Git whenever a difference is found — Git always wins. `--auto-prune` removes cluster resources that no longer exist in Git, preventing orphaned resources from accumulating.

**Q: What happens if someone manually scales a deployment in production?**
With `--self-heal` enabled, ArgoCD detects the replica count mismatch within ~3 minutes and re-applies the Git value. The manual change is reverted automatically. This is intentional — the only way to change the cluster is through Git.

**Q: What is the difference between hardening and security controls?**
Security controls prevent specific attacks (firewall, authentication, secrets management). Hardening reduces the attack surface — it limits what an attacker can do if a control fails. For example, a NetworkPolicy is a security control (prevents frontend → postgres). Running containers as non-root is hardening — if the app is exploited, the attacker gets a limited user, not root.

**Q: What is COS and why does it matter for Kubernetes security?**
Container-Optimized OS is Google's minimal hardened OS for GKE nodes. It has a read-only root filesystem, no SSH server, no package manager, and uses verified boot. The attack surface is far smaller than a general-purpose OS. Combined with `auto_upgrade`, kernel CVEs are patched automatically without manual intervention.

**Q: What is the risk of not setting resource limits?**
Without limits, a single pod can consume all CPU and memory on a node — starving other pods into OOMKilled or throttled states. This is a denial-of-service from within the cluster. It also makes capacity planning impossible since a pod's actual resource consumption is unbounded.

---

## Part 8 — Ansible in the Architecture

### Ansible core concepts

Before understanding how Ansible is used in this project, it helps to understand what the building blocks are.

#### Playbook

A playbook is a YAML file that defines a set of automation tasks to run against a group of hosts. It is the main unit of work in Ansible — the equivalent of a script, but structured and idempotent.

```yaml
# Minimal playbook structure
- name: My playbook              # human-readable name
  hosts: gke                     # which hosts from inventory to target
  gather_facts: false            # skip OS fact collection (not needed for kubectl tasks)

  tasks:
    - name: Configure kubectl    # task name — shown in output
      command: >
        gcloud container clusters get-credentials sample-poc-cluster
        --zone us-central1-a
      changed_when: false        # this task never changes state — always "ok"

    - name: Create namespace
      command: kubectl create namespace argocd
      register: result           # save output for use in later tasks
      ignore_errors: true        # don't stop if namespace already exists
```

A playbook can contain multiple **plays** — each play targets a different host group and runs a different set of tasks.

---

#### Task

A task is a single unit of work — it calls one Ansible **module** with specific arguments.

```yaml
tasks:
  - name: Apply Kubernetes manifest       # descriptive name
    kubernetes.core.k8s:                  # module: kubernetes.core collection
      state: present                      # desired state
      definition:                         # the K8s resource definition
        apiVersion: v1
        kind: Secret
        metadata:
          name: postgres-secret
        stringData:
          POSTGRES_PASSWORD: "{{ db_pass }}"
```

Each task returns one of four statuses:
- `ok` — task ran, no change needed
- `changed` — task ran and made a change
- `skipped` — `when:` condition was false
- `failed` — task failed (stops playbook unless `ignore_errors: true`)

---

#### Module

A module is a pre-built function that Ansible calls to perform a specific action. Modules are idempotent — they check current state before acting.

| Module | What it does | Used in this project |
|---|---|---|
| `command` | Runs a shell command | `kubectl`, `gcloud`, `argocd` CLI calls |
| `shell` | Runs a shell command with pipes/redirects | Secret piping, complex commands |
| `kubernetes.core.k8s` | Creates/updates K8s resources | Secrets, ClusterRole, RoleBinding |
| `wait_for` | Waits for a port or file to be available | Port-forward readiness check |
| `debug` | Prints a message | Status output at end of playbook |
| `fail` | Stops playbook with an error message | Input validation |
| `import_playbook` | Includes another playbook | Disaster recovery wrapping others |

---

#### Inventory

The inventory tells Ansible which hosts to connect to and how. In this project, all tasks run locally (using the local `kubectl` and `gcloud` CLIs) so the inventory is minimal:

```ini
# inventory/hosts.ini
[gke]
localhost ansible_connection=local   # connect to localhost, not SSH

[gke:vars]
project_id=project-2ebacf4c-df2d-4e62-b11
cluster_name=sample-poc-cluster
cluster_zone=us-central1-a
```

`ansible_connection=local` means Ansible runs all tasks in the current shell — no SSH needed. This is the right pattern when managing Kubernetes and GCP via CLIs that are already authenticated locally.

---

#### Variables

Variables make playbooks reusable across environments. They are defined in `group_vars/gke.yml` and referenced with `{{ }}`:

```yaml
# group_vars/gke.yml
cluster_name: sample-poc-cluster
argocd_repo: https://github.com/vignesh-cybertek/devops.git

# In a playbook task:
- name: Add GitHub repo to ArgoCD
  command: argocd repo add {{ argocd_repo }} --grpc-web
```

Override at runtime with `-e`:
```bash
ansible-playbook bootstrap-cluster.yml -e "cluster_name=staging-cluster"
```

Variable precedence (lowest to highest):
```
group_vars/   →   host_vars/   →   -e (extra vars at runtime)
```

---

#### Register and conditionals

`register` captures a task's output. `when` uses it to control whether the next task runs:

```yaml
- name: Check if ArgoCD namespace exists
  command: kubectl get namespace argocd
  register: ns_check          # save return code + stdout
  ignore_errors: true         # don't stop if it fails (namespace not found)

- name: Create ArgoCD namespace
  command: kubectl create namespace argocd
  when: ns_check.rc != 0      # only create if the check failed (doesn't exist)
```

This is how idempotency is implemented — check state, act only if needed.

---

#### Handlers

Handlers are tasks that only run when notified by another task — typically used to restart a service only if its config changed:

```yaml
tasks:
  - name: Update Kubernetes Secret
    kubernetes.core.k8s:
      definition: ...
    notify: restart backend      # trigger handler only if this task changed something

handlers:
  - name: restart backend
    command: kubectl rollout restart deployment/backend-deployment
```

The handler runs once at the end of the play, even if notified multiple times. Used in `rotate-secrets.yml` — the backend only restarts if the secret actually changed.

---

#### no_log

Prevents sensitive values from appearing in Ansible output or logs:

```yaml
- name: Fetch postgres password
  command: gcloud secrets versions access latest --secret=postgres-password
  register: db_password
  no_log: true             # password never printed to terminal or log file
```

Used on every task that handles credentials in this project.

---

### Playbook anatomy — bootstrap-cluster.yml explained

```
ansible/playbooks/bootstrap-cluster.yml
│
├── Play: "Bootstrap GKE cluster"
│     hosts: gke (localhost, local kubectl)
│
├── Task 1: Configure kubectl credentials
│     module: command
│     idempotency: changed_when=false (always safe to re-run)
│
├── Task 2: Check if ingress-nginx exists
│     module: command (kubectl get namespace)
│     register: ingress_ns
│     ignore_errors: true
│
├── Task 3: Install ingress controller
│     module: command (kubectl apply)
│     when: ingress_ns.rc != 0    ← only if Task 2 failed (not installed)
│
├── Task 4: Wait for ingress ready
│     module: command (kubectl wait)
│
├── Task 5-6: Check + create argocd namespace
│     same check-then-act pattern
│
├── Task 7-8: Check + install ArgoCD
│     same check-then-act pattern
│
├── Task 9: Wait for ArgoCD server ready
│     module: command (kubectl wait --for=condition=available)
│
├── Task 10: Get ArgoCD admin password
│     module: shell (kubectl get secret | base64 -d)
│     register: argocd_password
│     no_log: true
│
├── Task 11-12: Check + start port-forward
│     module: shell (background process)
│     module: wait_for (port 8443)
│
├── Task 13: ArgoCD CLI login
│     module: command (argocd login)
│     no_log: true
│
├── Task 14-15: Check + register GitHub repo
│     register: argocd_repos
│     when: argocd_repo not in argocd_repos.stdout
│
├── Task 16-17: Check + create ArgoCD Application
│     when: argocd_app.rc != 0
│
├── Task 18-20: Apply ConfigMap, NetworkPolicy, HPA
│     module: command (kubectl apply)
│
├── Task 21: Trigger ArgoCD sync
│     module: command (argocd app sync)
│
└── Task 22-23: Wait for healthy + print status
      module: command (argocd app wait)
      module: debug
```

---

### What gap Ansible fills

The current stack covers three layers cleanly:

```
Terraform       → provisions GCP infrastructure (cluster, nodes, WIF, registry)
Kubernetes      → runs and manages containers
ArgoCD          → keeps cluster in sync with Git manifests
GitHub Actions  → builds images, updates manifests on code push
```

The gap is **everything between infrastructure provisioning and running containers** — cluster bootstrap, one-time operational tasks, secret provisioning, and cross-cutting configuration that doesn't belong in Terraform or Kubernetes manifests.

---

### Where Ansible adds value in this architecture

#### 1. Cluster bootstrap automation — biggest value

After `terraform apply` creates the GKE cluster, the following must be run manually in order:

```bash
gcloud container clusters get-credentials sample-poc-cluster ...
kubectl apply -f https://.../ingress-nginx/...     # install ingress controller
kubectl wait --for=condition=ready ...
kubectl create namespace argocd
kubectl apply -f https://.../argocd/...            # install ArgoCD
kubectl wait --for=condition=available ...
argocd login localhost:8443 ...
argocd repo add https://github.com/vignesh-cybertek/devops.git ...
argocd app create sample-poc --sync-policy automated --self-heal ...
kubectl apply -f k8s/postgres-secret.yaml
kubectl apply -f k8s/
```

Each step must succeed before the next. If it fails halfway, the state is unknown.

With Ansible, this becomes a single idempotent playbook:

```bash
ansible-playbook playbooks/bootstrap-cluster.yml
```

Safe to re-run — if the ingress controller is already installed, that task is skipped. If ArgoCD is already running, the app create step is skipped.

---

#### 2. Secret provisioning without credentials in Git

The current gap: `k8s/postgres-secret.yaml` has credentials committed to Git. Ansible bridges GCP Secret Manager and the Kubernetes Secret:

```yaml
- name: Create postgres secret from Secret Manager
  kubernetes.core.k8s:
    definition:
      apiVersion: v1
      kind: Secret
      metadata:
        name: postgres-secret
      stringData:
        POSTGRES_PASSWORD: "{{ lookup('google.cloud.gcp_secret',
                                      'postgres-password',
                                      project='project-2ebacf4c-df2d-4e62-b11') }}"
```

No credentials in Git. Ansible fetches at runtime and applies to the cluster.

---

#### 3. Operational tasks that span multiple systems

| Task | What Ansible does |
|---|---|
| Rotate postgres password | Fetch from Secret Manager → update K8s Secret → rollout restart backend |
| Add a new developer | Grant GCP IAM role + update kubeconfig + add to GitHub org |
| Disaster recovery | Full cluster rebuild — re-run bootstrap playbook after `terraform apply` |
| Environment promotion | Apply same `k8s/` manifests to staging → prod with different variable files |

---

### Updated architecture with Ansible

```
Developer pushes code
        │
        ▼
GitHub Actions
  builds image → Artifact Registry
  updates k8s manifest → Git
        │
        ▼
ArgoCD detects manifest change
  deploys to GKE cluster
        │
        ▼
GKE cluster (provisioned by Terraform)
  Kubernetes manages pods, services, ingress, HPA, NetworkPolicy
        │
        ▲
        │  cluster bootstrap + operational tasks
Ansible
  ├── bootstrap-cluster.yml      runs after terraform apply
  ├── rotate-secrets.yml         operational — secret rotation
  ├── add-developer.yml          IAM + access provisioning
  └── disaster-recovery.yml      full cluster rebuild
        │
        ▲
Terraform
  GKE cluster, node pool, Artifact Registry, WIF pool
```

---

### Updated tool responsibility split

| Layer | Tool | What it manages |
|---|---|---|
| Infrastructure provisioning | Terraform | GKE cluster, node pool, GCP resources, WIF |
| Cluster bootstrap | Ansible | Ingress controller, ArgoCD install, deploy order |
| Secret provisioning | Ansible | Fetches from Secret Manager, creates K8s Secrets |
| Configuration management | Ansible | Access management, OS config, operational tasks |
| Container orchestration | Kubernetes | Pods, services, ingress, HPA, NetworkPolicy |
| Drift detection + GitOps | ArgoCD | Keeps cluster continuously in sync with Git |
| CI/CD pipeline | GitHub Actions | Builds images, updates manifests on code push |
| Image storage | Artifact Registry | Docker images (AMD64) |

---

### What Ansible does NOT replace

| Tool | Why it stays |
|---|---|
| Terraform | Stateful plan/apply cycle with infrastructure drift detection — Ansible has no state file or plan preview |
| ArgoCD | Ansible runs once; ArgoCD runs continuously and self-heals — cannot replace a continuous reconciliation loop |
| GitHub Actions | Ansible does not trigger on git push events — not an event-driven CI system |
| Kubernetes | Ansible can call the K8s API but does not replace the pod scheduling and control loop |

---

### Key distinction — Terraform vs Ansible vs ArgoCD

```
Terraform  = declarative + stateful
             "build the platform once, track what was created"

Ansible    = procedural + idempotent
             "configure and operate the platform"

ArgoCD     = continuous + self-healing
             "keep the app matching Git forever"
```

The three are complementary across the infrastructure lifecycle:

```
Day 0 — Terraform:  provision the cluster
Day 1 — Ansible:    configure and bootstrap the cluster
Day 2 — ArgoCD:     run and maintain the application continuously
```

---

### Common interview questions — Ansible

**Q: What is the difference between Ansible and Terraform?**
Terraform is declarative and stateful — you describe the desired end state, Terraform figures out how to reach it and tracks what it created in a state file. Ansible is procedural and idempotent — you write tasks that run in order, with no state file. Terraform is better for infrastructure lifecycle (create, modify, destroy). Ansible is better for configuration and operational tasks where you want step-by-step control.

**Q: What is idempotency and why does it matter for Ansible?**
An idempotent operation produces the same result whether it runs once or ten times. In Ansible, if a task installs a package that's already installed, it skips it. This is critical for automation — you can re-run a playbook after a failure without worrying about duplicate resources or conflicting state.

**Q: Why use Ansible for cluster bootstrap instead of a shell script?**
A shell script runs linearly — if it fails halfway, you don't know which steps completed. Ansible tracks each task's result, can be re-run safely, handles conditionals (`when: not argocd_installed`), and provides structured output with clear pass/fail per task. Shell scripts become fragile as the number of steps grows.

**Q: How does Ansible complement ArgoCD rather than replacing it?**
Ansible runs once per invocation — applies a playbook and exits. ArgoCD runs continuously — watches Git every 3 minutes and corrects drift. For initial setup (install ArgoCD, create the Application), Ansible is the right tool. For ongoing deployment and drift correction, ArgoCD is the right tool. Ansible has no drift detection.

**Q: Where does secret management fit with Ansible?**
Ansible bridges the gap between a secrets store (GCP Secret Manager) and the system that needs the secret (Kubernetes Secret). It fetches the secret at runtime, applies it to the cluster, and exits — the secret never touches Git or the pipeline. This is more secure than storing secrets in Git and more flexible than hardcoding them in manifests.

---

### Ansible directory structure

```
ansible/
├── ansible.cfg                     # default inventory, callback, collection path
├── requirements.yml                # Ansible Galaxy collections to install
├── inventory/
│   └── hosts.ini                   # cluster connection (localhost, local kubectl)
├── group_vars/
│   └── gke.yml                     # shared variables (project ID, cluster name, registry)
└── playbooks/
    ├── bootstrap-cluster.yml       # Day 1 — full cluster setup after terraform apply
    ├── provision-secrets.yml       # fetch from Secret Manager → create K8s Secret
    ├── rotate-secrets.yml          # rotate postgres password end-to-end
    ├── add-developer.yml           # grant GCP IAM + Kubernetes RBAC to new developer
    └── disaster-recovery.yml       # full cluster rebuild (wraps the above)
```

---

### Installation and setup

#### 1. Install Ansible

```bash
pip install ansible
# or
brew install ansible
```

#### 2. Install required Ansible collections

```bash
cd ansible
ansible-galaxy collection install -r requirements.yml
```

This installs:
- `kubernetes.core` — `k8s` module for creating/updating Kubernetes resources
- `google.cloud` — GCP Secret Manager lookup plugin

#### 3. Authenticate to GCP

```bash
gcloud auth login
gcloud auth application-default login   # required for google.cloud collection
gcloud config set project project-2ebacf4c-df2d-4e62-b11
```

#### 4. Verify inventory

```bash
cd ansible
ansible all -i inventory/hosts.ini -m ping
```

Expected:
```
localhost | SUCCESS => { "ping": "pong" }
```

---

### How to run each playbook

#### Bootstrap the cluster (run once after terraform apply)

```bash
cd ansible
ansible-playbook playbooks/bootstrap-cluster.yml
```

What it does, in order:
1. Configures `kubectl` credentials for GKE
2. Installs nginx Ingress Controller (skipped if already present)
3. Creates `argocd` namespace (skipped if exists)
4. Installs ArgoCD (skipped if already running)
5. Retrieves ArgoCD admin password
6. Starts port-forward to ArgoCD server
7. Logs in with ArgoCD CLI
8. Registers the GitHub repo in ArgoCD
9. Creates the ArgoCD Application with `--self-heal --auto-prune`
10. Applies ConfigMap, NetworkPolicy, HPA manifests
11. Triggers first ArgoCD sync and waits for healthy status

Sample output:
```
PLAY [Bootstrap GKE cluster] ***********************************************

TASK [Configure kubectl credentials for GKE cluster] **********************
ok: [localhost]

TASK [Check if ingress-nginx is already installed] *************************
fatal: [localhost]: FAILED! => (skipping — namespace not found)
...ignored

TASK [Install nginx Ingress Controller] ************************************
changed: [localhost]

TASK [Wait for ingress controller to be ready] *****************************
ok: [localhost]

...

TASK [Print status] ********************************************************
ok: [localhost] => {
    "msg": [
        "Name:    argocd/sample-poc",
        "Sync:    Synced",
        "Health:  Healthy"
    ]
}

PLAY RECAP *****************************************************************
localhost    : ok=18   changed=6   unreachable=0   failed=0
```

---

#### Provision secrets from GCP Secret Manager

```bash
ansible-playbook playbooks/provision-secrets.yml
```

Fetches the postgres password from GCP Secret Manager and creates the `postgres-secret` Kubernetes Secret. Run this instead of committing `postgres-secret.yaml` to Git.

**Prerequisite:** Create the secret in Secret Manager first (one time):

```bash
echo -n "your-strong-password" | \
  gcloud secrets create postgres-password \
  --data-file=- \
  --project=project-2ebacf4c-df2d-4e62-b11
```

---

#### Rotate the postgres password

```bash
ansible-playbook playbooks/rotate-secrets.yml
```

Generates a new 32-character random password and:
1. Stores it as a new version in GCP Secret Manager
2. Updates the postgres user password inside the database (`ALTER USER`)
3. Updates the Kubernetes Secret
4. Rolls out the backend deployment to pick up the new password

No downtime — backend pods roll one at a time.

---

#### Add a new developer

```bash
ansible-playbook playbooks/add-developer.yml \
  -e "developer_email=newdev@example.com developer_name=newdev"
```

Grants:
- `roles/viewer` on the GCP project
- `roles/container.developer` (get credentials, list pods)
- `developer-readonly` ClusterRole in Kubernetes (get/list pods, deployments, services, logs — no secrets, no exec)

---

#### Disaster recovery — full cluster rebuild

```bash
# 1. Recreate the cluster with Terraform
cd terraform && terraform apply

# 2. Run disaster recovery playbook
cd ../ansible
ansible-playbook playbooks/disaster-recovery.yml
```

Runs `provision-secrets.yml` then `bootstrap-cluster.yml` in order. Fully restores the cluster from zero — all state is in Git (manifests) and GCP Secret Manager (credentials).

---

### How idempotency works in practice

Re-running any playbook is safe. Each task checks state before acting:

```yaml
- name: Check if ArgoCD is already installed        # check first
  command: kubectl get deployment argocd-server -n argocd
  register: argocd_installed
  ignore_errors: true

- name: Install ArgoCD                              # only run if not present
  command: kubectl apply -f https://.../install.yaml
  when: argocd_installed.rc != 0                   # rc=0 means already exists → skip
```

If you re-run `bootstrap-cluster.yml` after a partial failure:
- Already-completed steps show `ok` (no change)
- Failed steps run again
- Nothing is duplicated or corrupted

---

### Variables and how to override them

All variables are defined in `group_vars/gke.yml`. Override at runtime with `-e`:

```bash
# Use a different cluster
ansible-playbook playbooks/bootstrap-cluster.yml \
  -e "cluster_name=staging-cluster cluster_zone=us-east1-b"

# Use a different ArgoCD repo
ansible-playbook playbooks/bootstrap-cluster.yml \
  -e "argocd_repo=https://github.com/vignesh-cybertek/devops-staging.git"
```

This makes the same playbooks reusable across environments (dev, staging, prod) by changing only the variables.

---

## Part 9 — Enterprise Architecture

This section explains how the POC patterns scale to a production enterprise deployment — covering multi-environment Terraform, GitOps at scale with ArgoCD, Ansible for fleet operations, Kubernetes hardening, security policy enforcement, and SSO integration.

---

### Enterprise vs POC — what changes

| Concern | POC (this project) | Enterprise |
|---|---|---|
| Environments | 1 (single cluster) | 3+ (dev / staging / prod) |
| Teams | 1 developer | Multiple teams, separate namespaces |
| Clusters | 1 GKE cluster | Per-environment clusters, possibly multi-region |
| Terraform state | 1 workspace | Separate workspace per environment |
| ArgoCD | 1 app, 1 cluster | App-of-Apps pattern, multiple clusters |
| Secrets | K8s Secret in Git | GCP Secret Manager + Sealed Secrets / External Secrets |
| Auth | gcloud login | SSO via OIDC (Google/Okta/Azure AD) |
| Security policy | Manual | OPA/Gatekeeper policy-as-code |
| RBAC | None | Fine-grained per team and namespace |
| Networking | Default VPC | Shared VPC, Private clusters, VPC-SC |
| CI/CD | 1 pipeline | Branch-based promotion pipelines |
| Monitoring | None | Prometheus + Grafana + Alertmanager |

---

### 1. Terraform — Enterprise Patterns

#### Multi-environment with workspaces and modules

The POC uses a single flat `terraform/` folder. Enterprise uses **modules** (reusable components) and **separate state workspaces** per environment.

```
terraform/
├── modules/
│   ├── gke-cluster/          # reusable GKE module
│   │   ├── main.tf
│   │   ├── variables.tf
│   │   └── outputs.tf
│   ├── artifact-registry/    # reusable registry module
│   └── wif/                  # reusable WIF module
├── environments/
│   ├── dev/
│   │   ├── main.tf           # calls modules with dev values
│   │   ├── terraform.tfvars  # dev-specific: e2-small, 1 node
│   │   └── backend.tf        # state in workspace "sample-poc-dev"
│   ├── staging/
│   │   ├── main.tf
│   │   ├── terraform.tfvars  # staging: e2-medium, 2 nodes
│   │   └── backend.tf        # state in workspace "sample-poc-staging"
│   └── prod/
│       ├── main.tf
│       ├── terraform.tfvars  # prod: n2-standard-4, 5 nodes, regional cluster
│       └── backend.tf        # state in workspace "sample-poc-prod"
```

Each environment has isolated state — a `terraform destroy` in dev cannot affect prod.

#### Module example — GKE cluster module

```hcl
# modules/gke-cluster/variables.tf
variable "environment"    { type = string }
variable "node_count"     { type = number }
variable "machine_type"   { type = string }
variable "deletion_protection" { type = bool  default = true }

# environments/prod/main.tf
module "gke" {
  source      = "../../modules/gke-cluster"
  environment = "prod"
  node_count  = 5
  machine_type = "n2-standard-4"
  deletion_protection = true      # enforced in prod
}
```

#### Production-grade GKE settings (not in POC)

```hcl
resource "google_container_cluster" "primary" {
  # Private cluster — nodes have no public IPs
  private_cluster_config {
    enable_private_nodes    = true
    enable_private_endpoint = false
    master_ipv4_cidr_block  = "172.16.0.0/28"
  }

  # Workload Identity on the cluster (not just WIF for CI/CD)
  workload_identity_config {
    workload_pool = "${var.project_id}.svc.id.goog"
  }

  # Binary Authorization — only signed images can run
  binary_authorization {
    evaluation_mode = "PROJECT_SINGLETON_POLICY_ENFORCE"
  }

  # Shielded nodes — hardware-level integrity
  enable_shielded_nodes = true

  # VPC-native networking
  ip_allocation_policy {}

  # Master authorised networks — restrict kubectl access to known CIDRs
  master_authorized_networks_config {
    cidr_blocks {
      cidr_block   = "10.0.0.0/8"
      display_name = "Internal VPN only"
    }
  }
}
```

#### Terraform in CI/CD — automated plan and apply

```
PR opened
  │
  ▼
GitHub Actions: terraform plan
  posts plan output as PR comment
  blocks merge if plan fails
  │
PR merged to main
  │
  ▼
GitHub Actions: terraform apply (auto on merge)
  applies only if plan shows expected changes
  posts apply result to Slack
```

---

### 2. Ansible — Enterprise Fleet Operations

#### Inventory for multiple environments

```ini
# inventory/hosts.ini
[dev]
localhost ansible_connection=local cluster_name=dev-cluster cluster_zone=us-central1-a

[staging]
localhost ansible_connection=local cluster_name=staging-cluster cluster_zone=us-east1-b

[prod]
localhost ansible_connection=local cluster_name=prod-cluster cluster_zone=us-west1-a

[all:vars]
project_id=project-2ebacf4c-df2d-4e62-b11
```

Run against a specific environment:

```bash
ansible-playbook playbooks/bootstrap-cluster.yml -i inventory/hosts.ini -l prod
```

#### Ansible Vault — encrypting sensitive vars

For enterprise, variable files containing sensitive values are encrypted with Ansible Vault:

```bash
# Encrypt a variable file
ansible-vault encrypt group_vars/prod/secrets.yml

# Run playbook — Ansible decrypts at runtime
ansible-playbook playbooks/bootstrap-cluster.yml --ask-vault-pass
# or
ansible-playbook playbooks/bootstrap-cluster.yml --vault-password-file ~/.vault_pass
```

#### Roles — reusable, testable task bundles

For enterprise, tasks are extracted into **roles** — self-contained, versioned, testable units:

```
ansible/
└── roles/
    ├── argocd/               # install + configure ArgoCD
    │   ├── tasks/main.yml
    │   ├── defaults/main.yml # default variable values
    │   ├── handlers/main.yml # restart handlers
    │   └── meta/main.yml     # role dependencies
    ├── ingress-nginx/        # install nginx ingress controller
    ├── gke-access/           # configure kubectl credentials
    └── k8s-secrets/          # provision secrets from Secret Manager
```

Playbooks then become simple role orchestrators:

```yaml
- name: Bootstrap cluster
  hosts: gke
  roles:
    - gke-access
    - ingress-nginx
    - argocd
    - k8s-secrets
```

---

### 3. Kubernetes — Enterprise Patterns

#### Namespace per team

```
Namespace: team-payments      # payments team workloads
Namespace: team-identity      # identity/auth team workloads
Namespace: team-platform      # platform/infra team workloads
Namespace: monitoring         # Prometheus, Grafana
Namespace: argocd             # ArgoCD
Namespace: ingress-nginx      # nginx controller
```

Each namespace has its own:
- ResourceQuota — total CPU/memory limit for the namespace
- LimitRange — default pod limits if not specified
- NetworkPolicy — default deny all, explicit allow per service
- RBAC RoleBindings — team members can only access their namespace

#### ResourceQuota per namespace

```yaml
apiVersion: v1
kind: ResourceQuota
metadata:
  name: team-payments-quota
  namespace: team-payments
spec:
  hard:
    requests.cpu: "4"
    requests.memory: 8Gi
    limits.cpu: "8"
    limits.memory: 16Gi
    pods: "20"
    persistentvolumeclaims: "5"
```

#### Default deny NetworkPolicy

```yaml
# Deny all ingress and egress by default for the namespace
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: default-deny-all
  namespace: team-payments
spec:
  podSelector: {}       # applies to all pods in namespace
  policyTypes:
    - Ingress
    - Egress
```

Then add explicit allow policies per service. Nothing is accessible unless explicitly permitted.

#### Pod Security Standards

```yaml
# Enforce restricted pod security at namespace level (Kubernetes 1.25+)
apiVersion: v1
kind: Namespace
metadata:
  name: team-payments
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
```

`restricted` enforces:
- `runAsNonRoot: true`
- No privilege escalation
- Read-only root filesystem
- All capabilities dropped
- No host network/PID/IPC

---

### 4. ArgoCD — Enterprise GitOps Patterns

#### App-of-Apps pattern

The POC has one ArgoCD Application managing one `k8s/` folder. Enterprise uses **App-of-Apps** — one parent Application that manages multiple child Applications:

```
App-of-Apps (ArgoCD Application)
  │  watches: gitops-repo/apps/
  │
  ├── App: backend           watches: gitops-repo/services/backend/k8s/
  ├── App: frontend          watches: gitops-repo/services/frontend/k8s/
  ├── App: postgres          watches: gitops-repo/services/postgres/k8s/
  ├── App: monitoring        watches: gitops-repo/platform/monitoring/
  └── App: ingress-nginx     watches: gitops-repo/platform/ingress/
```

Each team owns their Application and their `k8s/` folder. Changes to the backend don't trigger a sync of the monitoring stack.

#### Multi-cluster ArgoCD

ArgoCD can manage multiple clusters from one control plane:

```
ArgoCD (management cluster)
  │
  ├── Deploys to: dev-cluster     (auto-sync, no approval)
  ├── Deploys to: staging-cluster (auto-sync, no approval)
  └── Deploys to: prod-cluster    (manual sync, requires approval gate)
```

```bash
# Register a cluster with ArgoCD
argocd cluster add prod-cluster-context \
  --name prod \
  --grpc-web
```

#### Sync waves — controlled deployment order

ArgoCD sync waves control the order resources are applied within a sync:

```yaml
# Apply CRDs first (wave 0), then operators (wave 1), then apps (wave 2)
metadata:
  annotations:
    argocd.argoproj.io/sync-wave: "0"   # CRDs
```

```yaml
metadata:
  annotations:
    argocd.argoproj.io/sync-wave: "1"   # postgres (must be ready before backend)
```

```yaml
metadata:
  annotations:
    argocd.argoproj.io/sync-wave: "2"   # backend (depends on postgres)
```

#### Environment promotion flow

```
Feature branch merged to main
        │
        ▼
GitHub Actions builds image → pushes to Artifact Registry
        │
        ▼
Updates image tag in gitops-repo/services/backend/k8s/dev/
        │
        ▼
ArgoCD auto-syncs to dev cluster (immediate)
        │
        ▼ (automated test gate passes)
        │
Promotion PR: copy dev manifests to staging/
        │
        ▼
ArgoCD auto-syncs to staging cluster
        │
        ▼ (manual approval / change ticket)
        │
Promotion PR: copy staging manifests to prod/
        │
        ▼
ArgoCD syncs to prod (manual trigger only)
```

#### ArgoCD RBAC — team-level access

```yaml
# argocd-rbac-cm ConfigMap
policy.csv: |
  # payments team can sync their own app only
  p, role:payments-team, applications, sync, default/backend, allow
  p, role:payments-team, applications, get,  default/backend, allow

  # platform team can manage everything
  p, role:platform-team, applications, *, */*, allow
  p, role:platform-team, clusters, *, *, allow

  # bind groups to roles (from SSO)
  g, okta-group:payments-engineers, role:payments-team
  g, okta-group:platform-engineers, role:platform-team
```

---

### 5. Security Policy — OPA / Gatekeeper

#### What OPA Gatekeeper does

OPA (Open Policy Agent) Gatekeeper is a policy engine that runs as an **admission controller** — it intercepts every `kubectl apply` and validates the resource against defined policies before allowing it into the cluster.

```
kubectl apply -f backend-deployment.yaml
        │
        ▼
Kubernetes API server
        │
        ▼
Gatekeeper admission webhook
        │  evaluates policy rules
        ├── ALLOW → resource created
        └── DENY  → error returned to user
              "Deployment must have resource limits set"
```

#### Enterprise policy examples

**Policy 1 — All containers must have resource limits:**

```yaml
apiVersion: constraints.gatekeeper.sh/v1beta1
kind: K8sRequiredLimits
metadata:
  name: require-resource-limits
spec:
  match:
    kinds:
      - apiGroups: ["apps"]
        kinds: ["Deployment"]
  parameters:
    limits: ["cpu", "memory"]
    requests: ["cpu", "memory"]
```

**Policy 2 — No containers run as root:**

```yaml
apiVersion: constraints.gatekeeper.sh/v1beta1
kind: K8sNoRootContainers
metadata:
  name: no-root-containers
spec:
  match:
    kinds:
      - apiGroups: ["apps"]
        kinds: ["Deployment", "StatefulSet"]
```

**Policy 3 — Images must come from approved registry:**

```yaml
apiVersion: constraints.gatekeeper.sh/v1beta1
kind: K8sAllowedRepos
metadata:
  name: allowed-repos
spec:
  match:
    kinds:
      - apiGroups: ["apps"]
        kinds: ["Deployment"]
  parameters:
    repos:
      - "us-central1-docker.pkg.dev/project-2ebacf4c-df2d-4e62-b11"
```

This prevents developers from deploying images from Docker Hub or unknown registries.

#### Policy-as-code in Git

Gatekeeper policies live in the GitOps repo — ArgoCD applies them like any other manifest. Policy changes go through PR review, just like application changes.

```
gitops-repo/
└── platform/
    └── gatekeeper/
        ├── require-resource-limits.yaml
        ├── no-root-containers.yaml
        ├── allowed-registries.yaml
        └── require-networkpolicy.yaml
```

---

### 6. SSO — Single Sign-On Integration

#### Why SSO for enterprise

Without SSO:
- Each tool (ArgoCD, GCP, GKE, GitHub) has its own user database
- Developers have separate passwords for each
- When someone leaves, you must revoke access in every system manually
- No central audit trail of who did what across tools

With SSO (e.g. Okta, Azure AD, Google Workspace):
- One identity — log in once, access all tools
- Deprovisioning is instant — remove from IdP, access revoked everywhere
- Group membership controls what you can do in each tool
- Centralised audit log

#### SSO flow — OIDC

```
Developer opens ArgoCD UI
        │
        ▼
ArgoCD redirects to Okta/Google login page
        │
        ▼
Developer logs in with corporate credentials + MFA
        │
        ▼
Okta/Google issues OIDC token with group claims:
  { "email": "dev@company.com",
    "groups": ["payments-engineers", "gcp-users"] }
        │
        ▼
ArgoCD validates token, maps groups to RBAC roles
  payments-engineers → role:payments-team
        │
        ▼
Developer sees only their team's applications
```

#### ArgoCD SSO with Google Workspace

```yaml
# argocd-cm ConfigMap
data:
  url: https://argocd.company.com
  oidc.config: |
    name: Google
    issuer: https://accounts.google.com
    clientID: <google-oauth-client-id>
    clientSecret: $oidc.google.clientSecret   # from K8s Secret
    requestedScopes:
      - openid
      - profile
      - email
      - https://www.googleapis.com/auth/cloud-identity.groups.readonly
    requestedIDTokenClaims:
      groups:
        essential: true
```

#### GKE SSO with Google Workspace

GKE natively integrates with Google Workspace. Users authenticate with their Google identity — no separate kubeconfig credentials needed:

```bash
# Developer logs in with their corporate Google account
gcloud auth login dev@company.com

# Get cluster credentials — authenticated as their Google identity
gcloud container clusters get-credentials prod-cluster \
  --zone us-central1-a

# RBAC applies based on their Google identity
kubectl get pods        # allowed if ClusterRoleBinding grants access
kubectl get secrets     # denied if not in their RBAC role
```

RBAC binds to email or Google Group:

```yaml
kind: RoleBinding
subjects:
  - kind: Group
    name: payments-engineers@company.com    # Google Group
    apiGroup: rbac.authorization.k8s.io
roleRef:
  kind: Role
  name: developer-readonly
```

#### Terraform SSO — Workload Identity Federation for all tools

Extending the WIF pattern already in this project to cover all automation:

```
HCP Terraform  ──→  WIF provider: terraform-cloud  ──→  Terraform SA
GitHub Actions ──→  WIF provider: github-actions   ──→  CI/CD SA
Jenkins        ──→  WIF provider: jenkins           ──→  Jenkins SA
GitLab CI      ──→  WIF provider: gitlab            ──→  GitLab SA
```

Each tool gets its own WIF provider with a scoped attribute condition and a dedicated service account with minimum permissions. No service account keys anywhere.

---

### Enterprise architecture — full diagram

```
┌─────────────────────────────────────────────────────────────────────────┐
│  Identity Provider (Okta / Google Workspace / Azure AD)                │
│  Single source of truth for all user identities and group membership   │
└──────────────┬──────────────────────────────────────────────────────────┘
               │  OIDC / SAML
       ┌───────┴────────────────────────────────────┐
       │                                            │
       ▼                                            ▼
GCP IAM (groups → roles)                    ArgoCD RBAC (groups → roles)
GKE RBAC (groups → ClusterRoleBindings)     GitHub (teams → repo permissions)
       │                                            │
       ▼                                            ▼
┌──────────────────────────────────────────────────────────────────────┐
│  GCP Project                                                         │
│                                                                      │
│  ┌── dev cluster ──────────────────────────────────────────────┐    │
│  │  namespace: team-payments   namespace: team-identity         │    │
│  │  ResourceQuota              ResourceQuota                    │    │
│  │  LimitRange                 LimitRange                       │    │
│  │  NetworkPolicy: deny-all    NetworkPolicy: deny-all          │    │
│  │  Gatekeeper policies enforced on all namespaces              │    │
│  └─────────────────────────────────────────────────────────────-┘    │
│                                                                      │
│  ┌── prod cluster (regional, private, 5 nodes) ────────────────┐    │
│  │  same namespace + policy structure                           │    │
│  │  deletion_protection = true                                  │    │
│  │  binary_authorization enforced                               │    │
│  │  master_authorized_networks = VPN CIDR only                  │    │
│  └─────────────────────────────────────────────────────────────-┘    │
│                                                                      │
│  ArgoCD (management cluster)                                         │
│  ├── App-of-Apps: dev    → auto-sync                                 │
│  ├── App-of-Apps: staging → auto-sync + test gate                   │
│  └── App-of-Apps: prod   → manual sync + approval required          │
│                                                                      │
│  Artifact Registry                                                   │
│  Binary Authorization attestation required for prod images           │
└──────────────────────────────────────────────────────────────────────┘
               ▲                              ▲
               │                              │
        GitHub Actions                  Developers (SSO)
        WIF keyless auth                gcloud + kubectl
        build → push → manifest         RBAC-restricted per team
               ▲
               │
        Ansible (ops team)
        bootstrap + fleet management
        secret rotation + DR
```

---

### Enterprise tool responsibility — final split

| Layer | Tool | Enterprise pattern |
|---|---|---|
| Infrastructure | Terraform | Modules + per-environment workspaces + CI apply |
| Fleet operations | Ansible | Roles + Vault + multi-environment inventory |
| Container orchestration | Kubernetes | Namespaces + ResourceQuota + LimitRange |
| Policy enforcement | OPA Gatekeeper | Admission controller — blocks non-compliant deploys |
| GitOps | ArgoCD | App-of-Apps + multi-cluster + sync waves + RBAC |
| CI/CD | GitHub Actions | Branch-based promotion + WIF + path filtering |
| Identity | SSO (Okta/Google) | OIDC → all tools + centralised deprovisioning |
| Secrets | GCP Secret Manager + External Secrets | No secrets in Git or K8s etcd |
| Image security | Artifact Registry + Binary Authorization | Only signed images can run in prod |
| Networking | Private GKE + VPC-SC + Shared VPC | No public node IPs, VPN-only master access |
| Observability | Prometheus + Grafana + Cloud Logging | Metrics, logs, alerts per namespace |

---

### Common interview questions — enterprise architecture

**Q: How do you manage multiple environments with Terraform without duplicating code?**
Use modules for reusable components (GKE cluster, VPC, registry) and separate `environments/dev`, `environments/staging`, `environments/prod` directories that call those modules with different variable values. Each environment has its own Terraform workspace and state file — changes to dev cannot affect prod state.

**Q: What is the App-of-Apps pattern in ArgoCD and why use it?**
App-of-Apps is a parent ArgoCD Application that watches a folder of Application manifests. When a new Application YAML is added to that folder, ArgoCD automatically creates it. This scales GitOps — teams add new services by creating an Application manifest in Git, without touching ArgoCD directly. It also enables tiered bootstrapping: the App-of-Apps Application is the only thing you need to create manually.

**Q: What is OPA Gatekeeper and how does it differ from NetworkPolicy?**
NetworkPolicy controls network traffic between pods — which pod can communicate with which. OPA Gatekeeper controls what Kubernetes resources can be created — it validates YAML before it enters the cluster. NetworkPolicy is runtime enforcement. Gatekeeper is admission-time enforcement. They operate at different layers and are complementary.

**Q: How does SSO improve security in a Kubernetes environment?**
Without SSO, each tool has its own credentials — a developer leaving the company requires manual revocation in GCP, GitHub, ArgoCD, and any other tool. With SSO, all authentication flows through one IdP. Deprovisioning is instant — removing a user from the IdP revokes access everywhere. Group membership drives RBAC across all systems, so access is consistent and auditable.

**Q: What is Binary Authorization and when would you use it?**
Binary Authorization is a GCP deploy-time security control that only allows container images that have been cryptographically signed by a trusted authority to run in a GKE cluster. Used in regulated or high-security environments — it prevents an attacker who gains access to the registry from deploying an arbitrary image. Only images that pass your CI/CD pipeline and receive an attestation signature can run in production.

**Q: How does Workload Identity Federation scale to an enterprise with many CI/CD tools?**
Each CI/CD tool (GitHub Actions, Jenkins, GitLab CI, Terraform Cloud) gets its own WIF provider in a shared pool, each with a scoped attribute condition (e.g. repo == X, Jenkins job == Y). Each provider maps to a dedicated service account with minimum permissions. No service account keys are created anywhere — all authentication is short-lived and scoped. Adding a new tool means adding a new provider, not generating and distributing keys.