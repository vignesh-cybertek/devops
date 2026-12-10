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

| Decision                          | Why                                                                          |
| --------------------------------- | ---------------------------------------------------------------------------- |
| Zonal cluster (`us-central1-a`) | Cheaper than regional (1 control plane vs 3), fine for POC                   |
| `e2-medium` nodes               | 2 vCPU, 4 GB RAM — cheapest general-purpose machine that runs multiple pods |
| `deletion_protection = false`   | Allows `terraform destroy` during development without a manual unlock step |
| `COS_CONTAINERD` image type     | GKE-recommended OS, hardened, containerd runtime (not Docker daemon)         |
| `auto_repair = true`            | Node self-healing — no manual intervention if a VM goes unhealthy           |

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

| Type             | Accessible from           | Use case                                  |
| ---------------- | ------------------------- | ----------------------------------------- |
| `ClusterIP`    | Inside cluster only       | Internal services (backend, DB)           |
| `NodePort`     | Node IP + port (external) | Dev/testing, or when no ingress available |
| `LoadBalancer` | External IP from cloud    | Direct external exposure (skips ingress)  |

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

| Layer                 | Tool                              | What it manages                                          |
| --------------------- | --------------------------------- | -------------------------------------------------------- |
| Infrastructure        | Terraform                         | GKE cluster, node pool, GCP resources                    |
| Container runtime     | Kubernetes                        | Pods, services, ingress, deployments, HPA, NetworkPolicy |
| Database              | Kubernetes (PostgreSQL pod)       | PVC-backed postgres, ClusterIP service                   |
| Deployment automation | ArgoCD                            | Keeps cluster in sync with Git manifests                 |
| CI/CD pipeline        | GitHub Actions                    | Builds images, updates manifests, triggers ArgoCD        |
| GCP authentication    | Workload Identity Federation      | Keyless auth for GitHub Actions → Artifact Registry     |
| Image storage         | Artifact Registry                 | Docker images (AMD64)                                    |
| Image builds          | Docker Buildx (in GitHub Actions) | linux/amd64 images for GKE                               |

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

| Concern                       | kubectl from pipeline               | ArgoCD GitOps                              |
| ----------------------------- | ----------------------------------- | ------------------------------------------ |
| Cluster credentials in GitHub | Needs kubeconfig stored as secret   | Not needed — ArgoCD runs inside GKE       |
| Source of truth               | Last pipeline run                   | Git repo — always inspectable             |
| Drift detection               | None — manual changes go unnoticed | Auto-detects + reverts cluster drift       |
| Rollback                      | Re-run pipeline with previous tag   | `git revert` + push — ArgoCD auto-syncs |
| Visibility                    | Pipeline logs only                  | ArgoCD UI with health graph per resource   |
| Audit trail                   | GitHub Actions history              | Full Git commit history                    |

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

| Provider            | Attribute condition                                               | Effect                                                  |
| ------------------- | ----------------------------------------------------------------- | ------------------------------------------------------- |
| `terraform-cloud` | `assertion.terraform_organization_id == 'org-Cz8mo2pReqaUYwLT'` | Only HCP Terraform org tokens are accepted              |
| `github-actions`  | `assertion.repository == 'vignesh-cybertek/devops'`             | Only tokens from this specific GitHub repo are accepted |

A GitHub Actions token does not contain `terraform_organization_id` — it would fail the Terraform provider's condition. A Terraform token does not contain `repository` — it would fail the GitHub provider's condition. The two providers cannot cross-authenticate.

Additionally, each provider is bound to a **different service account** via IAM:

| Provider            | Service Account            | Permissions                                                      |
| ------------------- | -------------------------- | ---------------------------------------------------------------- |
| `terraform-cloud` | Terraform SA               | `roles/container.admin`, `roles/iam.serviceAccountUser` etc. |
| `github-actions`  | `github-actions-cicd` SA | `roles/artifactregistry.writer` only                           |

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

| Pod      | CPU request | CPU limit | Memory request | Memory limit |
| -------- | ----------- | --------- | -------------- | ------------ |
| backend  | 100m        | 500m      | 128Mi          | 256Mi        |
| frontend | 50m         | 200m      | 64Mi           | 128Mi        |
| postgres | 100m        | 500m      | 256Mi          | 512Mi        |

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

| Job                            | Permissions                             | Why                                   |
| ------------------------------ | --------------------------------------- | ------------------------------------- |
| build-backend / build-frontend | `contents: read`, `id-token: write` | Read code, request OIDC token for WIF |
| update-manifests               | `contents: write`                     | Commit and push manifest changes      |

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

| Gap                                            | Risk                                      | Production fix                              |
| ---------------------------------------------- | ----------------------------------------- | ------------------------------------------- |
| `allow_origins: ["*"]` in CORS               | Any website can call the API              | Restrict to known frontend domain           |
| Kubernetes Secrets stored as plaintext in Git  | Credentials in repo                       | Use Sealed Secrets or GCP Secret Manager    |
| No TLS / HTTPS on ingress                      | Traffic unencrypted                       | Add cert-manager + Let's Encrypt            |
| No RBAC on cluster                             | Any authenticated user has broad access   | Define Roles and RoleBindings per service   |
| `deletion_protection = false` on GKE cluster | Cluster can be deleted by mistake         | Set to `true` in production               |
| Postgres password is weak (`itemspass`)      | Brute-forceable                           | Generate a strong random password           |
| No pod security context                        | Containers run as root by default         | Add `securityContext: runAsNonRoot: true` |
| No audit logging on GKE                        | Cannot detect unauthorised kubectl access | Enable GKE audit logs in Cloud Logging      |
| No Postgres backups                            | Data loss on PVC corruption               | Schedule `pg_dump` to Cloud Storage       |
| Single postgres replica                        | No HA for database                        | Use CloudNativePG operator                  |

---

### Security posture summary

| Layer                | Control                                   | Status          |
| -------------------- | ----------------------------------------- | --------------- |
| GCP authentication   | Workload Identity Federation (keyless)    | Implemented     |
| IAM                  | Least privilege service account           | Implemented     |
| Secrets management   | Kubernetes Secret (not in env vars)       | Implemented     |
| Network              | NetworkPolicy — postgres isolated        | Implemented     |
| Resource protection  | CPU/memory limits on all pods             | Implemented     |
| Git hygiene          | .gitignore for credentials and state      | Implemented     |
| State security       | Remote encrypted state (HCP Terraform)    | Implemented     |
| Node security        | Auto-repair + auto-upgrade                | Implemented     |
| Pipeline permissions | Minimal GITHUB_TOKEN scopes               | Implemented     |
| API security         | CORS open (`*`)                         | Gap — POC only |
| Transport security   | No TLS                                    | Gap — POC only |
| Secret encryption    | Kubernetes Secret (base64, not encrypted) | Gap — POC only |
| Container security   | Runs as root, no securityContext          | Gap — POC only |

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

| Layer             | What hardening means                                       |
| ----------------- | ---------------------------------------------------------- |
| Node OS           | Minimal OS, read-only root fs, verified boot               |
| Container runtime | Non-root user, no extra capabilities, read-only filesystem |
| Kubernetes        | RBAC, NetworkPolicy, PodSecurityContext                    |
| Application       | Minimal CORS, TLS, input validation                        |
| Infrastructure    | Deletion protection, audit logging, encrypted secrets      |

---

### Hardening implemented in this POC

#### Node-level hardening — COS_CONTAINERD

```hcl
image_type = "COS_CONTAINERD"
```

Container-Optimized OS (COS) is Google's minimal, hardened OS for GKE nodes:

| COS feature               | Security benefit                                                              |
| ------------------------- | ----------------------------------------------------------------------------- |
| Read-only root filesystem | Attackers cannot write to the OS layer                                        |
| Verified boot             | Node firmware and OS are cryptographically verified at boot                   |
| Minimal package set       | No SSH server, no package manager, no shell by default — tiny attack surface |
| containerd runtime        | No Docker daemon — eliminates the Docker socket attack vector                |
| Automatic kernel updates  | Kernel CVEs patched via auto-upgrade                                          |

#### Node auto-repair and auto-upgrade

```hcl
management {
  auto_repair  = true
  auto_upgrade = true
}
release_channel { channel = "REGULAR" }
```

| Setting             | Hardening effect                                                                                     |
| ------------------- | ---------------------------------------------------------------------------------------------------- |
| `auto_repair`     | Unhealthy nodes (failed health checks) are automatically replaced — no long-lived compromised nodes |
| `auto_upgrade`    | Node OS and kubelet receive security patches on the REGULAR cadence (~2–4 weeks after release)      |
| `REGULAR` channel | Tested cadence — not bleeding edge, not stale                                                       |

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

| Concept                       | What it protects against                              | How handled in POC                        |
| ----------------------------- | ----------------------------------------------------- | ----------------------------------------- |
| **Drift detection**     | Cluster diverging from Git (manual changes, restarts) | ArgoCD `--self-heal` + `--auto-prune` |
| **Node hardening**      | OS-level vulnerabilities, kernel CVEs                 | COS_CONTAINERD + auto_upgrade             |
| **Network hardening**   | Lateral movement between pods                         | NetworkPolicy — postgres isolated        |
| **Resource hardening**  | DoS from runaway pods                                 | CPU/memory limits on all pods             |
| **Container hardening** | Root privilege escalation inside containers           | Not implemented — POC gap                |
| **RBAC hardening**      | Unauthorised cluster API access                       | Not implemented — POC gap                |
| **Transport hardening** | Traffic interception (MITM)                           | Not implemented — POC gap                |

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

| Module                  | What it does                              | Used in this project                          |
| ----------------------- | ----------------------------------------- | --------------------------------------------- |
| `command`             | Runs a shell command                      | `kubectl`, `gcloud`, `argocd` CLI calls |
| `shell`               | Runs a shell command with pipes/redirects | Secret piping, complex commands               |
| `kubernetes.core.k8s` | Creates/updates K8s resources             | Secrets, ClusterRole, RoleBinding             |
| `wait_for`            | Waits for a port or file to be available  | Port-forward readiness check                  |
| `debug`               | Prints a message                          | Status output at end of playbook              |
| `fail`                | Stops playbook with an error message      | Input validation                              |
| `import_playbook`     | Includes another playbook                 | Disaster recovery wrapping others             |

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

| Task                     | What Ansible does                                                              |
| ------------------------ | ------------------------------------------------------------------------------ |
| Rotate postgres password | Fetch from Secret Manager → update K8s Secret → rollout restart backend      |
| Add a new developer      | Grant GCP IAM role + update kubeconfig + add to GitHub org                     |
| Disaster recovery        | Full cluster rebuild — re-run bootstrap playbook after `terraform apply`    |
| Environment promotion    | Apply same `k8s/` manifests to staging → prod with different variable files |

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

| Layer                       | Tool              | What it manages                                  |
| --------------------------- | ----------------- | ------------------------------------------------ |
| Infrastructure provisioning | Terraform         | GKE cluster, node pool, GCP resources, WIF       |
| Cluster bootstrap           | Ansible           | Ingress controller, ArgoCD install, deploy order |
| Secret provisioning         | Ansible           | Fetches from Secret Manager, creates K8s Secrets |
| Configuration management    | Ansible           | Access management, OS config, operational tasks  |
| Container orchestration     | Kubernetes        | Pods, services, ingress, HPA, NetworkPolicy      |
| Drift detection + GitOps    | ArgoCD            | Keeps cluster continuously in sync with Git      |
| CI/CD pipeline              | GitHub Actions    | Builds images, updates manifests on code push    |
| Image storage               | Artifact Registry | Docker images (AMD64)                            |

---

### What Ansible does NOT replace

| Tool           | Why it stays                                                                                                  |
| -------------- | ------------------------------------------------------------------------------------------------------------- |
| Terraform      | Stateful plan/apply cycle with infrastructure drift detection — Ansible has no state file or plan preview    |
| ArgoCD         | Ansible runs once; ArgoCD runs continuously and self-heals — cannot replace a continuous reconciliation loop |
| GitHub Actions | Ansible does not trigger on git push events — not an event-driven CI system                                  |
| Kubernetes     | Ansible can call the K8s API but does not replace the pod scheduling and control loop                         |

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

| Concern         | POC (this project) | Enterprise                                             |
| --------------- | ------------------ | ------------------------------------------------------ |
| Environments    | 1 (single cluster) | 3+ (dev / staging / prod)                              |
| Teams           | 1 developer        | Multiple teams, separate namespaces                    |
| Clusters        | 1 GKE cluster      | Per-environment clusters, possibly multi-region        |
| Terraform state | 1 workspace        | Separate workspace per environment                     |
| ArgoCD          | 1 app, 1 cluster   | App-of-Apps pattern, multiple clusters                 |
| Secrets         | K8s Secret in Git  | GCP Secret Manager + Sealed Secrets / External Secrets |
| Auth            | gcloud login       | SSO via OIDC (Google/Okta/Azure AD)                    |
| Security policy | Manual             | OPA/Gatekeeper policy-as-code                          |
| RBAC            | None               | Fine-grained per team and namespace                    |
| Networking      | Default VPC        | Shared VPC, Private clusters, VPC-SC                   |
| CI/CD           | 1 pipeline         | Branch-based promotion pipelines                       |
| Monitoring      | None               | Prometheus + Grafana + Alertmanager                    |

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

| Layer                   | Tool                                     | Enterprise pattern                                   |
| ----------------------- | ---------------------------------------- | ---------------------------------------------------- |
| Infrastructure          | Terraform                                | Modules + per-environment workspaces + CI apply      |
| Fleet operations        | Ansible                                  | Roles + Vault + multi-environment inventory          |
| Container orchestration | Kubernetes                               | Namespaces + ResourceQuota + LimitRange              |
| Policy enforcement      | OPA Gatekeeper                           | Admission controller — blocks non-compliant deploys |
| GitOps                  | ArgoCD                                   | App-of-Apps + multi-cluster + sync waves + RBAC      |
| CI/CD                   | GitHub Actions                           | Branch-based promotion + WIF + path filtering        |
| Identity                | SSO (Okta/Google)                        | OIDC → all tools + centralised deprovisioning       |
| Secrets                 | GCP Secret Manager + External Secrets    | No secrets in Git or K8s etcd                        |
| Image security          | Artifact Registry + Binary Authorization | Only signed images can run in prod                   |
| Networking              | Private GKE + VPC-SC + Shared VPC        | No public node IPs, VPN-only master access           |
| Observability           | Prometheus + Grafana + Cloud Logging     | Metrics, logs, alerts per namespace                  |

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
-----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------

## Part 10 — kubectl Command Reference with Examples

This section covers every important kubectl command with real examples from this project — what it does, when to use it, and what the output means.

---

### Cluster and Node Commands

#### `kubectl get nodes`

Lists all nodes and their status.

```bash
kubectl get nodes
```

```
NAME                                          STATUS   ROLES    AGE   VERSION
gke-sample-poc-cluster-node-pool-abc-001      Ready    <none>   2d    v1.29.3
gke-sample-poc-cluster-node-pool-abc-002      Ready    <none>   2d    v1.29.3
gke-sample-poc-cluster-node-pool-abc-003      Ready    <none>   2d    v1.29.3
```

`Ready` = node is healthy and accepting pods. `<none>` for ROLES is normal for GKE worker nodes (control plane is managed by GCP).

#### `kubectl top nodes`

Shows real-time CPU and memory usage per node.

```bash
kubectl top nodes
```

```
NAME                                     CPU(cores)   CPU%   MEMORY(bytes)   MEMORY%
gke-sample-poc-cluster-node-pool-abc-1   180m         9%     1200Mi          30%
gke-sample-poc-cluster-node-pool-abc-2   120m         6%     900Mi           22%
gke-sample-poc-cluster-node-pool-abc-3   95m          4%     750Mi           18%
```

Use this to identify overloaded nodes. If CPU% is consistently >80%, consider adding nodes or reducing replicas.

#### `kubectl cluster-info`

Shows the cluster API server and DNS endpoints.

```bash
kubectl cluster-info
```

```
Kubernetes control plane is running at https://34.70.xxx.xxx
CoreDNS is running at https://34.70.xxx.xxx/api/v1/namespaces/kube-system/services/kube-dns:dns/proxy
```

---

### Namespace Commands

#### `kubectl get namespaces`

Lists all namespaces in the cluster.

```bash
kubectl get namespaces
```

```
NAME              STATUS   AGE
argocd            Active   2d
default           Active   2d
ingress-nginx     Active   2d
kube-system       Active   2d
```

#### `-n` flag — target a specific namespace

Almost every kubectl command accepts `-n <namespace>`:

```bash
kubectl get pods -n argocd          # pods in argocd namespace
kubectl get pods -n ingress-nginx   # pods in ingress-nginx namespace
kubectl get pods -A                 # pods in ALL namespaces
```

---

### Pod Commands

#### `kubectl get pods`

Lists pods in the default namespace.

```bash
kubectl get pods
```

```
NAME                                   READY   STATUS    RESTARTS   AGE
backend-deployment-6d4f9b8c7-k2xpq     1/1     Running   0          2d
backend-deployment-6d4f9b8c7-m9wjz     1/1     Running   0          2d
frontend-deployment-5c7f8b9d6-p3qrs    1/1     Running   0          2d
frontend-deployment-5c7f8b9d6-t4uvw    1/1     Running   0          2d
postgres-deployment-7b5c6d8e9-n5xyz    1/1     Running   0          2d
```

**Status meanings:**

| Status               | Meaning                                        |
| -------------------- | ---------------------------------------------- |
| `Running`          | Pod is healthy and running                     |
| `Pending`          | Waiting to be scheduled onto a node            |
| `CrashLoopBackOff` | Container is crashing repeatedly               |
| `ImagePullBackOff` | Cannot pull the Docker image                   |
| `OOMKilled`        | Container exceeded memory limit and was killed |
| `Terminating`      | Pod is being deleted                           |

#### `kubectl get pods -w`

Watch pods in real time — useful during deployments.

```bash
kubectl get pods -w
```

You'll see new pods appear and old ones terminate during a rolling update.

#### `kubectl describe pod <name>`

Full details of a pod — events, resource limits, probe status, volumes. Most useful for debugging.

```bash
kubectl describe pod backend-deployment-6d4f9b8c7-k2xpq
```

Key sections to look at:

- **Events** — at the bottom, shows why a pod failed to start
- **Conditions** — Ready, ContainersReady, PodScheduled
- **Containers** — image, ports, resource limits, probe config

Example event showing an image pull failure:

```
Events:
  Warning  Failed     2m    kubelet  Failed to pull image "gcr.io/.../backend:abc": 
                                     rpc error: not found
  Warning  BackOff    1m    kubelet  Back-off pulling image
```

#### `kubectl logs <pod-name>`

Prints the stdout/stderr of a pod's container.

```bash
# Latest logs
kubectl logs backend-deployment-6d4f9b8c7-k2xpq

# Stream logs live
kubectl logs backend-deployment-6d4f9b8c7-k2xpq -f

# Logs from crashed/restarted container
kubectl logs backend-deployment-6d4f9b8c7-k2xpq --previous

# Last 50 lines only
kubectl logs backend-deployment-6d4f9b8c7-k2xpq --tail=50

# Logs from all pods with a label (all backend pods at once)
kubectl logs -l app=backend --tail=20
```

#### `kubectl exec -it <pod-name> -- bash`

Opens an interactive shell inside a running pod. Useful for debugging.

```bash
kubectl exec -it backend-deployment-6d4f9b8c7-k2xpq -- bash
```

Inside the container you can:

```bash
env                         # check environment variables
curl localhost:8000/api/health  # test endpoint internally
cat /app/main.py            # view source files
```

For the postgres pod, connect to the database directly:

```bash
kubectl exec -it postgres-deployment-7b5c6d8e9-n5xyz -- psql -U itemsuser -d itemsdb
```

#### `kubectl delete pod <name>`

Deletes a pod. The Deployment controller immediately creates a replacement.

```bash
kubectl delete pod backend-deployment-6d4f9b8c7-k2xpq
```

Used to force a restart without a full rollout. The new pod starts with the same image.

---

### Deployment Commands

#### `kubectl get deployments`

Lists all deployments and their replica status.

```bash
kubectl get deployments
```

```
NAME                    READY   UP-TO-DATE   AVAILABLE   AGE
backend-deployment      2/2     2            2           2d
frontend-deployment     2/2     2            2           2d
postgres-deployment     1/1     1            1           2d
```

`2/2` = 2 desired, 2 running. If you see `1/2`, one pod is not yet ready.

#### `kubectl scale deployment <name> --replicas=<n>`

Changes the replica count immediately.

```bash
# Scale up backend to 4 replicas
kubectl scale deployment backend-deployment --replicas=4

# Scale down to save cost
kubectl scale deployment backend-deployment --replicas=1
```

**Note:** With ArgoCD `--self-heal`, this change will be reverted within ~3 minutes (Git says 2). To make it permanent, update `replicas` in `k8s/backend-deployment.yaml` and push to Git.

#### `kubectl rollout restart deployment/<name>`

Triggers a rolling restart — replaces all pods one at a time with zero downtime.

```bash
kubectl rollout restart deployment/backend-deployment
```

Used after pushing a new image with the same tag (`:latest`) or after updating a ConfigMap/Secret.

#### `kubectl rollout status deployment/<name>`

Watches the progress of a rolling update.

```bash
kubectl rollout status deployment/backend-deployment
```

```
Waiting for deployment "backend-deployment" rollout to finish: 1 out of 2 new replicas have been updated...
Waiting for deployment "backend-deployment" rollout to finish: 1 old replicas are pending termination...
deployment "backend-deployment" successfully rolled out
```

#### `kubectl rollout undo deployment/<name>`

Rolls back to the previous deployment (previous ReplicaSet).

```bash
kubectl rollout undo deployment/backend-deployment
```

Kubernetes keeps the previous ReplicaSet at 0 replicas for exactly this purpose.

#### `kubectl rollout history deployment/<name>`

Shows deployment revision history.

```bash
kubectl rollout history deployment/backend-deployment
```

```
REVISION  CHANGE-CAUSE
1         Initial deployment
2         Update backend image to sha-a1b2c3d
3         Update backend image to sha-e5f6g7h
```

---

### Service and Ingress Commands

#### `kubectl get services`

Lists all services and their types and IPs.

```bash
kubectl get services
```

```
NAME               TYPE        CLUSTER-IP       EXTERNAL-IP   PORT(S)        AGE
backend-service    ClusterIP   34.118.230.45    <none>        8000/TCP       2d
frontend-service   NodePort    34.118.231.78    <none>        80:30080/TCP   2d
postgres-service   ClusterIP   34.118.232.11    <none>        5432/TCP       2d
kubernetes         ClusterIP   34.118.224.1     <none>        443/TCP        2d
```

#### `kubectl get ingress`

Shows ingress rules and the external IP assigned by the LoadBalancer.

```bash
kubectl get ingress
```

```
NAME                 CLASS   HOSTS   ADDRESS          PORTS   AGE
sample-poc-ingress   nginx   *       34.70.xxx.xxx    80      2d
```

The `ADDRESS` field is the public IP to access the app. If it shows `<pending>`, the LoadBalancer is still being provisioned.

#### `kubectl port-forward svc/<name> <local>:<remote>`

Forwards a local port to a service. Used to access cluster services from your Mac.

```bash
# Access ArgoCD UI locally
kubectl port-forward svc/argocd-server -n argocd 8443:443

# Access backend API locally (bypass ingress)
kubectl port-forward svc/backend-service 8000:8000

# Access postgres directly (for debugging)
kubectl port-forward svc/postgres-service 5432:5432
```

---

### ConfigMap and Secret Commands

#### `kubectl get configmaps`

```bash
kubectl get configmaps
```

```
NAME               DATA   AGE
app-config         2      2d
kube-root-ca.crt   1      2d
```

#### `kubectl describe configmap app-config`

```bash
kubectl describe configmap app-config
```

```
Data
====
DB_HOST: postgres-service
DB_PORT: 5432
```

#### `kubectl get secrets`

```bash
kubectl get secrets
```

```
NAME                    TYPE     DATA   AGE
postgres-secret         Opaque   3      2d
argocd-initial-admin-secret  Opaque  1  2d
```

Secret values are base64-encoded and not shown by default.

#### Decode a secret value

```bash
kubectl get secret postgres-secret \
  -o jsonpath="{.data.POSTGRES_PASSWORD}" | base64 -d && echo
```

---

### Apply and Delete Commands

#### `kubectl apply -f`

Creates or updates resources from a file or directory. Idempotent — safe to run multiple times.

```bash
# Apply all manifests in k8s/ folder
kubectl apply -f k8s/

# Apply a single file
kubectl apply -f k8s/backend-deployment.yaml

# Apply from a URL
kubectl apply -f https://raw.githubusercontent.com/argoproj/argo-cd/stable/manifests/install.yaml
```

#### `kubectl delete -f`

Deletes resources defined in a file or directory.

```bash
# Remove all app resources
kubectl delete -f k8s/

# Remove a specific resource
kubectl delete -f k8s/backend-deployment.yaml
```

#### `kubectl delete <resource> <name>`

Delete a specific named resource.

```bash
kubectl delete pod backend-deployment-6d4f9b8c7-k2xpq
kubectl delete deployment backend-deployment
kubectl delete service backend-service
kubectl delete namespace argocd    # deletes everything in that namespace
```

---

### Debugging Commands

#### `kubectl get events --sort-by=.lastTimestamp`

Shows all cluster events sorted by time — the best place to look when something is wrong.

```bash
kubectl get events --sort-by=.lastTimestamp
```

```
LAST SEEN   TYPE      REASON              OBJECT                          MESSAGE
2m          Normal    Scheduled           pod/backend-deployment-...      Assigned to node gke-...
2m          Normal    Pulled              pod/backend-deployment-...      Pulled image successfully
1m          Warning   BackOff             pod/backend-deployment-...      Back-off restarting failed container
```

#### `kubectl top pods`

Shows real-time CPU and memory usage per pod.

```bash
kubectl top pods
```

```
NAME                                   CPU(cores)   MEMORY(bytes)
backend-deployment-6d4f9b8c7-k2xpq     45m          110Mi
frontend-deployment-5c7f8b9d6-p3qrs    5m           25Mi
postgres-deployment-7b5c6d8e9-n5xyz    15m          85Mi
```

Compare against the resource limits in the deployment YAML. If CPU(cores) is close to the limit, the container is being throttled.

#### `kubectl get pod <name> -o yaml`

Outputs the full pod spec as YAML — shows everything Kubernetes knows about the pod including status, conditions, and all defaults applied.

```bash
kubectl get pod backend-deployment-6d4f9b8c7-k2xpq -o yaml
```

---

### Context and Config Commands

#### `kubectl config get-contexts`

Lists all Kubernetes clusters configured in your kubeconfig.

```bash
kubectl config get-contexts
```

```
CURRENT   NAME                                           CLUSTER         AUTHINFO
*         gke_project-xxx_us-central1-a_sample-poc-cluster   sample-poc   I524365
```

`*` = currently active context.

#### `kubectl config current-context`

Shows which cluster you are currently connected to.

```bash
kubectl config current-context
```

```
gke_project-2ebacf4c-df2d-4e62-b11_us-central1-a_sample-poc-cluster
```

#### `kubectl config use-context <name>`

Switches to a different cluster.

```bash
kubectl config use-context gke_project-xxx_us-central1-a_staging-cluster
```

---

### Common Interview Questions — kubectl

**Q: What is the difference between `kubectl apply` and `kubectl create`?**
`create` creates a resource and fails if it already exists. `apply` creates or updates — it diffs the desired state against the current state and applies only the changes. `apply` is idempotent and is used in CI/CD pipelines and GitOps. `create` is for one-time manual creation.

**Q: How do you debug a pod that is in `CrashLoopBackOff`?**
Three steps: (1) `kubectl logs <pod> --previous` to see the logs from the crashed container. (2) `kubectl describe pod <pod>` to see the Events section — shows the exit code and reason. (3) `kubectl get events --sort-by=.lastTimestamp` for cluster-wide context. Common causes: missing environment variable, wrong image tag, failing readiness probe, out-of-memory.

**Q: What does `READY 0/1` mean in `kubectl get pods`?**
The pod is running but its readiness probe is failing. It is not receiving any traffic — the Service has removed it from its endpoints. The container is running but the app inside hasn't started, or the readiness check is failing. Check logs and describe the pod for probe failure details.

**Q: How do you check which node a pod is running on?**

```bash
kubectl get pods -o wide
```

This adds `NODE` and `IP` columns showing which node each pod is scheduled on.

**Q: How do you run a one-off command in the cluster without creating a permanent pod?**

```bash
kubectl run debug --image=alpine --rm -it --restart=Never -- sh
```

`--rm` deletes the pod when you exit. `--restart=Never` makes it a Pod not a Deployment. Used for network debugging, testing DNS, or running a quick script inside the cluster network.

**Q: What is the difference between `kubectl logs` and `kubectl exec`?**
`logs` reads stdout/stderr from the container — passive, read-only. `exec` opens an interactive process inside the running container — active, can modify state. Use `logs` for debugging app output. Use `exec` when you need to inspect the filesystem, test network connectivity, or run a database query.

---

## Part 11 — Terraform Networking, Modules, and Workspace Patterns

This section covers all the Terraform networking and infrastructure patterns built on top of the base GKE setup — VPC, subnets, routing, security groups, null-label tagging, IAM profiles, instance modules, dynamic loops, and workspace-based multi-environment deployments.

---

### 1. VPC (Virtual Private Cloud)

A VPC is a logically isolated network within GCP where all resources run. Your project currently uses GCP's default VPC (`network = "default"`), which is auto-created by GCP.

#### Why move to a custom VPC

| Default VPC | Custom VPC |
|---|---|
| Open by default across all regions | You control all IP ranges |
| Shared across all GCP resources | Isolated per project/environment |
| Cannot control subnet CIDR | Choose CIDRs that don't overlap with on-prem |
| Not compliant for enterprise | Required for production workloads |

#### Custom VPC Terraform resource

```hcl
resource "google_compute_network" "vpc" {
  name                    = "${module.label.id}-vpc"
  auto_create_subnetworks = false   # disable auto-subnets — we control them manually
}
```

`auto_create_subnetworks = false` is the key setting — without it GCP creates one subnet per region automatically, which you cannot control.

---

### 2. IGW (Internet Gateway)

**IGW is an AWS concept** — GCP does not have an explicit Internet Gateway resource. In GCP, internet access is handled automatically via the `default-internet-gateway` route that exists in every VPC.

#### GCP equivalent

```hcl
resource "google_compute_route" "public_internet" {
  name             = "${module.label.id}-public-internet-route"
  network          = google_compute_network.vpc.name
  dest_range       = "0.0.0.0/0"
  next_hop_gateway = "default-internet-gateway"   # GCP built-in — no resource to create
  priority         = 100
  tags             = ["public"]
}
```

The `default-internet-gateway` is a GCP-managed resource — you reference it in a route, you do not create it.

#### Interview answer

> "In AWS you create an `aws_internet_gateway` and attach it to a VPC. In GCP, the equivalent is a route pointing to `default-internet-gateway` — which is built into every VPC. You don't provision it, you just route traffic through it."

---

### 3. NGW (NAT Gateway)

A NAT Gateway allows resources in a **private subnet** to reach the internet **outbound only** — without having a public IP. Inbound connections from the internet are blocked.

```
Private GKE nodes → Cloud NAT → Internet   ✅ (outbound — pulls from Artifact Registry)
Internet → Cloud NAT → Private nodes        ❌ (blocked)
```

#### GCP Cloud NAT — your NGW equivalent

```hcl
resource "google_compute_router" "router" {
  name    = "${module.label.id}-router"
  network = google_compute_network.vpc.id
  region  = var.region
}

resource "google_compute_router_nat" "nat" {
  name                               = "${module.label.id}-nat"
  router                             = google_compute_router.router.name
  region                             = var.region
  nat_ip_allocate_option             = "AUTO_ONLY"
  source_subnetwork_ip_ranges_to_nat = "ALL_SUBNETWORKS_ALL_IP_RANGES"
}
```

A Cloud Router is required — it is the GCP resource that hosts the NAT configuration.

#### IGW vs NGW comparison

| | IGW (AWS) / Default Route (GCP) | NGW (AWS) / Cloud NAT (GCP) |
|---|---|---|
| Direction | Inbound + Outbound | Outbound only |
| Resource has public IP | Yes | No |
| Used for | Public-facing LoadBalancer | Private nodes pulling packages |
| GCP equivalent | `default-internet-gateway` route | `google_compute_router_nat` |

---

### 4. Public and Private Subnets

Subnets divide the VPC CIDR into smaller ranges. Public subnets have resources with public IPs (LoadBalancer, bastion). Private subnets have resources with no public IPs (GKE nodes, database).

#### Public subnet

```hcl
resource "google_compute_subnetwork" "public_subnet" {
  name          = "${module.label.id}-public-subnet"
  ip_cidr_range = "10.0.1.0/24"
  region        = var.region
  network       = google_compute_network.vpc.id
  # No private_ip_google_access needed — has public IP route
}
```

#### Private subnet

```hcl
resource "google_compute_subnetwork" "private_subnet" {
  name                     = "${module.label.id}-private-subnet"
  ip_cidr_range            = "10.0.2.0/24"
  region                   = var.region
  network                  = google_compute_network.vpc.id
  private_ip_google_access = true   # allows GCP API access without public IP
}
```

`private_ip_google_access = true` is critical for private GKE nodes — it lets them reach GCP APIs (Artifact Registry, Cloud Logging) via Google's internal network without going through the internet.

#### Subnet CIDR design

| Subnet | CIDR | Used for |
|---|---|---|
| public-subnet | `10.0.1.0/24` | Bastion, LoadBalancer |
| private-subnet | `10.0.2.0/24` | GKE nodes, backend |
| db-subnet | `10.0.3.0/24` | PostgreSQL, database tier |

Using `/24` gives 256 IPs per subnet — sufficient for a 3-node GKE cluster with pod CIDR overhead.

---

### 5. Correct Routing

Routing rules control where network traffic goes. In GCP, routes are attached to the VPC and filtered by **network tags** on resources.

```hcl
# Public route — internet traffic for public-tagged resources
resource "google_compute_route" "public_internet" {
  name             = "${module.label.id}-public-internet-route"
  network          = google_compute_network.vpc.name
  dest_range       = "0.0.0.0/0"
  next_hop_gateway = "default-internet-gateway"
  priority         = 100
  tags             = ["public"]     # only VMs tagged "public" use this route
}

# Private route — internal VPC traffic for private-tagged resources
resource "google_compute_route" "private_internal" {
  name             = "${module.label.id}-private-internal-route"
  network          = google_compute_network.vpc.name
  dest_range       = "10.0.0.0/16"
  next_hop_gateway = "default-internet-gateway"
  priority         = 100
  tags             = ["private"]    # only VMs tagged "private" use this route
}
```

**Tags on routes** match **tags on VMs** — a VM tagged `"private"` uses the private route, a VM tagged `"public"` uses the public route. Cloud NAT handles outbound internet for private-tagged VMs.

---

### 6. Single Ingress Security Group

In GCP, "security groups" are called **firewall rules**. The best practice is a single, well-structured ingress firewall rule rather than many scattered rules — easier to audit and manage.

```hcl
resource "google_compute_firewall" "ingress_sg" {
  name      = "${module.label.id}-ingress-sg"
  network   = google_compute_network.vpc.name
  direction = "INGRESS"

  # HTTP/HTTPS from internet → public resources (LoadBalancer)
  allow {
    protocol = "tcp"
    ports    = ["80", "443"]
  }

  # All TCP from within VPC → private resources (GKE nodes, DB)
  allow {
    protocol = "tcp"
    ports    = ["0-65535"]
  }

  # ICMP for health checks
  allow {
    protocol = "icmp"
  }

  source_ranges = [
    "0.0.0.0/0",       # internet → public resources
    "10.0.0.0/16",     # VPC internal traffic
    "172.16.0.0/28"    # GKE master CIDR → nodes
  ]

  target_tags = ["public", "private"]
  priority    = 1000
}
```

**Why one rule instead of many:**

| Many separate rules | Single ingress SG |
|---|---|
| Hard to audit which rule allows what | One place to review all inbound rules |
| Rules can conflict | Explicit, ordered source ranges |
| Easy to leave stale rules | Unused rules are obvious |

---

### 7. Null Label Module

The `cloudposse/null-label` module generates **consistent names and tags** for all Terraform resources from a single definition. It is called "null" because it uses the `null` provider — it creates no real infrastructure, only computed values.

```hcl
module "label" {
  source  = "cloudposse/label/null"
  version = "~> 0.25"

  namespace   = "sap"
  environment = var.env           # dev | staging | prod
  name        = var.cluster_name
  stage       = "poc"

  tags = {
    managed_by = "terraform"
    project    = var.project_id
    region     = var.region
    owner      = "devops"
    workspace  = terraform.workspace
  }
}
```

#### What it generates

```hcl
module.label.id = "sap-poc-sample-poc-cluster"   # consistent name for all resources

module.label.tags = {
  namespace   = "sap"
  environment = "dev"
  name        = "sample-poc-cluster"
  stage       = "poc"
  managed_by  = "terraform"
  project     = "project-2ebacf4c-df2d-4e62-b11"
  region      = "us-central1"
  owner       = "devops"
}
```

#### Applied to all resources

```hcl
resource "google_container_cluster" "primary" {
  name            = module.label.id        # consistent name
  resource_labels = module.label.tags      # consistent tags
}

resource "google_container_node_pool" "primary_nodes" {
  node_config {
    labels = module.label.tags             # consistent K8s node labels
  }
}
```

**Why this matters for interviews:** Shows you understand the problem of tag drift — where different engineers tag resources differently, making cost allocation and auditing impossible. `null-label` enforces one standard across the entire codebase.

#### Common interview questions — null-label

**Q: What problem does null-label solve?**
Without it, tags are scattered across files and differ between resources — `env=dev` in one place, `environment=development` in another. null-label generates a canonical set of tags and a consistent naming convention from one definition. Changing the environment tag in one place updates all resources.

**Q: Why is it called "null" label?**
It uses Terraform's `null` provider — a provider that makes no API calls and creates no cloud resources. It only produces computed values (the ID and tags map) that other resources reference.

---

### 8. IAM Profiles (Service Accounts)

In GCP, IAM profiles are **service accounts** — identities assigned to resources (VMs, GKE nodes) that define what GCP APIs they can call.

#### Four service accounts in this project

```hcl
# GKE nodes — pull images, write logs
resource "google_service_account" "gke_nodes" {
  account_id   = "${module.label.id}-gke-sa"
  display_name = "GKE Node Pool Service Account"
}

# GitHub Actions CI/CD — push images
resource "google_service_account" "github_actions" {
  account_id   = "${module.label.id}-cicd-sa"
  display_name = "GitHub Actions CI/CD Service Account"
}

# Terraform — provision infrastructure
resource "google_service_account" "terraform" {
  account_id   = "${module.label.id}-terraform-sa"
  display_name = "Terraform Service Account"
}

# ArgoCD — read cluster state
resource "google_service_account" "argocd" {
  account_id   = "${module.label.id}-argocd-sa"
  display_name = "ArgoCD Service Account"
}
```

#### IAM bindings via loop (DRY pattern)

Instead of one `google_project_iam_member` resource per binding, use a `locals` map and loop:

```hcl
locals {
  iam_bindings = {
    gke_log_writer       = { sa = google_service_account.gke_nodes.email,     role = "roles/logging.logWriter" }
    gke_metric_writer    = { sa = google_service_account.gke_nodes.email,     role = "roles/monitoring.metricWriter" }
    gke_artifact_reader  = { sa = google_service_account.gke_nodes.email,     role = "roles/artifactregistry.reader" }
    cicd_artifact_writer = { sa = google_service_account.github_actions.email, role = "roles/artifactregistry.writer" }
    cicd_gke_developer   = { sa = google_service_account.github_actions.email, role = "roles/container.developer" }
    terraform_admin      = { sa = google_service_account.terraform.email,     role = "roles/container.admin" }
    terraform_network    = { sa = google_service_account.terraform.email,     role = "roles/compute.networkAdmin" }
    argocd_viewer        = { sa = google_service_account.argocd.email,        role = "roles/container.viewer" }
  }
}

resource "google_project_iam_member" "bindings" {
  for_each = local.iam_bindings
  project  = var.project_id
  role     = each.value.role
  member   = "serviceAccount:${each.value.sa}"
}
```

**Least privilege principle:** Each SA has only the roles it needs. `github_actions` cannot delete the cluster. `gke_nodes` cannot push images.

#### IAM role reference

| Service Account | Role | Purpose |
|---|---|---|
| `gke-nodes-sa` | `logging.logWriter` | Write pod logs to Cloud Logging |
| `gke-nodes-sa` | `monitoring.metricWriter` | Write metrics to Cloud Monitoring |
| `gke-nodes-sa` | `artifactregistry.reader` | Pull container images |
| `cicd-sa` | `artifactregistry.writer` | Push built images from CI |
| `cicd-sa` | `container.developer` | Update K8s deployments |
| `terraform-sa` | `container.admin` | Full GKE cluster management |
| `terraform-sa` | `compute.networkAdmin` | Manage VPC, subnets, firewall |
| `argocd-sa` | `container.viewer` | Read GKE state for sync |

---

### 9. Instance Module

The `terraform-google-modules/vm/google` module creates GCE instances with consistent configuration. It separates the **instance template** (what the VM looks like) from the **compute instance** (the actual VM).

#### Why template + instance separation

An instance template is immutable — to change a VM's machine type or image, you create a new template and roll it out. This matches GKE's node pool pattern and enables zero-downtime updates.

```hcl
module "ubuntu_private_template" {
  source  = "terraform-google-modules/vm/google//modules/instance_template"
  version = "~> 10.0"

  project_id           = var.project_id
  region               = var.region
  subnetwork           = google_compute_subnetwork.private_subnet.self_link
  machine_type         = "e2-medium"
  source_image_family  = "ubuntu-2204-lts"
  source_image_project = "ubuntu-os-cloud"

  access_config = []    # empty = no public IP

  service_account = {
    email  = google_service_account.gke_nodes.email
    scopes = ["cloud-platform"]
  }
}

module "ubuntu_private_instance" {
  source  = "terraform-google-modules/vm/google//modules/compute_instance"
  version = "~> 10.0"

  region            = var.region
  zone              = var.zone
  subnetwork        = google_compute_subnetwork.private_subnet.self_link
  num_instances     = 1
  hostname          = "${module.label.id}-ubuntu"
  instance_template = module.ubuntu_private_template.self_link
}
```

#### Public IP vs Private IP — the one setting that changes

| | Private instance | Public instance |
|---|---|---|
| `access_config` | `[]` (empty) | `[{ nat_ip = "", network_tier = "PREMIUM" }]` |
| `subnetwork` | `private_subnet` | `public_subnet` |
| SSH access | Via bastion jump host | Direct SSH |
| Internet inbound | Blocked | Allowed |

The `access_config` block is what tells GCP to assign (or not assign) a public IP — it is the single most important setting for controlling public exposure.

---

### 10. Dynamic Loops — Subnets and Instances

Using `for_each` and `for` expressions eliminates copy-paste and makes infrastructure scale by editing a variable map rather than adding new resource blocks.

#### Dynamic subnets with `for_each`

```hcl
variable "subnets" {
  type = map(object({
    cidr    = string
    region  = string
    private = bool
  }))
}

resource "google_compute_subnetwork" "subnets" {
  for_each = var.subnets

  name                     = "${module.label.id}-${each.key}"
  ip_cidr_range            = each.value.cidr
  region                   = each.value.region
  network                  = google_compute_network.vpc.id
  private_ip_google_access = each.value.private
}
```

Adding a new subnet = one block in `terraform.tfvars`. No Terraform code changes.

#### Filtering with `for_each` + condition

```hcl
# Cloud NAT only for private subnets
resource "google_compute_router_nat" "nats" {
  for_each = {
    for name, subnet in var.subnets : name => subnet
    if subnet.private == true    # filter — skip public subnets
  }
  ...
}
```

#### Dynamic instances with `for_each`

```hcl
variable "instances" {
  type = map(object({
    machine_type         = string
    disk_size_gb         = number
    source_image_family  = string
    source_image_project = string
    subnet               = string
    public_ip            = bool
    tags                 = list(string)
  }))
}

module "instance_templates" {
  for_each = var.instances
  source   = "terraform-google-modules/vm/google//modules/instance_template"
  version  = "~> 10.0"

  # Conditional public IP based on variable
  access_config = each.value.public_ip ? [
    { nat_ip = "", network_tier = "PREMIUM" }
  ] : []

  labels = merge(module.label.tags, { instance = each.key })
}

module "instances" {
  for_each          = var.instances
  source            = "terraform-google-modules/vm/google//modules/compute_instance"
  version           = "~> 10.0"
  instance_template = module.instance_templates[each.key].self_link
}
```

#### Loop types used and when to use them

| Pattern | Syntax | When to use |
|---|---|---|
| `for_each` on map | `for_each = var.subnets` | One resource per map entry |
| `for_each` on set | `for_each = toset([...])` | Deduplicate (e.g. one router per region) |
| Filter expression | `for k, v in map : k => v if v.private` | Conditional resource creation |
| Ternary | `condition ? value_if_true : value_if_false` | Conditional attribute values |
| Output transform | `for name in keys(var.instances) : name => ...` | Reshape outputs |

#### Common interview questions — loops

**Q: What is the difference between `count` and `for_each`?**
`count` creates resources indexed by number (`resource[0]`, `resource[1]`). If you remove the middle item, all higher-indexed resources are destroyed and recreated. `for_each` creates resources indexed by map key (`resource["bastion"]`, `resource["db"]`). Removing one key only destroys that one resource — the others are unaffected. Always prefer `for_each` for maps and sets.

**Q: How do you conditionally create a resource in Terraform?**
Two ways: (1) `count = condition ? 1 : 0` — creates 0 or 1 of the resource. (2) `for_each` with a filtered map — creates the resource only for entries that match the filter condition. `for_each` is preferred because it gives the resource a meaningful key instead of an index.

**Q: What is `toset()` used for in `for_each`?**
`for_each` requires a map or a set — it cannot accept a list (lists can have duplicates, which would create conflicting keys). `toset()` converts a list to a set, removing duplicates. Used when deduplicating values like region names from a subnet map.

---

### 11. Terraform Workspaces

Terraform workspaces isolate state between environments. Each workspace has its own `terraform.tfstate` — changes in `dev` cannot affect `prod`.

#### Workspace commands

```bash
# Create workspaces
terraform workspace new dev
terraform workspace new staging
terraform workspace new prod

# List workspaces (* = active)
terraform workspace list
# * dev
#   staging
#   prod

# Switch workspace
terraform workspace select prod

# Deploy to current workspace
terraform plan  -var-file="workspaces/prod.tfvars"
terraform apply -var-file="workspaces/prod.tfvars"

# Destroy only this workspace — others untouched
terraform workspace select dev
terraform destroy -var-file="workspaces/dev.tfvars"
```

#### Workspace-aware naming via `terraform.workspace`

```hcl
locals {
  env = terraform.workspace   # "dev" | "staging" | "prod"
}

module "label" {
  environment = local.env     # tag all resources with the workspace name
  tags = {
    workspace = terraform.workspace
  }
}
```

This means every resource name and tag automatically reflects which workspace created it.

#### Per-workspace tfvars files

```
terraform/
└── workspaces/
    ├── dev.tfvars      # e2-micro, 1 node, 10.0.x.0/24
    ├── staging.tfvars  # e2-small, 2 nodes, 10.1.x.0/24
    └── prod.tfvars     # e2-medium, 3 nodes, 10.2.x.0/24
```

**Key design:** Subnet CIDRs use different octets per environment to avoid overlap:

| Environment | CIDR range | Zone |
|---|---|---|
| dev | `10.0.x.0/24` | `us-central1-a` |
| staging | `10.1.x.0/24` | `us-central1-b` |
| prod | `10.2.x.0/24` | `us-central1-c` |

#### State isolation

```
HCP Terraform
  └── workspace: sample-poc-gke
        ├── terraform.tfstate.d/dev/terraform.tfstate
        ├── terraform.tfstate.d/staging/terraform.tfstate
        └── terraform.tfstate.d/prod/terraform.tfstate
```

Each state file is independently locked — concurrent applies to different environments are safe.

#### Environment differences per workspace

| Resource | dev | staging | prod |
|---|---|---|---|
| GKE nodes | 1 × e2-micro | 2 × e2-small | 3 × e2-medium |
| Backend instances | 1 | 2 | 3 |
| DB disk | 20GB pd-standard | 50GB pd-standard | 100GB pd-ssd |
| Subnet CIDR | `10.0.x.0/24` | `10.1.x.0/24` | `10.2.x.0/24` |
| Zone | `us-central1-a` | `us-central1-b` | `us-central1-c` |

#### Common interview questions — workspaces

**Q: What is a Terraform workspace and how does it differ from a separate directory?**
Both isolate state, but workspaces share the same code — you switch context with `terraform workspace select`. Separate directories have completely independent code. Workspaces work well for identical infrastructure at different scales (dev/staging/prod with the same modules). Separate directories work better when environments have significantly different architecture.

**Q: What happens if you run `terraform apply` without selecting a workspace?**
It runs against the `default` workspace. The `default` workspace always exists and cannot be deleted. For multi-environment setups, the `default` workspace is typically left unused — all real environments get named workspaces.

**Q: How do you prevent a `terraform destroy` in one workspace from affecting another?**
Workspaces have fully isolated state files. `terraform destroy` in `dev` only destroys resources tracked in `dev`'s state file. The `staging` and `prod` state files are unaffected — Terraform has no knowledge of them from within the `dev` workspace.

**Q: What is the difference between `terraform workspace` and HCP Terraform workspaces?**
Terraform CLI workspaces are local state isolation within one directory. HCP Terraform (app.terraform.io) workspaces are remote, with their own variables, run history, team access controls, and locking. This project uses HCP Terraform workspaces (the `cloud {}` block in `main.tf`) — these are more robust for teams than local CLI workspaces.

---

### Full Terraform Infrastructure Stack — Deployment Order

When you run `terraform apply` with the complete module stack, Terraform resolves dependencies and deploys in this order:

```
1.  module.label               → generates names + tags (no cloud resource)
2.  google_compute_network.vpc → custom VPC
3.  google_compute_subnetwork  → public, private, db subnets (for_each)
4.  google_compute_router      → one router per region (for_each + toset)
5.  google_compute_router_nat  → NAT for private subnets only (filtered for_each)
6.  google_compute_route       → public + private routes
7.  google_compute_firewall    → single ingress SG
8.  google_service_account     → 4 service accounts (parallel)
9.  google_project_iam_member  → all IAM bindings (for_each loop)
10. google_container_cluster   → GKE control plane
11. google_container_node_pool → GKE worker nodes
12. module.instance_templates  → VM templates (for_each)
13. module.instances           → actual VMs (for_each)
```

One `terraform apply` deploys the full stack. Terraform parallelises steps that have no dependencies.

---

### Module Stack Summary

| Module / Resource | What it does | Key pattern |
|---|---|---|
| `module.label` | Consistent names + tags | Single source of truth |
| `google_compute_network` | Custom VPC | `auto_create_subnetworks = false` |
| `google_compute_subnetwork` | Public + private subnets | `for_each` on `var.subnets` |
| `google_compute_router_nat` | NAT for private subnets | Filtered `for_each` |
| `google_compute_route` | Routing rules | Tag-based routing |
| `google_compute_firewall` | Single ingress SG | One rule, all source ranges |
| `google_service_account` | IAM profiles per component | Least privilege |
| `google_project_iam_member` | Role bindings | `for_each` on `local.iam_bindings` |
| `module.instance_templates` | VM templates | `for_each` + conditional `access_config` |
| `module.instances` | Actual VMs | `for_each` referencing templates |
| Terraform workspaces | Per-environment isolation | `terraform.workspace` in naming |

---

## Part 12 — Ansible OpenVPN Provisioning

This section covers how to use Ansible to provision an OpenVPN server on a GCE instance with a public IP, connect to it via SSH using that public IP, and point the Ansible inventory to localhost for the control machine.

---

### What we are building

```
Your machine (Ansible control node)
      │
      │  SSH over port 22 (public IP)
      ▼
GCE Instance (public subnet, public IP)
      │  Ansible installs + configures OpenVPN
      ▼
OpenVPN server listening on UDP 1194
      │
      ▼
VPN clients connect → tunnel through the GCE instance
      │
      ▼
Private subnet resources (GKE nodes, DB) reachable via VPN
```

This pattern is useful for giving developers secure access to private GKE nodes and the PostgreSQL instance without exposing them to the internet.

---

### Inventory Design — Two Hosts, Two Purposes

The key concept is that your Ansible inventory has **two separate host groups**:

1. `localhost` — the control machine (your Mac / CI runner) that runs `gcloud`, `kubectl`, and `terraform`
2. `openvpn` — the remote GCE instance reached via its **public IP over SSH**

```ini
# ansible/inventory/hosts.ini

[gke]
localhost ansible_connection=local

[gke:vars]
project_id=project-2ebacf4c-df2d-4e62-b11
cluster_name=sample-poc-cluster
cluster_zone=us-central1-a
region=us-central1

# ─── OpenVPN instance — connect via public IP over SSH ───────────────────────
[openvpn]
<OPENVPN_PUBLIC_IP> ansible_user=ubuntu ansible_ssh_private_key_file=~/.ssh/gcp_key

[openvpn:vars]
ansible_python_interpreter=/usr/bin/python3
vpn_port=1194
vpn_proto=udp
vpn_network=10.8.0.0
vpn_subnet=255.255.255.0
```

**Why `ansible_connection=local` for `gke` but SSH for `openvpn`:**

| Group | Connection | Why |
|---|---|---|
| `gke` | `ansible_connection=local` | Runs `kubectl`/`gcloud` locally — no SSH needed |
| `openvpn` | SSH via public IP | Must connect to a remote VM to install software |

---

### File Structure

```
ansible/
├── ansible.cfg
├── inventory/
│   └── hosts.ini               # localhost + openvpn public IP
├── group_vars/
│   ├── gke.yml                 # existing GKE variables
│   └── openvpn.yml             # OpenVPN-specific variables
└── playbooks/
    ├── bootstrap-cluster.yml   # existing
    └── provision-openvpn.yml   # new — installs + configures OpenVPN
```

---

### Group Variables — `ansible/group_vars/openvpn.yml`

```yaml
---
# OpenVPN server configuration variables

vpn_port: 1194
vpn_proto: udp
vpn_network: "10.8.0.0"
vpn_subnet: "255.255.255.0"
vpn_server_cn: "vpn.sample-poc"

# Client config output directory on control machine
vpn_client_output_dir: "{{ playbook_dir }}/../vpn-clients"

# EasyRSA key parameters
easyrsa_req_country: "US"
easyrsa_req_province: "CA"
easyrsa_req_city: "SanFrancisco"
easyrsa_req_org: "SamplePOC"
easyrsa_req_email: "admin@sample-poc.com"
easyrsa_req_ou: "DevOps"
```

---

### Playbook — `ansible/playbooks/provision-openvpn.yml`

```yaml
---
- name: Provision OpenVPN server on GCE instance
  hosts: openvpn               # targets the remote VM via public IP SSH
  become: true                 # sudo required for package install + system config
  gather_facts: true           # needed for ansible_default_ipv4.address

  tasks:

    # ── 1. System packages ─────────────────────────────────────────────────
    - name: Update apt cache
      apt:
        update_cache: true
        cache_valid_time: 3600

    - name: Install OpenVPN and EasyRSA
      apt:
        name:
          - openvpn
          - easy-rsa
          - ufw
        state: present

    # ── 2. PKI setup with EasyRSA ──────────────────────────────────────────
    - name: Create EasyRSA directory
      file:
        path: /etc/openvpn/easy-rsa
        state: directory
        mode: "0755"

    - name: Copy EasyRSA into working directory
      command: cp -r /usr/share/easy-rsa/* /etc/openvpn/easy-rsa/
      args:
        creates: /etc/openvpn/easy-rsa/easyrsa   # skip if already done (idempotent)

    - name: Write EasyRSA vars file
      copy:
        dest: /etc/openvpn/easy-rsa/vars
        content: |
          set_var EASYRSA_REQ_COUNTRY   "{{ easyrsa_req_country }}"
          set_var EASYRSA_REQ_PROVINCE  "{{ easyrsa_req_province }}"
          set_var EASYRSA_REQ_CITY      "{{ easyrsa_req_city }}"
          set_var EASYRSA_REQ_ORG       "{{ easyrsa_req_org }}"
          set_var EASYRSA_REQ_EMAIL     "{{ easyrsa_req_email }}"
          set_var EASYRSA_REQ_OU        "{{ easyrsa_req_ou }}"
          set_var EASYRSA_ALGO          "ec"
          set_var EASYRSA_DIGEST        "sha512"

    - name: Initialise PKI
      command: ./easyrsa init-pki
      args:
        chdir: /etc/openvpn/easy-rsa
        creates: /etc/openvpn/easy-rsa/pki   # idempotent — skip if PKI exists

    - name: Build CA (non-interactive)
      command: ./easyrsa --batch build-ca nopass
      args:
        chdir: /etc/openvpn/easy-rsa
        creates: /etc/openvpn/easy-rsa/pki/ca.crt

    - name: Generate server certificate and key
      command: ./easyrsa --batch gen-req server nopass
      args:
        chdir: /etc/openvpn/easy-rsa
        creates: /etc/openvpn/easy-rsa/pki/private/server.key

    - name: Sign server certificate
      command: ./easyrsa --batch sign-req server server
      args:
        chdir: /etc/openvpn/easy-rsa
        creates: /etc/openvpn/easy-rsa/pki/issued/server.crt

    - name: Generate Diffie-Hellman parameters
      command: ./easyrsa gen-dh
      args:
        chdir: /etc/openvpn/easy-rsa
        creates: /etc/openvpn/easy-rsa/pki/dh.pem

    - name: Generate TLS auth key
      command: openvpn --genkey secret /etc/openvpn/easy-rsa/pki/ta.key
      args:
        creates: /etc/openvpn/easy-rsa/pki/ta.key

    # ── 3. Copy PKI files into /etc/openvpn/server ─────────────────────────
    - name: Copy server certs to /etc/openvpn/server
      copy:
        src: "{{ item.src }}"
        dest: "{{ item.dest }}"
        remote_src: true       # files already on the remote VM — no local transfer
        mode: "0600"
      loop:
        - { src: /etc/openvpn/easy-rsa/pki/ca.crt,           dest: /etc/openvpn/server/ca.crt }
        - { src: /etc/openvpn/easy-rsa/pki/issued/server.crt, dest: /etc/openvpn/server/server.crt }
        - { src: /etc/openvpn/easy-rsa/pki/private/server.key, dest: /etc/openvpn/server/server.key }
        - { src: /etc/openvpn/easy-rsa/pki/dh.pem,            dest: /etc/openvpn/server/dh.pem }
        - { src: /etc/openvpn/easy-rsa/pki/ta.key,            dest: /etc/openvpn/server/ta.key }

    # ── 4. Write OpenVPN server config ─────────────────────────────────────
    - name: Write OpenVPN server.conf
      copy:
        dest: /etc/openvpn/server/server.conf
        content: |
          port {{ vpn_port }}
          proto {{ vpn_proto }}
          dev tun

          ca   /etc/openvpn/server/ca.crt
          cert /etc/openvpn/server/server.crt
          key  /etc/openvpn/server/server.key
          dh   /etc/openvpn/server/dh.pem

          auth SHA512
          tls-crypt /etc/openvpn/server/ta.key

          topology subnet
          server {{ vpn_network }} {{ vpn_subnet }}

          # Push DNS and default route to clients
          push "redirect-gateway def1 bypass-dhcp"
          push "dhcp-option DNS 8.8.8.8"
          push "dhcp-option DNS 8.8.4.4"

          # Push private subnet route so VPN clients reach GKE/DB
          push "route 10.0.0.0 255.255.0.0"

          keepalive 10 120
          cipher AES-256-GCM
          user nobody
          group nogroup
          persist-key
          persist-tun
          status /var/log/openvpn/openvpn-status.log
          log /var/log/openvpn/openvpn.log
          verb 3
        mode: "0644"
      notify: restart openvpn   # trigger handler only if config changed

    # ── 5. Enable IP forwarding ─────────────────────────────────────────────
    - name: Enable IPv4 forwarding
      sysctl:
        name: net.ipv4.ip_forward
        value: "1"
        state: present
        reload: true

    # ── 6. UFW firewall rules ───────────────────────────────────────────────
    - name: Allow SSH through UFW
      ufw:
        rule: allow
        port: "22"
        proto: tcp

    - name: Allow OpenVPN through UFW
      ufw:
        rule: allow
        port: "{{ vpn_port }}"
        proto: "{{ vpn_proto }}"

    - name: Enable UFW
      ufw:
        state: enabled
        policy: deny    # default deny — only SSH + VPN allowed in

    # ── 7. Enable and start OpenVPN ─────────────────────────────────────────
    - name: Create OpenVPN log directory
      file:
        path: /var/log/openvpn
        state: directory
        mode: "0755"

    - name: Enable and start OpenVPN service
      systemd:
        name: openvpn-server@server
        enabled: true
        state: started
        daemon_reload: true

    # ── 8. Generate client certificate ─────────────────────────────────────
    - name: Generate client certificate and key
      command: ./easyrsa --batch gen-req client1 nopass
      args:
        chdir: /etc/openvpn/easy-rsa
        creates: /etc/openvpn/easy-rsa/pki/private/client1.key

    - name: Sign client certificate
      command: ./easyrsa --batch sign-req client client1
      args:
        chdir: /etc/openvpn/easy-rsa
        creates: /etc/openvpn/easy-rsa/pki/issued/client1.crt

    # ── 9. Fetch certs to control machine (localhost) ───────────────────────
    - name: Fetch CA cert to control machine
      fetch:
        src: /etc/openvpn/easy-rsa/pki/ca.crt
        dest: "{{ vpn_client_output_dir }}/ca.crt"
        flat: true     # save as ca.crt not nested in hostname/path

    - name: Fetch client cert to control machine
      fetch:
        src: /etc/openvpn/easy-rsa/pki/issued/client1.crt
        dest: "{{ vpn_client_output_dir }}/client1.crt"
        flat: true

    - name: Fetch client key to control machine
      fetch:
        src: /etc/openvpn/easy-rsa/pki/private/client1.key
        dest: "{{ vpn_client_output_dir }}/client1.key"
        flat: true
      no_log: true     # never print the private key to terminal

    - name: Fetch TLS auth key to control machine
      fetch:
        src: /etc/openvpn/easy-rsa/pki/ta.key
        dest: "{{ vpn_client_output_dir }}/ta.key"
        flat: true
      no_log: true

    # ── 10. Write client .ovpn config on control machine ───────────────────
    - name: Write client .ovpn profile
      delegate_to: localhost         # run this task on control machine, not remote VM
      become: false
      copy:
        dest: "{{ vpn_client_output_dir }}/client1.ovpn"
        content: |
          client
          dev tun
          proto {{ vpn_proto }}
          remote {{ ansible_host }} {{ vpn_port }}
          resolv-retry infinite
          nobind
          persist-key
          persist-tun
          remote-cert-tls server
          auth SHA512
          cipher AES-256-GCM
          verb 3
          key-direction 1

          <ca>
          {{ lookup('file', vpn_client_output_dir + '/ca.crt') }}
          </ca>
          <cert>
          {{ lookup('file', vpn_client_output_dir + '/client1.crt') }}
          </cert>
          <key>
          {{ lookup('file', vpn_client_output_dir + '/client1.key') }}
          </key>
          <tls-auth>
          {{ lookup('file', vpn_client_output_dir + '/ta.key') }}
          </tls-auth>
        mode: "0600"

    # ── 11. Print connection summary ────────────────────────────────────────
    - name: Print OpenVPN connection details
      debug:
        msg:
          - "OpenVPN server: {{ ansible_host }}:{{ vpn_port }}/{{ vpn_proto }}"
          - "Client profile: {{ vpn_client_output_dir }}/client1.ovpn"
          - "Import client1.ovpn into Tunnelblick / OpenVPN Connect to connect"

  # ── Handlers ───────────────────────────────────────────────────────────────
  handlers:
    - name: restart openvpn
      systemd:
        name: openvpn-server@server
        state: restarted
```

---

### How to Run

#### Step 1 — Get the public IP from Terraform output

```bash
cd terraform
terraform output ubuntu_public_ip
# e.g. 34.70.123.45
```

#### Step 2 — Add the public IP to inventory

```bash
# ansible/inventory/hosts.ini
[openvpn]
34.70.123.45 ansible_user=ubuntu ansible_ssh_private_key_file=~/.ssh/gcp_key
```

Or pass it at runtime with `-e`:

```bash
ansible-playbook playbooks/provision-openvpn.yml \
  -i inventory/hosts.ini \
  -e "ansible_host=34.70.123.45"
```

#### Step 3 — Ensure firewall allows UDP 1194

The GCE instance needs a firewall rule for the VPN port (already covered by the `ingress_sg` rule — add UDP 1194 if not present):

```hcl
# terraform/main.tf
resource "google_compute_firewall" "openvpn" {
  name    = "${module.label.id}-openvpn"
  network = google_compute_network.vpc.name

  allow {
    protocol = "udp"
    ports    = ["1194"]
  }

  source_ranges = ["0.0.0.0/0"]
  target_tags   = ["openvpn"]
}
```

#### Step 4 — Run the playbook

```bash
cd ansible
ansible-playbook playbooks/provision-openvpn.yml \
  -i inventory/hosts.ini \
  --limit openvpn
```

`--limit openvpn` ensures only the VPN host group is targeted — the `gke` group (localhost) is not touched.

#### Step 5 — Connect

```bash
# macOS — import into Tunnelblick
open vpn-clients/client1.ovpn

# Linux — connect via CLI
sudo openvpn --config vpn-clients/client1.ovpn
```

---

### How ansible.cfg Points to localhost

Your existing `ansible/ansible.cfg` already handles this correctly:

```ini
[defaults]
inventory          = inventory/hosts.ini   # loads both [gke] localhost and [openvpn] remote
host_key_checking  = False                 # skip SSH host key prompt on first connect
stdout_callback    = yaml

[ssh_connection]
pipelining = True    # speeds up SSH tasks by reducing round-trips
```

The `[gke]` group in `hosts.ini` uses `ansible_connection=local` — no SSH, tasks run directly in the current shell. The `[openvpn]` group uses the default SSH connection with the public IP. Both groups coexist in the same inventory file — Ansible targets whichever group you specify with `--limit` or `hosts:` in the playbook.

---

### Key Ansible Concepts Used

#### `delegate_to: localhost`

Task 10 (write the `.ovpn` file) runs on the **control machine**, not the remote VM. `delegate_to: localhost` redirects that one task while the rest of the play still runs on the remote VPN host.

```yaml
- name: Write client .ovpn profile
  delegate_to: localhost    # run here, not on the VPN VM
  become: false             # no sudo needed on local machine
  copy:
    dest: "{{ vpn_client_output_dir }}/client1.ovpn"
```

#### `fetch` module

Copies files **from the remote VM to the control machine** (opposite of `copy`). Used to retrieve the generated certificates to build the client profile locally.

```yaml
- name: Fetch CA cert
  fetch:
    src: /etc/openvpn/easy-rsa/pki/ca.crt   # path on remote VM
    dest: vpn-clients/ca.crt                  # path on control machine
    flat: true                                # don't nest in hostname subdirectory
```

#### `args: creates:` — idempotency for `command`

The `command` module is not natively idempotent — Ansible cannot know if `easyrsa init-pki` already ran. The `creates:` argument makes it idempotent by skipping the task if the specified file already exists:

```yaml
- name: Initialise PKI
  command: ./easyrsa init-pki
  args:
    creates: /etc/openvpn/easy-rsa/pki   # skip if pki/ already exists
```

Re-running the playbook after a partial failure is safe — completed steps are skipped.

#### `no_log: true` — protect private keys

Any task that handles private key material (`client1.key`, `ta.key`) must set `no_log: true` to prevent the key content from appearing in Ansible output or CI logs.

#### Handler — restart only on change

```yaml
notify: restart openvpn   # on the config write task
...
handlers:
  - name: restart openvpn
    systemd:
      name: openvpn-server@server
      state: restarted
```

The OpenVPN service only restarts if `server.conf` actually changed — prevents unnecessary restarts on re-runs.

---

### Full Connection Flow

```
1. Developer runs:
   ansible-playbook provision-openvpn.yml -i inventory/hosts.ini

2. Ansible connects to openvpn group via SSH:
   ssh ubuntu@34.70.123.45 (public IP)

3. Playbook runs on remote VM:
   apt install openvpn easy-rsa
   easyrsa init-pki → build-ca → gen-req server → sign-req server
   easyrsa gen-req client1 → sign-req client client1
   writes /etc/openvpn/server/server.conf
   systemctl enable + start openvpn-server@server

4. fetch module copies certs to control machine:
   ca.crt, client1.crt, client1.key, ta.key → vpn-clients/

5. delegate_to: localhost writes vpn-clients/client1.ovpn
   (embedded certs, server public IP, port 1194)

6. Developer imports client1.ovpn into Tunnelblick / OpenVPN Connect

7. VPN tunnel established:
   Developer machine → UDP 1194 → GCE VM → private subnet (10.0.2.0/24)
   GKE nodes + PostgreSQL now reachable without public IPs
```

---

### Common Interview Questions — Ansible + OpenVPN

**Q: Why use Ansible instead of a shell script to install OpenVPN?**
A shell script runs linearly — if it fails halfway through, you don't know which steps completed and re-running it may duplicate work (re-initialising the PKI would invalidate existing certificates). Ansible's `creates:` argument on each `command` task makes the playbook idempotent — re-running it skips already-completed steps. Ansible also gives structured task-by-task output with clear pass/fail status, which a shell script cannot.

**Q: What is `delegate_to: localhost` and when do you use it?**
`delegate_to` redirects a single task to run on a different host than the rest of the play. The play targets the remote VPN VM, but the task that writes the `.ovpn` file should run on the control machine (your Mac). `delegate_to: localhost` lets one task run locally while the rest of the play continues on the remote host.

**Q: How does the `fetch` module differ from the `copy` module?**
`copy` pushes files from the control machine to the remote host. `fetch` pulls files from the remote host to the control machine. Used here to retrieve generated certificates from the VPN VM so they can be embedded in the client `.ovpn` profile locally.

**Q: How do you handle two different connection types (local and SSH) in the same inventory?**
Two host groups with different connection settings in `hosts.ini`: `[gke]` uses `ansible_connection=local` (no SSH, runs tasks directly in the shell), `[openvpn]` uses the default SSH connection with `ansible_user` and `ansible_ssh_private_key_file`. Each group is targeted independently with `hosts:` in the playbook or `--limit` on the command line.

**Q: How do you make `command` tasks idempotent in Ansible?**
The `command` and `shell` modules are not natively idempotent — Ansible cannot inspect their effect. Use `args: creates: <path>` to tell Ansible to skip the task if a specific file already exists. For example, `creates: /etc/openvpn/easy-rsa/pki` skips `easyrsa init-pki` if the PKI directory is already present. This is the standard pattern for one-time setup commands.

**Q: Why does the VPN push a route for `10.0.0.0/255.255.0.0`?**
VPN clients need to know that traffic destined for the private subnet (`10.0.0.0/16`) should go through the VPN tunnel, not the local network. The `push "route"` directive in `server.conf` sends this routing instruction to every connecting client automatically — no manual route configuration on each developer's machine.

**Q: What firewall changes are needed on GCP for OpenVPN?**
One additional firewall rule: allow inbound UDP port 1194 from `0.0.0.0/0` targeting the `openvpn` network tag. The existing SSH rule (port 22) covers the Ansible connection during provisioning. The existing `private_ingress` rule already allows the VPN server to reach private subnet resources once the tunnel is established.

---

### Ansible + OpenVPN — Architecture in Context

```
Your machine
  │
  ├── ansible-playbook provision-openvpn.yml
  │       │  SSH to public IP (provisioning)
  │       ▼
  │   GCE VM (public subnet 10.0.1.x, public IP 34.70.123.45)
  │       └── OpenVPN server (UDP 1194)
  │
  └── after provisioning:
      OpenVPN client (Tunnelblick / client1.ovpn)
              │  UDP 1194 to 34.70.123.45
              ▼
          GCE VM (VPN server)
              │  routes traffic into VPC
              ▼
          Private subnet (10.0.2.x)
              ├── GKE nodes  (kubectl works without bastion)
              └── DB instance (psql works directly)
```

The VPN server lives in the public subnet (needs a public IP for clients to connect) but routes traffic into the private subnet. This is the standard split-tunnel VPN architecture — client internet traffic goes direct, only VPC traffic goes through the tunnel.

---

## Part 13 — OpenVPN User Management and Authentication

This section covers how to create VPN users (certificate-based), revoke them, and add username/password authentication on top of certificate auth — all managed via Ansible playbooks.

---

### Two Authentication Layers

OpenVPN supports two independent authentication mechanisms that can be stacked:

| Layer | What it checks | Configured by |
|---|---|---|
| **Certificate auth** | Does the client have a valid signed cert? | EasyRSA PKI |
| **Username/password auth** | Do the credentials match a user database? | `auth-user-pass-verify` script |

Using both layers together means a compromised certificate alone is not enough — the attacker also needs the user's password. This is **two-factor VPN authentication**.

```
Client connects
      │
      ▼
Server checks: valid certificate from our CA?  ─── No  ──► REJECTED
      │ Yes
      ▼
Server checks: username + password correct?    ─── No  ──► REJECTED
      │ Yes
      ▼
VPN tunnel established
```

---

### File Structure

```
ansible/
├── inventory/
│   └── hosts.ini
├── group_vars/
│   └── openvpn.yml
└── playbooks/
    ├── provision-openvpn.yml       # existing — installs server
    ├── openvpn-add-user.yml        # new — creates cert + system user
    ├── openvpn-revoke-user.yml     # new — revokes cert + removes user
    └── openvpn-configure-auth.yml  # new — enables username/password auth
```

---

### Playbook 1 — Create a VPN User

`ansible/playbooks/openvpn-add-user.yml`

This playbook:
1. Generates a certificate for the new user via EasyRSA
2. Creates a system user on the VPN server (for password auth)
3. Fetches the certs to the control machine
4. Writes a ready-to-use `.ovpn` profile

```yaml
---
- name: Create OpenVPN user
  hosts: openvpn
  become: true
  gather_facts: true

  vars:
    vpn_username: "{{ username }}"          # passed via -e "username=alice"
    vpn_client_output_dir: "{{ playbook_dir }}/../vpn-clients/{{ vpn_username }}"

  pre_tasks:
    - name: Validate username is provided
      fail:
        msg: "Must pass -e 'username=<name>' when running this playbook"
      when: username is not defined or username == ""

  tasks:

    # ── 1. Generate client certificate ─────────────────────────────────────
    - name: Generate client certificate request
      command: ./easyrsa --batch gen-req {{ vpn_username }} nopass
      args:
        chdir: /etc/openvpn/easy-rsa
        creates: /etc/openvpn/easy-rsa/pki/private/{{ vpn_username }}.key

    - name: Sign client certificate
      command: ./easyrsa --batch sign-req client {{ vpn_username }}
      args:
        chdir: /etc/openvpn/easy-rsa
        creates: /etc/openvpn/easy-rsa/pki/issued/{{ vpn_username }}.crt

    # ── 2. Create system user (for username/password auth) ──────────────────
    - name: Create system user for VPN auth
      user:
        name: "{{ vpn_username }}"
        shell: /usr/sbin/nologin    # no interactive shell — VPN auth only
        create_home: false
        system: true

    - name: Set user password
      user:
        name: "{{ vpn_username }}"
        password: "{{ vpn_password | password_hash('sha512') }}"
      no_log: true    # never print the password
      when: vpn_password is defined

    # ── 3. Create output directory on control machine ───────────────────────
    - name: Create client output directory
      delegate_to: localhost
      become: false
      file:
        path: "{{ vpn_client_output_dir }}"
        state: directory
        mode: "0700"

    # ── 4. Fetch certs to control machine ───────────────────────────────────
    - name: Fetch CA cert
      fetch:
        src: /etc/openvpn/easy-rsa/pki/ca.crt
        dest: "{{ vpn_client_output_dir }}/ca.crt"
        flat: true

    - name: Fetch client certificate
      fetch:
        src: /etc/openvpn/easy-rsa/pki/issued/{{ vpn_username }}.crt
        dest: "{{ vpn_client_output_dir }}/{{ vpn_username }}.crt"
        flat: true

    - name: Fetch client key
      fetch:
        src: /etc/openvpn/easy-rsa/pki/private/{{ vpn_username }}.key
        dest: "{{ vpn_client_output_dir }}/{{ vpn_username }}.key"
        flat: true
      no_log: true

    - name: Fetch TLS auth key
      fetch:
        src: /etc/openvpn/easy-rsa/pki/ta.key
        dest: "{{ vpn_client_output_dir }}/ta.key"
        flat: true
      no_log: true

    # ── 5. Write .ovpn profile on control machine ───────────────────────────
    - name: Write client .ovpn profile
      delegate_to: localhost
      become: false
      copy:
        dest: "{{ vpn_client_output_dir }}/{{ vpn_username }}.ovpn"
        content: |
          client
          dev tun
          proto {{ vpn_proto }}
          remote {{ ansible_host }} {{ vpn_port }}
          resolv-retry infinite
          nobind
          persist-key
          persist-tun
          remote-cert-tls server
          auth SHA512
          cipher AES-256-GCM
          auth-user-pass           # prompt for username + password on connect
          verb 3
          key-direction 1

          <ca>
          {{ lookup('file', vpn_client_output_dir + '/ca.crt') }}
          </ca>
          <cert>
          {{ lookup('file', vpn_client_output_dir + '/' + vpn_username + '.crt') }}
          </cert>
          <key>
          {{ lookup('file', vpn_client_output_dir + '/' + vpn_username + '.key') }}
          </key>
          <tls-auth>
          {{ lookup('file', vpn_client_output_dir + '/ta.key') }}
          </tls-auth>
        mode: "0600"

    # ── 6. Summary ──────────────────────────────────────────────────────────
    - name: Print user creation summary
      debug:
        msg:
          - "User '{{ vpn_username }}' created successfully"
          - "Certificate: {{ vpn_client_output_dir }}/{{ vpn_username }}.crt"
          - "Profile:     {{ vpn_client_output_dir }}/{{ vpn_username }}.ovpn"
          - "Import the .ovpn file into Tunnelblick or OpenVPN Connect"
```

#### Run — create a user

```bash
# Create user with certificate only (no password)
ansible-playbook playbooks/openvpn-add-user.yml \
  -i inventory/hosts.ini \
  --limit openvpn \
  -e "username=alice"

# Create user with certificate + password (two-factor)
ansible-playbook playbooks/openvpn-add-user.yml \
  -i inventory/hosts.ini \
  --limit openvpn \
  -e "username=alice" \
  -e "vpn_password=SecurePass123"
```

Output:

```
vpn-clients/
└── alice/
    ├── ca.crt
    ├── alice.crt
    ├── alice.key
    ├── ta.key
    └── alice.ovpn    ← send this file to alice
```

---

### Playbook 2 — Revoke a VPN User

`ansible/playbooks/openvpn-revoke-user.yml`

Revoking a user means:
1. Revoke their certificate via EasyRSA (adds to CRL — Certificate Revocation List)
2. Regenerate and reload the CRL on the server
3. Remove their system user
4. Delete their certs from the server

```yaml
---
- name: Revoke OpenVPN user
  hosts: openvpn
  become: true

  vars:
    vpn_username: "{{ username }}"    # passed via -e "username=alice"

  pre_tasks:
    - name: Validate username is provided
      fail:
        msg: "Must pass -e 'username=<name>'"
      when: username is not defined or username == ""

    - name: Confirm revocation
      pause:
        prompt: "Revoking user '{{ vpn_username }}'. Press Enter to continue or Ctrl+C to abort"

  tasks:

    # ── 1. Revoke certificate ───────────────────────────────────────────────
    - name: Revoke client certificate
      command: ./easyrsa --batch revoke {{ vpn_username }}
      args:
        chdir: /etc/openvpn/easy-rsa
      ignore_errors: true    # may fail if already revoked — continue regardless

    # ── 2. Regenerate CRL ───────────────────────────────────────────────────
    - name: Generate updated Certificate Revocation List
      command: ./easyrsa gen-crl
      args:
        chdir: /etc/openvpn/easy-rsa

    - name: Copy CRL to OpenVPN server directory
      copy:
        src: /etc/openvpn/easy-rsa/pki/crl.pem
        dest: /etc/openvpn/server/crl.pem
        remote_src: true
        mode: "0644"

    - name: Reload OpenVPN to apply CRL
      systemd:
        name: openvpn-server@server
        state: reloaded    # reload (not restart) — applies CRL without dropping tunnels

    # ── 3. Remove system user ───────────────────────────────────────────────
    - name: Remove system user
      user:
        name: "{{ vpn_username }}"
        state: absent
        remove: true

    # ── 4. Remove certificate files from server ─────────────────────────────
    - name: Remove issued certificate
      file:
        path: /etc/openvpn/easy-rsa/pki/issued/{{ vpn_username }}.crt
        state: absent

    - name: Remove private key
      file:
        path: /etc/openvpn/easy-rsa/pki/private/{{ vpn_username }}.key
        state: absent

    - name: Remove certificate request
      file:
        path: /etc/openvpn/easy-rsa/pki/reqs/{{ vpn_username }}.req
        state: absent

    - name: Print revocation summary
      debug:
        msg:
          - "User '{{ vpn_username }}' has been revoked"
          - "CRL updated — existing session will be dropped on next reconnect"
          - "Distribute updated CRL if clients have local copies"
```

#### Run — revoke a user

```bash
ansible-playbook playbooks/openvpn-revoke-user.yml \
  -i inventory/hosts.ini \
  --limit openvpn \
  -e "username=alice"
```

**What happens to an active session:** OpenVPN checks the CRL on each new connection attempt. An active tunnel stays up until the client reconnects — `state: reloaded` triggers a CRL reload, which causes the server to drop the revoked certificate on the next TLS handshake.

---

### Playbook 3 — Configure Username/Password Authentication

`ansible/playbooks/openvpn-configure-auth.yml`

This playbook adds PAM-based username/password authentication on top of certificate auth. It:
1. Installs the `openvpn-auth-pam` plugin
2. Writes an auth verification script
3. Updates `server.conf` to require `auth-user-pass-verify`
4. Enables the CRL check so revoked certs are rejected

```yaml
---
- name: Configure OpenVPN username/password authentication
  hosts: openvpn
  become: true

  tasks:

    # ── 1. Install PAM plugin ───────────────────────────────────────────────
    - name: Install OpenVPN PAM auth plugin
      apt:
        name: libpam-runtime
        state: present

    # ── 2. Write PAM auth script ────────────────────────────────────────────
    - name: Write auth verification script
      copy:
        dest: /etc/openvpn/server/auth-pam.sh
        content: |
          #!/bin/bash
          # OpenVPN calls this script with username/password via temp file
          # $1 = path to temp file containing "username\npassword"
          USERNAME=$(head -1 "$1")
          PASSWORD=$(tail -1 "$1")

          # Verify against system PAM (checks /etc/shadow)
          /usr/sbin/chkpwd "$USERNAME" "$PASSWORD" 2>/dev/null
          exit $?
        mode: "0755"
        owner: root
        group: root

    # ── 3. Write PAM config for OpenVPN ────────────────────────────────────
    - name: Write PAM config for OpenVPN
      copy:
        dest: /etc/pam.d/openvpn
        content: |
          auth    required   pam_unix.so    shadow nodelay
          account required   pam_unix.so
        mode: "0644"

    # ── 4. Update server.conf to require username/password + CRL ───────────
    - name: Add auth directives to server.conf
      blockinfile:
        path: /etc/openvpn/server/server.conf
        marker: "# {mark} ANSIBLE MANAGED — user auth"
        block: |
          # Require username + password in addition to certificate
          auth-user-pass-verify /etc/openvpn/server/auth-pam.sh via-file
          script-security 2
          username-as-common-name

          # Reject revoked certificates
          crl-verify /etc/openvpn/server/crl.pem
      notify: restart openvpn

    # ── 5. Generate initial CRL (required before crl-verify works) ──────────
    - name: Generate initial CRL
      command: ./easyrsa gen-crl
      args:
        chdir: /etc/openvpn/easy-rsa
        creates: /etc/openvpn/easy-rsa/pki/crl.pem

    - name: Copy CRL to server directory
      copy:
        src: /etc/openvpn/easy-rsa/pki/crl.pem
        dest: /etc/openvpn/server/crl.pem
        remote_src: true
        mode: "0644"

    - name: Print auth configuration summary
      debug:
        msg:
          - "Username/password auth enabled via PAM"
          - "CRL verification enabled — revoked certs are rejected"
          - "Clients need 'auth-user-pass' in their .ovpn profile"
          - "Run openvpn-add-user.yml to create users"

  handlers:
    - name: restart openvpn
      systemd:
        name: openvpn-server@server
        state: restarted
```

#### Run — enable auth

```bash
ansible-playbook playbooks/openvpn-configure-auth.yml \
  -i inventory/hosts.ini \
  --limit openvpn
```

---

### Complete User Lifecycle

```
1. Server provisioned
   ansible-playbook provision-openvpn.yml

2. Auth configured (run once after provisioning)
   ansible-playbook openvpn-configure-auth.yml

3. Add user
   ansible-playbook openvpn-add-user.yml -e "username=alice vpn_password=Pass123"
   → vpn-clients/alice/alice.ovpn  (send to alice)

4. Alice connects
   openvpn --config alice.ovpn
   → prompted for username: alice
   → prompted for password: Pass123
   → certificate verified + password verified → tunnel up

5. Revoke user (alice leaves the company)
   ansible-playbook openvpn-revoke-user.yml -e "username=alice"
   → certificate revoked → CRL updated → user removed
   → alice's next reconnect attempt is rejected
```

---

### How Authentication Works End-to-End

```
Client alice.ovpn connects to 34.70.123.45:1194
        │
        ▼ TLS handshake
OpenVPN server checks certificate
  ├── signed by our CA?           ✓
  ├── not in CRL?                 ✓
  └── CN matches username?        ✓
        │
        ▼ auth-user-pass-verify
Server calls /etc/openvpn/server/auth-pam.sh
  with temp file: "alice\nPass123"
        │
        ▼ PAM checks /etc/shadow
  username alice exists?          ✓
  password matches hash?          ✓
        │
        ▼
Tunnel established — alice is in
```

---

### Key Configuration Directives Explained

| Directive | Where | What it does |
|---|---|---|
| `auth-user-pass-verify <script> via-file` | `server.conf` | Calls the script with creds in a temp file |
| `script-security 2` | `server.conf` | Allows OpenVPN to call external scripts |
| `username-as-common-name` | `server.conf` | Uses the authenticated username as the CN in logs |
| `crl-verify <path>` | `server.conf` | Rejects any cert listed in the CRL |
| `auth-user-pass` | `client.ovpn` | Tells the client to prompt for username/password |
| `shell: /usr/sbin/nologin` | Ansible `user` task | System user exists for PAM auth but cannot SSH |

---

### Common Interview Questions — VPN User Management

**Q: What is a Certificate Revocation List (CRL) and why is it needed?**
A CRL is a list of certificate serial numbers that have been revoked before their expiry date. Without a CRL, a departed employee's `.ovpn` profile would continue to work forever — their certificate is still signed by the CA. `crl-verify` on the server checks every incoming certificate against the CRL and rejects any that appear on it. EasyRSA's `gen-crl` regenerates the CRL file after each revocation.

**Q: Why use `state: reloaded` instead of `state: restarted` when updating the CRL?**
`restarted` drops all active VPN tunnels — every connected user is disconnected. `reloaded` sends a SIGHUP to OpenVPN, which re-reads the CRL without dropping existing connections. Active sessions remain up; only the revoked user is blocked on their next reconnect attempt. For CRL updates, `reloaded` is always preferred over `restarted`.

**Q: What is the difference between certificate auth and username/password auth in OpenVPN?**
Certificate auth verifies the client holds a private key signed by the server's CA — it proves device identity. Username/password auth verifies the user knows a secret — it proves user identity. Using both together is two-factor authentication: a stolen `.ovpn` file is useless without the password, and a stolen password is useless without the certificate.

**Q: Why create system users with `shell: /usr/sbin/nologin` for VPN auth?**
PAM authentication checks system user credentials — the user must exist in `/etc/shadow`. But VPN users should not be able to SSH into the VPN server. Setting `shell: /usr/sbin/nologin` creates the user (so PAM can verify their password) but prevents them from opening an interactive shell session. The user exists only as an authentication identity, not as a real login account.

**Q: How does `via-file` work in `auth-user-pass-verify`?**
OpenVPN writes the client-submitted username and password to a temporary file (one per line), passes the path to the script as `$1`, and waits for the script's exit code — `0` means authenticated, non-zero means rejected. The temp file is deleted after the script exits. `via-file` is preferred over `via-env` because environment variables can be leaked via `/proc`, while temp files are more controlled.

**Q: What happens to an active VPN session when you revoke a user?**
The existing tunnel stays up until the next TLS renegotiation (OpenVPN renegotiates every hour by default). After `state: reloaded`, the server reloads the CRL — the next time the client's session renegotiates, the revoked certificate is detected and the connection is dropped. For immediate disconnection, use `state: restarted` (drops all sessions) or implement `management` interface commands to kill a specific client session by CN.

---

## Part 14 — Ansible: Private Instance Configuration, Disk Management, and Repository Management

This section covers how to use Ansible to configure a private GCE instance (no public IP, reached via bastion jump host), manage disks generically, and manage package repositories generically — all as reusable playbooks.

---

### Inventory — Reaching a Private Instance via Bastion Jump Host

A private instance has no public IP. Ansible reaches it by tunnelling SSH through the bastion host using `ProxyJump`.

```ini
# ansible/inventory/hosts.ini

[gke]
localhost ansible_connection=local

[openvpn]
34.70.123.45 ansible_user=ubuntu ansible_ssh_private_key_file=~/.ssh/gcp_key

# ─── Bastion (public IP — jump host) ─────────────────────────────────────
[bastion]
34.70.200.10 ansible_user=ubuntu ansible_ssh_private_key_file=~/.ssh/gcp_key

# ─── Private instances (no public IP — reached via bastion) ──────────────
[private]
10.0.2.11 ansible_user=ubuntu ansible_ssh_private_key_file=~/.ssh/gcp_key
10.0.2.12 ansible_user=ubuntu ansible_ssh_private_key_file=~/.ssh/gcp_key
10.0.3.10 ansible_user=ubuntu ansible_ssh_private_key_file=~/.ssh/gcp_key

[private:vars]
# ProxyJump — SSH through bastion to reach private IPs
ansible_ssh_common_args='-o StrictHostKeyChecking=no -o ProxyJump=ubuntu@34.70.200.10'
ansible_python_interpreter=/usr/bin/python3
```

**How `ProxyJump` works:**

```
Ansible control node (your Mac)
      │
      │  SSH to 34.70.200.10:22 (bastion, public IP)
      ▼
Bastion host
      │
      │  SSH forward to 10.0.2.11:22 (private IP, internal VPC)
      ▼
Private instance
      │
      ▼  Ansible runs tasks here
```

No VPN required — Ansible handles the double-hop automatically via `ProxyJump`. The private instance never needs a public IP.

---

### File Structure

```
ansible/
├── ansible.cfg
├── inventory/
│   └── hosts.ini
├── group_vars/
│   ├── gke.yml
│   ├── openvpn.yml
│   └── private.yml              # variables for private instances
└── playbooks/
    ├── configure-private-instance.yml    # bootstrap private VM
    ├── disk-management.yml               # generic disk management
    └── repository-management.yml         # generic repository management
```

---

### Group Variables — `ansible/group_vars/private.yml`

```yaml
---
# Common configuration for all private instances

base_packages:
  - curl
  - wget
  - git
  - unzip
  - htop
  - vim
  - net-tools
  - jq

# NTP server for time sync
ntp_servers:
  - 169.254.169.254    # GCP metadata server (most accurate for GCE VMs)

# Sysctl hardening values
sysctl_settings:
  net.ipv4.tcp_syncookies: 1
  net.ipv4.conf.all.rp_filter: 1
  net.ipv4.conf.default.rp_filter: 1
  kernel.randomize_va_space: 2

# SSH hardening
ssh_permit_root_login: "no"
ssh_password_authentication: "no"
ssh_max_auth_tries: 3

# Disk mount base path
disk_mount_base: /mnt/data

# Log retention days
log_retention_days: 30
```

---

### Playbook 1 — Configure Private Instance

`ansible/playbooks/configure-private-instance.yml`

Bootstraps a freshly created private GCE Ubuntu instance — hardens SSH, installs base packages, configures NTP, sets sysctl parameters, and sets up logging.

```yaml
---
- name: Configure private GCE instance
  hosts: private
  become: true
  gather_facts: true

  tasks:

    # ── 1. System update ────────────────────────────────────────────────────
    - name: Update apt cache
      apt:
        update_cache: true
        cache_valid_time: 3600

    - name: Upgrade all packages to latest
      apt:
        upgrade: dist
        autoremove: true

    # ── 2. Install base packages ────────────────────────────────────────────
    - name: Install base packages
      apt:
        name: "{{ base_packages }}"
        state: present

    # ── 3. SSH hardening ────────────────────────────────────────────────────
    - name: Harden SSH configuration
      lineinfile:
        path: /etc/ssh/sshd_config
        regexp: "{{ item.regexp }}"
        line: "{{ item.line }}"
        state: present
        backup: true
      loop:
        - { regexp: '^#?PermitRootLogin',       line: "PermitRootLogin {{ ssh_permit_root_login }}" }
        - { regexp: '^#?PasswordAuthentication', line: "PasswordAuthentication {{ ssh_password_authentication }}" }
        - { regexp: '^#?MaxAuthTries',           line: "MaxAuthTries {{ ssh_max_auth_tries }}" }
        - { regexp: '^#?X11Forwarding',          line: "X11Forwarding no" }
        - { regexp: '^#?AllowTcpForwarding',     line: "AllowTcpForwarding no" }
        - { regexp: '^#?ClientAliveInterval',    line: "ClientAliveInterval 300" }
        - { regexp: '^#?ClientAliveCountMax',    line: "ClientAliveCountMax 2" }
      notify: restart sshd

    # ── 4. Kernel hardening via sysctl ──────────────────────────────────────
    - name: Apply sysctl security settings
      sysctl:
        name: "{{ item.key }}"
        value: "{{ item.value }}"
        state: present
        reload: true
      loop: "{{ sysctl_settings | dict2items }}"

    # ── 5. NTP configuration ────────────────────────────────────────────────
    - name: Install chrony for NTP
      apt:
        name: chrony
        state: present

    - name: Configure NTP servers
      template:
        src: templates/chrony.conf.j2
        dest: /etc/chrony/chrony.conf
        mode: "0644"
      notify: restart chrony

    # ── 6. Log rotation ─────────────────────────────────────────────────────
    - name: Configure logrotate retention
      copy:
        dest: /etc/logrotate.d/custom
        content: |
          /var/log/*.log {
              daily
              rotate {{ log_retention_days }}
              compress
              delaycompress
              missingok
              notifempty
              sharedscripts
          }
        mode: "0644"

    # ── 7. Disable unnecessary services ────────────────────────────────────
    - name: Disable unused services
      systemd:
        name: "{{ item }}"
        enabled: false
        state: stopped
      loop:
        - snapd
        - apport
      ignore_errors: true    # service may not exist on all Ubuntu versions

    # ── 8. Set hostname from inventory ──────────────────────────────────────
    - name: Set hostname
      hostname:
        name: "{{ inventory_hostname }}"

    - name: Update /etc/hosts with hostname
      lineinfile:
        path: /etc/hosts
        regexp: "^127.0.1.1"
        line: "127.0.1.1 {{ inventory_hostname }}"
        state: present

    # ── 9. Create app user ──────────────────────────────────────────────────
    - name: Create application user
      user:
        name: appuser
        shell: /bin/bash
        create_home: true
        groups: sudo
        append: true

    - name: Print configuration summary
      debug:
        msg:
          - "Instance {{ inventory_hostname }} configured"
          - "SSH hardened — root login disabled, password auth disabled"
          - "Base packages installed: {{ base_packages | join(', ') }}"
          - "Sysctl hardening applied"

  handlers:
    - name: restart sshd
      systemd:
        name: sshd
        state: restarted

    - name: restart chrony
      systemd:
        name: chrony
        state: restarted
```

#### Run

```bash
ansible-playbook playbooks/configure-private-instance.yml \
  -i inventory/hosts.ini \
  --limit private
```

---

### Playbook 2 — Generic Disk Management

`ansible/playbooks/disk-management.yml`

A generic, reusable playbook that handles the full disk lifecycle: partition → format → mount → persist in `/etc/fstab`. Driven entirely by a variable map — no code changes needed to add new disks.

#### Variables — define disks in `group_vars/private.yml`

```yaml
# Disk definitions — add entries here to manage additional disks
managed_disks:
  - device: /dev/sdb
    partition: /dev/sdb1
    fstype: ext4
    mount_point: /mnt/data
    mount_opts: defaults,noatime
    label: data-disk
    owner: appuser
    group: appuser
    mode: "0755"

  - device: /dev/sdc
    partition: /dev/sdc1
    fstype: xfs
    mount_point: /mnt/logs
    mount_opts: defaults,noatime,nodiratime
    label: logs-disk
    owner: root
    group: root
    mode: "0755"
```

#### Playbook

```yaml
---
- name: Generic disk management
  hosts: private
  become: true
  gather_facts: true

  tasks:

    # ── 1. Discover attached disks ──────────────────────────────────────────
    - name: List all block devices
      command: lsblk -o NAME,SIZE,TYPE,MOUNTPOINT,FSTYPE
      register: lsblk_output
      changed_when: false    # read-only — never marks changed

    - name: Show attached block devices
      debug:
        msg: "{{ lsblk_output.stdout_lines }}"

    # ── 2. Partition each unpartitioned disk ────────────────────────────────
    - name: Partition disk if no partition exists
      community.general.parted:
        device: "{{ item.device }}"
        number: 1
        state: present
        part_type: primary
        fs_type: "{{ item.fstype }}"
      loop: "{{ managed_disks }}"
      loop_control:
        label: "{{ item.device }}"   # clean loop label in output

    # ── 3. Format partition with filesystem ────────────────────────────────
    - name: Create filesystem on partition
      community.general.filesystem:
        fstype: "{{ item.fstype }}"
        dev: "{{ item.partition }}"
        opts: "-L {{ item.label }}"   # label disk for stable identification
      loop: "{{ managed_disks }}"
      loop_control:
        label: "{{ item.partition }}"

    # ── 4. Create mount point directories ──────────────────────────────────
    - name: Create mount point directories
      file:
        path: "{{ item.mount_point }}"
        state: directory
        owner: "{{ item.owner }}"
        group: "{{ item.group }}"
        mode: "{{ item.mode }}"
      loop: "{{ managed_disks }}"
      loop_control:
        label: "{{ item.mount_point }}"

    # ── 5. Mount and persist in /etc/fstab ─────────────────────────────────
    - name: Mount disk and add to fstab
      mount:
        path: "{{ item.mount_point }}"
        src: "LABEL={{ item.label }}"   # use label not device path — stable across reboots
        fstype: "{{ item.fstype }}"
        opts: "{{ item.mount_opts }}"
        state: mounted    # mounts now AND writes to /etc/fstab
      loop: "{{ managed_disks }}"
      loop_control:
        label: "{{ item.mount_point }}"

    # ── 6. Set ownership on mounted directories ─────────────────────────────
    - name: Set ownership on mount points
      file:
        path: "{{ item.mount_point }}"
        owner: "{{ item.owner }}"
        group: "{{ item.group }}"
        mode: "{{ item.mode }}"
        recurse: false
      loop: "{{ managed_disks }}"
      loop_control:
        label: "{{ item.mount_point }}"

    # ── 7. Verify mounts ────────────────────────────────────────────────────
    - name: Verify all mounts are active
      command: mountpoint -q {{ item.mount_point }}
      loop: "{{ managed_disks }}"
      loop_control:
        label: "{{ item.mount_point }}"
      changed_when: false
      register: mount_check

    - name: Show disk usage after mount
      command: df -h {{ item.mount_point }}
      loop: "{{ managed_disks }}"
      loop_control:
        label: "{{ item.mount_point }}"
      changed_when: false
      register: df_output

    - name: Print disk summary
      debug:
        msg: "{{ item.stdout }}"
      loop: "{{ df_output.results }}"
      loop_control:
        label: "{{ item.item.mount_point }}"
```

#### Run

```bash
# Manage all disks on all private instances
ansible-playbook playbooks/disk-management.yml \
  -i inventory/hosts.ini \
  --limit private

# Manage disks on a specific host only
ansible-playbook playbooks/disk-management.yml \
  -i inventory/hosts.ini \
  --limit 10.0.2.11
```

#### Why use disk labels (`LABEL=`) instead of device paths

| `/dev/sdb1` (device path) | `LABEL=data-disk` |
|---|---|
| Changes if disk order changes at boot | Stable — label is written to the filesystem |
| fstab breaks on VM rebuild | fstab survives disk reattach / VM rebuild |
| Hard to tell disks apart | Human-readable, self-documenting |

GCE persistent disks can reorder on VM restart — always mount by label or UUID, never by `/dev/sdX`.

---

### Playbook 3 — Generic Repository Management

`ansible/playbooks/repository-management.yml`

A generic playbook to manage apt repositories, GPG keys, and package pinning across all private instances. Driven by a variable map — add a new repo by adding one entry to `group_vars/private.yml`.

#### Variables — define repos in `group_vars/private.yml`

```yaml
# Repository definitions
managed_repos:
  - name: docker
    description: Docker CE repository
    key_url: https://download.docker.com/linux/ubuntu/gpg
    key_id: docker
    repo: "deb [arch=amd64 signed-by=/etc/apt/keyrings/docker.gpg] https://download.docker.com/linux/ubuntu {{ ansible_distribution_release }} stable"
    packages:
      - docker-ce
      - docker-ce-cli
      - containerd.io
    enabled: true

  - name: google-cloud-sdk
    description: Google Cloud SDK
    key_url: https://packages.cloud.google.com/apt/doc/apt-key.gpg
    key_id: google-cloud-sdk
    repo: "deb https://packages.cloud.google.com/apt cloud-sdk main"
    packages:
      - google-cloud-sdk
      - google-cloud-sdk-gke-gcloud-auth-plugin
    enabled: true

  - name: kubernetes
    description: Kubernetes apt repository
    key_url: https://pkgs.k8s.io/core:/stable:/v1.29/deb/Release.key
    key_id: kubernetes
    repo: "deb [signed-by=/etc/apt/keyrings/kubernetes.gpg] https://pkgs.k8s.io/core:/stable:/v1.29/deb/ /"
    packages:
      - kubectl
      - kubelet
      - kubeadm
    enabled: true
```

#### Playbook

```yaml
---
- name: Generic repository management
  hosts: private
  become: true
  gather_facts: true

  tasks:

    # ── 1. Ensure keyring directory exists ──────────────────────────────────
    - name: Create apt keyrings directory
      file:
        path: /etc/apt/keyrings
        state: directory
        mode: "0755"

    # ── 2. Download and install GPG keys ────────────────────────────────────
    - name: Download repository GPG keys
      get_url:
        url: "{{ item.key_url }}"
        dest: "/tmp/{{ item.key_id }}.gpg.raw"
        mode: "0644"
        force: false    # skip download if file already exists (idempotent)
      loop: "{{ managed_repos }}"
      loop_control:
        label: "{{ item.name }}"
      when: item.enabled

    - name: Dearmor GPG keys to binary format
      shell: >
        gpg --dearmor < /tmp/{{ item.key_id }}.gpg.raw
        > /etc/apt/keyrings/{{ item.key_id }}.gpg
      args:
        creates: /etc/apt/keyrings/{{ item.key_id }}.gpg   # idempotent
      loop: "{{ managed_repos }}"
      loop_control:
        label: "{{ item.name }}"
      when: item.enabled

    - name: Set correct permissions on GPG keys
      file:
        path: /etc/apt/keyrings/{{ item.key_id }}.gpg
        mode: "0644"
        owner: root
        group: root
      loop: "{{ managed_repos }}"
      loop_control:
        label: "{{ item.name }}"
      when: item.enabled

    # ── 3. Add apt repository sources ───────────────────────────────────────
    - name: Add apt repositories
      apt_repository:
        repo: "{{ item.repo }}"
        filename: "{{ item.name }}"   # writes to /etc/apt/sources.list.d/<name>.list
        state: "{{ 'present' if item.enabled else 'absent' }}"
        update_cache: false           # update cache once after all repos added
      loop: "{{ managed_repos }}"
      loop_control:
        label: "{{ item.name }}"
      register: repo_changes

    # ── 4. Update apt cache once after all repos added ───────────────────────
    - name: Update apt cache after repo changes
      apt:
        update_cache: true
      when: repo_changes.changed

    # ── 5. Install packages from each repo ──────────────────────────────────
    - name: Install packages from managed repositories
      apt:
        name: "{{ item.1 }}"
        state: present
      loop: "{{ managed_repos | subelements('packages') }}"
      loop_control:
        label: "{{ item.1 }}"
      when: item.0.enabled

    # ── 6. Verify installed packages ────────────────────────────────────────
    - name: Verify packages are installed
      command: dpkg -l {{ item.1 }}
      loop: "{{ managed_repos | subelements('packages') }}"
      loop_control:
        label: "{{ item.1 }}"
      when: item.0.enabled
      changed_when: false
      register: pkg_check
      ignore_errors: true

    - name: Report any missing packages
      debug:
        msg: "WARNING — package {{ item.item.1 }} is NOT installed"
      loop: "{{ pkg_check.results }}"
      loop_control:
        label: "{{ item.item.1 }}"
      when: item.rc != 0

    # ── 7. Remove disabled repos ─────────────────────────────────────────────
    - name: Remove disabled repository sources
      apt_repository:
        repo: "{{ item.repo }}"
        filename: "{{ item.name }}"
        state: absent
      loop: "{{ managed_repos }}"
      loop_control:
        label: "{{ item.name }}"
      when: not item.enabled

    - name: Print repository summary
      debug:
        msg:
          - "Repositories managed: {{ managed_repos | selectattr('enabled') | map(attribute='name') | list }}"
          - "Packages installed: {{ managed_repos | selectattr('enabled') | map(attribute='packages') | flatten | list }}"
```

#### Run

```bash
# Apply to all private instances
ansible-playbook playbooks/repository-management.yml \
  -i inventory/hosts.ini \
  --limit private

# Add a new repo without touching existing ones
# 1. Add entry to group_vars/private.yml
# 2. Re-run — existing repos are skipped (idempotent), only new entry runs
ansible-playbook playbooks/repository-management.yml \
  -i inventory/hosts.ini \
  --limit private
```

---

### Complete Private Instance Setup — Run Order

```bash
# Step 1 — configure the instance (SSH hardening, base packages, sysctl)
ansible-playbook playbooks/configure-private-instance.yml \
  -i inventory/hosts.ini --limit private

# Step 2 — set up repositories (Docker, gcloud, kubectl)
ansible-playbook playbooks/repository-management.yml \
  -i inventory/hosts.ini --limit private

# Step 3 — partition, format, and mount data disks
ansible-playbook playbooks/disk-management.yml \
  -i inventory/hosts.ini --limit private
```

---

### Key Ansible Concepts Used

#### `loop_control: label:`

By default, Ansible prints the entire loop variable in task output — for large objects this floods the terminal. `loop_control: label:` replaces it with a short readable string:

```yaml
loop: "{{ managed_disks }}"
loop_control:
  label: "{{ item.mount_point }}"   # prints /mnt/data instead of the full object
```

#### `subelements` filter — nested loops

`subelements` iterates over a list of objects and their nested sub-lists — producing one item per combination:

```yaml
loop: "{{ managed_repos | subelements('packages') }}"
# item.0 = the repo object  (name, key_url, etc.)
# item.1 = the package name (docker-ce, kubectl, etc.)
```

This avoids nested `include_tasks` for simple two-level iterations.

#### `dict2items` filter — iterate over a dictionary

```yaml
loop: "{{ sysctl_settings | dict2items }}"
# item.key   = net.ipv4.tcp_syncookies
# item.value = 1
```

Converts a YAML dict into a list of `{key, value}` objects for `loop`.

#### `lineinfile` — idempotent line editing

Finds a line matching `regexp` and replaces it, or appends if not found. Used for SSH config hardening — safe to re-run because it checks before modifying:

```yaml
- name: Disable root login
  lineinfile:
    path: /etc/ssh/sshd_config
    regexp: '^#?PermitRootLogin'   # matches commented or uncommented line
    line: 'PermitRootLogin no'
```

#### `blockinfile` — idempotent block insertion

Inserts a marked block of text into a file. The `marker` comment wraps the block so Ansible can find and replace it on re-runs:

```yaml
blockinfile:
  path: /etc/openvpn/server/server.conf
  marker: "# {mark} ANSIBLE MANAGED — user auth"
  block: |
    auth-user-pass-verify ...
    script-security 2
```

Re-running updates the block in-place instead of appending duplicates.

#### `mount: state: mounted`

Does two things in one task: mounts the filesystem immediately **and** writes the entry to `/etc/fstab` so it persists across reboots. `state: present` only writes fstab without mounting.

| `state` value | Mounts now | Writes fstab |
|---|---|---|
| `mounted` | Yes | Yes |
| `present` | No | Yes |
| `unmounted` | Unmounts | No change |
| `absent` | Unmounts | Removes from fstab |

---

### Common Interview Questions — Private Instance, Disk, Repository

**Q: How does Ansible connect to a private instance with no public IP?**
Via a bastion jump host using `ProxyJump` in `ansible_ssh_common_args`. Ansible's SSH connection first establishes a session to the bastion's public IP, then forwards the connection to the private instance's internal IP. The private instance only needs to allow SSH from the bastion's internal IP — no public exposure required.

**Q: What is the difference between `lineinfile` and `blockinfile`?**
`lineinfile` manages a single line — it finds a line matching a regex and replaces it, or appends it if not found. `blockinfile` manages a multi-line block wrapped in marker comments — it finds the markers and replaces everything between them. Use `lineinfile` for single config directives, `blockinfile` for config sections that span multiple lines.

**Q: Why mount disks by label instead of device path?**
Device paths like `/dev/sdb` are assigned by the kernel at boot and can change if disk order changes — especially in cloud environments where disks can be reattached. Labels are written into the filesystem itself and are stable regardless of device order. Mounting by `LABEL=data-disk` ensures the correct disk is mounted even after a VM rebuild or disk reattachment.

**Q: Why update the apt cache once after all repos are added, rather than per repo?**
`apt-get update` fetches the package index from every configured repository. Running it once after all repos are added is more efficient than running it after each individual repo. The `register: repo_changes` pattern detects if any repo changed and only triggers the cache update when necessary — if no repos changed, the update is skipped entirely.

**Q: What does `subelements` do in Ansible and when would you use it?**
`subelements` produces a cartesian product of a list of objects with one of their nested list attributes. Used when you need to iterate over `repos × packages` — each combination of repo and package becomes a loop item. Without `subelements`, you would need nested `include_tasks` or a complex `with_nested` construct. It keeps the playbook flat and readable.

**Q: What is `changed_when: false` and when should you use it?**
By default, `command` and `shell` tasks always report `changed` — Ansible cannot know if the command actually changed anything. `changed_when: false` tells Ansible to always mark the task as `ok` regardless of output. Use it for read-only commands (`lsblk`, `df`, `mountpoint -q`, `dpkg -l`) that gather information but never modify state. This keeps the play recap accurate — `changed=0` means nothing was actually modified.

**Q: How do you make a repository management playbook generic enough to handle different repos without changing the playbook code?**
Drive it entirely from a variable map (`managed_repos`) defined in `group_vars`. The playbook tasks loop over the map — adding keys, writing sources, installing packages — without any repo-specific logic in the task itself. Adding a new repository means adding one object to `managed_repos` in `group_vars/private.yml` and re-running the playbook. The playbook code never changes.

---

## Part 15 — AWS Equivalents of All Terraform and Ansible Patterns

This section translates every pattern from Parts 11–14 from GCP to AWS. The Terraform resource names, IAM model, networking primitives, and instance module all differ — this section shows the exact AWS equivalents side by side.

---

### 1. VPC, Internet Gateway, NAT Gateway, Subnets, and Route Tables

In AWS every networking component is an explicit resource. Unlike GCP, there is no `default-internet-gateway` reference — you create and attach every piece.

#### `terraform/main.tf` — AWS networking

```hcl
# ─── Provider ───────────────────────────────────────────────────────────────
terraform {
  required_version = ">= 1.5"
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.0"
    }
  }
}

provider "aws" {
  region = var.region

  # Apply null-label tags to every resource automatically
  default_tags {
    tags = module.label.tags
  }
}

# ─── VPC ────────────────────────────────────────────────────────────────────
resource "aws_vpc" "main" {
  cidr_block           = var.vpc_cidr
  enable_dns_support   = true
  enable_dns_hostnames = true

  tags = { Name = "${module.label.id}-vpc" }
}

# ─── Internet Gateway (explicit in AWS — not needed in GCP) ─────────────────
resource "aws_internet_gateway" "igw" {
  vpc_id = aws_vpc.main.id

  tags = { Name = "${module.label.id}-igw" }
}

# ─── Subnets — dynamic loop ──────────────────────────────────────────────────
resource "aws_subnet" "subnets" {
  for_each = var.subnets

  vpc_id                  = aws_vpc.main.id
  cidr_block              = each.value.cidr
  availability_zone       = each.value.az
  map_public_ip_on_launch = !each.value.private   # public subnets auto-assign public IPs

  tags = { Name = "${module.label.id}-${each.key}" }
}

# ─── Elastic IP for NAT Gateway ──────────────────────────────────────────────
resource "aws_eip" "nat" {
  for_each = {
    for name, subnet in var.subnets : name => subnet
    if !subnet.private    # one EIP per public subnet that hosts a NAT GW
  }

  domain = "vpc"
  tags   = { Name = "${module.label.id}-nat-eip-${each.key}" }
}

# ─── NAT Gateway — in public subnet, used by private subnets ────────────────
resource "aws_nat_gateway" "nat" {
  for_each = {
    for name, subnet in var.subnets : name => subnet
    if !subnet.private
  }

  allocation_id = aws_eip.nat[each.key].id
  subnet_id     = aws_subnet.subnets[each.key].id

  tags = { Name = "${module.label.id}-nat-${each.key}" }

  depends_on = [aws_internet_gateway.igw]
}

# ─── Route Table — public (routes to IGW) ────────────────────────────────────
resource "aws_route_table" "public" {
  vpc_id = aws_vpc.main.id

  route {
    cidr_block = "0.0.0.0/0"
    gateway_id = aws_internet_gateway.igw.id
  }

  tags = { Name = "${module.label.id}-public-rt" }
}

# ─── Route Table — private (routes to NAT GW) ────────────────────────────────
resource "aws_route_table" "private" {
  for_each = {
    for name, subnet in var.subnets : name => subnet
    if subnet.private
  }

  vpc_id = aws_vpc.main.id

  route {
    cidr_block     = "0.0.0.0/0"
    nat_gateway_id = aws_nat_gateway.nat["public-subnet"].id
  }

  tags = { Name = "${module.label.id}-private-rt-${each.key}" }
}

# ─── Route Table Associations ─────────────────────────────────────────────────
resource "aws_route_table_association" "public" {
  for_each = {
    for name, subnet in var.subnets : name => subnet
    if !subnet.private
  }

  subnet_id      = aws_subnet.subnets[each.key].id
  route_table_id = aws_route_table.public.id
}

resource "aws_route_table_association" "private" {
  for_each = {
    for name, subnet in var.subnets : name => subnet
    if subnet.private
  }

  subnet_id      = aws_subnet.subnets[each.key].id
  route_table_id = aws_route_table.private[each.key].id
}
```

#### `terraform/variables.tf` — subnets variable

```hcl
variable "vpc_cidr" {
  type    = string
  default = "10.0.0.0/16"
}

variable "region" {
  type    = string
  default = "us-east-1"
}

variable "subnets" {
  type = map(object({
    cidr    = string
    az      = string
    private = bool
  }))
  default = {
    public-subnet = {
      cidr    = "10.0.1.0/24"
      az      = "us-east-1a"
      private = false
    }
    private-subnet = {
      cidr    = "10.0.2.0/24"
      az      = "us-east-1b"
      private = true
    }
    db-subnet = {
      cidr    = "10.0.3.0/24"
      az      = "us-east-1c"
      private = true
    }
  }
}
```

#### GCP vs AWS Networking Comparison

| Concept | GCP | AWS |
|---|---|---|
| Internet gateway | `default-internet-gateway` (built-in, referenced in route) | `aws_internet_gateway` (explicit resource, attached to VPC) |
| NAT gateway | `google_compute_router_nat` (attached to Cloud Router) | `aws_nat_gateway` (requires Elastic IP, placed in public subnet) |
| Route tables | Routes on VPC filtered by network tags | `aws_route_table` + `aws_route_table_association` per subnet |
| Public IP on subnet | `access_config` on instance template | `map_public_ip_on_launch = true` on subnet |
| Private subnet API access | `private_ip_google_access = true` | VPC endpoints or NAT GW (no equivalent flag) |
| Subnet AZ | `region` on subnetwork | `availability_zone` on subnet |

#### Common interview questions — AWS VPC

**Q: Why does AWS require an explicit Internet Gateway while GCP does not?**
GCP's `default-internet-gateway` is a built-in routing target that always exists in every VPC — you reference it in a route but never create it. AWS requires you to explicitly create `aws_internet_gateway`, attach it to the VPC, and add a route pointing `0.0.0.0/0` to it. Neither is better — they reflect different cloud design philosophies. AWS gives explicit control; GCP abstracts it away.

**Q: Why does the AWS NAT Gateway need an Elastic IP?**
A NAT Gateway translates private subnet outbound traffic to a stable public IP. That public IP must be static so external services (e.g., IP-whitelisted APIs) can trust it. An Elastic IP is a static public IPv4 address allocated to your account — it stays the same even if the NAT Gateway is recreated. GCP Cloud NAT handles IP allocation internally with `AUTO_ONLY`.

**Q: What is a route table association in AWS and what happens without one?**
A route table association links a subnet to a specific route table, controlling which routes apply to instances in that subnet. Without an explicit association, the subnet uses the VPC's main route table. Explicit associations are best practice — relying on the main route table makes routing implicit and error-prone, especially when you need different routing for public vs private subnets.

---

### 2. Security Group — Single Ingress SG

In AWS, security groups are stateful firewalls attached to ENIs (network interfaces). Unlike GCP firewall rules (which are VPC-wide and tag-based), security groups are attached directly to resources.

```hcl
# ─── Single ingress security group ───────────────────────────────────────────
resource "aws_security_group" "ingress_sg" {
  name        = "${module.label.id}-ingress-sg"
  description = "Single ingress SG — controls all inbound traffic"
  vpc_id      = aws_vpc.main.id

  # HTTP from internet → public load balancer
  ingress {
    description = "HTTP from internet"
    from_port   = 80
    to_port     = 80
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }

  # HTTPS from internet
  ingress {
    description = "HTTPS from internet"
    from_port   = 443
    to_port     = 443
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }

  # SSH from internet (restrict to known CIDRs in production)
  ingress {
    description = "SSH"
    from_port   = 22
    to_port     = 22
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }

  # All traffic within VPC (internal communication)
  ingress {
    description = "All VPC internal traffic"
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = [var.vpc_cidr]
  }

  # Allow all outbound
  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = { Name = "${module.label.id}-ingress-sg" }
}

# ─── Separate SG for private instances (no internet inbound) ─────────────────
resource "aws_security_group" "private_sg" {
  name        = "${module.label.id}-private-sg"
  description = "Private instances — VPC internal traffic only"
  vpc_id      = aws_vpc.main.id

  ingress {
    description = "All VPC internal traffic"
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = [var.vpc_cidr]
  }

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = { Name = "${module.label.id}-private-sg" }
}
```

#### GCP vs AWS Security Group Comparison

| Concept | GCP Firewall Rule | AWS Security Group |
|---|---|---|
| Attachment | VPC-wide, filtered by network tags | Attached to individual ENI/instance |
| Statefulness | Stateful (default) | Always stateful |
| Outbound default | Allow all (unless deny rule added) | Must explicitly allow egress |
| Multiple rules | Separate `google_compute_firewall` resources | Multiple `ingress`/`egress` blocks in one SG |
| Referencing other SGs | Use network tags | Use `source_security_group_id` |
| Direction | `direction = "INGRESS"` or `"EGRESS"` | Separate `ingress {}` and `egress {}` blocks |

#### Common interview questions — AWS Security Groups

**Q: What is the difference between a Security Group and a Network ACL in AWS?**
Security Groups are stateful — return traffic is automatically allowed. NACLs are stateless — you must explicitly allow both inbound and outbound for each connection. Security Groups are attached to instances/ENIs. NACLs are attached to subnets. Security Groups can only allow (no deny rules). NACLs support both allow and deny. Use NACLs as a coarse subnet-level guard and Security Groups for fine-grained instance-level control.

**Q: How do you allow traffic between two EC2 instances using security groups without hardcoding IPs?**
Use security group referencing — set `source_security_group_id` to the ID of the source instance's SG instead of a CIDR block. When instance A's SG is referenced as the source in instance B's SG, only traffic from instances attached to A's SG is allowed. This is equivalent to GCP's `source_tags` on firewall rules.

---

### 3. Null Label Module — AWS

The `cloudposse/null-label` module works identically on AWS. The key difference is AWS supports `default_tags` on the provider, which automatically applies a tag map to every resource — eliminating the need to reference `module.label.tags` on each resource individually.

```hcl
# ─── Null Label ──────────────────────────────────────────────────────────────
module "label" {
  source  = "cloudposse/label/null"
  version = "~> 0.25"

  namespace   = "sap"
  environment = local.env
  name        = var.cluster_name
  stage       = "poc"

  tags = {
    managed_by = "terraform"
    project    = var.project_id
    region     = var.region
    owner      = "devops"
    workspace  = terraform.workspace
  }
}

# ─── Provider — default_tags applies label tags to ALL resources ──────────────
provider "aws" {
  region = var.region

  default_tags {
    tags = module.label.tags   # every aws_* resource gets these tags automatically
  }
}
```

#### Overriding tags on specific resources

```hcl
# Additional tags merged on top of default_tags
resource "aws_instance" "bastion" {
  ami           = data.aws_ami.ubuntu.id
  instance_type = "t3.micro"
  subnet_id     = aws_subnet.subnets["public-subnet"].id

  tags = merge(module.label.tags, {
    role = "bastion"       # resource-specific tag added on top of defaults
    Name = "${module.label.id}-bastion"
  })
}
```

#### GCP vs AWS Null Label Application

| | GCP | AWS |
|---|---|---|
| Provider-level tagging | Not supported | `default_tags` on `provider "aws"` |
| Per-resource tags | `resource_labels = module.label.tags` | `tags = merge(module.label.tags, {...})` or rely on `default_tags` |
| Tag key for cost allocation | `labels` (GCP terminology) | `tags` (AWS terminology) |
| Auto-applied to all resources | No — must add to each resource | Yes — `default_tags` covers everything |

#### Common interview questions — Null Label on AWS

**Q: What is `default_tags` on the AWS provider and how does it differ from adding tags to each resource?**
`default_tags` on the AWS provider applies a tag map to every resource managed by that provider instance — you define it once and all resources inherit it. Without `default_tags`, you must add `tags = module.label.tags` to every resource block. `default_tags` is AWS-specific — GCP has no equivalent, so on GCP you must add `resource_labels` or `labels` to each resource manually.

**Q: If a resource has both `default_tags` and its own `tags` block, which wins?**
Both are merged — the resource-level `tags` block is merged on top of `default_tags`. If the same key appears in both, the resource-level value wins. This lets you set organisation-wide defaults via `default_tags` and override specific keys per resource without losing the defaults.

---

### 4. IAM Profiles — AWS

AWS uses `aws_iam_role` + `aws_iam_instance_profile`. Every role needs a trust policy (who can assume it) and permission policies (what they can do). EC2 instances assume roles via instance profiles; EKS nodes use a separate node role.

#### `terraform/main.tf` — IAM roles

```hcl
# ─── Trust policy documents ───────────────────────────────────────────────────
data "aws_iam_policy_document" "ec2_trust" {
  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["ec2.amazonaws.com"]
    }
  }
}

data "aws_iam_policy_document" "eks_trust" {
  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["eks.amazonaws.com"]
    }
  }
}

data "aws_iam_policy_document" "eks_node_trust" {
  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["ec2.amazonaws.com"]   # EKS nodes are EC2 instances
    }
  }
}

# ─── EC2 Node Role (SSM + ECR read) ──────────────────────────────────────────
resource "aws_iam_role" "ec2_nodes" {
  name               = "${module.label.id}-ec2-role"
  assume_role_policy = data.aws_iam_policy_document.ec2_trust.json
}

resource "aws_iam_role_policy_attachment" "ec2_ssm" {
  role       = aws_iam_role.ec2_nodes.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
}

resource "aws_iam_role_policy_attachment" "ec2_ecr_read" {
  role       = aws_iam_role.ec2_nodes.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonEC2ContainerRegistryReadOnly"
}

# Instance profile — wraps the role so EC2 can assume it
resource "aws_iam_instance_profile" "ec2_nodes" {
  name = "${module.label.id}-ec2-profile"
  role = aws_iam_role.ec2_nodes.name
}

# ─── CI/CD Role (ECR push + ECS deploy) ──────────────────────────────────────
resource "aws_iam_role" "cicd" {
  name               = "${module.label.id}-cicd-role"
  assume_role_policy = data.aws_iam_policy_document.ec2_trust.json
}

resource "aws_iam_policy" "ecr_push" {
  name = "${module.label.id}-ecr-push"
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect = "Allow"
      Action = [
        "ecr:GetAuthorizationToken",
        "ecr:BatchCheckLayerAvailability",
        "ecr:PutImage",
        "ecr:InitiateLayerUpload",
        "ecr:UploadLayerPart",
        "ecr:CompleteLayerUpload"
      ]
      Resource = "*"
    }]
  })
}

resource "aws_iam_role_policy_attachment" "cicd_ecr_push" {
  role       = aws_iam_role.cicd.name
  policy_arn = aws_iam_policy.ecr_push.arn
}

resource "aws_iam_role_policy_attachment" "cicd_ecs_deploy" {
  role       = aws_iam_role.cicd.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonECS_FullAccess"
}

# ─── Terraform Admin Role ─────────────────────────────────────────────────────
resource "aws_iam_role" "terraform" {
  name               = "${module.label.id}-terraform-role"
  assume_role_policy = data.aws_iam_policy_document.ec2_trust.json
}

resource "aws_iam_role_policy_attachment" "terraform_admin" {
  role       = aws_iam_role.terraform.name
  policy_arn = "arn:aws:iam::aws:policy/AdministratorAccess"
}

# ─── EKS Cluster Role ────────────────────────────────────────────────────────
resource "aws_iam_role" "eks_cluster" {
  name               = "${module.label.id}-eks-cluster-role"
  assume_role_policy = data.aws_iam_policy_document.eks_trust.json
}

resource "aws_iam_role_policy_attachment" "eks_cluster_policy" {
  role       = aws_iam_role.eks_cluster.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonEKSClusterPolicy"
}

# ─── EKS Node Role ───────────────────────────────────────────────────────────
resource "aws_iam_role" "eks_nodes" {
  name               = "${module.label.id}-eks-node-role"
  assume_role_policy = data.aws_iam_policy_document.eks_node_trust.json
}

resource "aws_iam_role_policy_attachment" "eks_worker_node" {
  role       = aws_iam_role.eks_nodes.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonEKSWorkerNodePolicy"
}

resource "aws_iam_role_policy_attachment" "eks_ecr_read" {
  role       = aws_iam_role.eks_nodes.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonEC2ContainerRegistryReadOnly"
}

resource "aws_iam_role_policy_attachment" "eks_cni" {
  role       = aws_iam_role.eks_nodes.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonEKS_CNI_Policy"
}

resource "aws_iam_instance_profile" "eks_nodes" {
  name = "${module.label.id}-eks-node-profile"
  role = aws_iam_role.eks_nodes.name
}
```

#### GCP vs AWS IAM Comparison

| Concept | GCP | AWS |
|---|---|---|
| Identity for VM | Service Account | IAM Role + Instance Profile |
| Attach to VM | `service_account.email` on node config | `iam_instance_profile` on EC2 instance |
| Trust relationship | Implicit (SA bound to resource) | Explicit `assume_role_policy` JSON |
| Managed policies | Predefined roles (`roles/logging.logWriter`) | Managed policy ARNs (`arn:aws:iam::aws:policy/...`) |
| Custom permissions | IAM conditions on role bindings | Inline or customer-managed `aws_iam_policy` |
| EKS/GKE node identity | GKE node SA with `artifactregistry.reader` | EKS node role with `AmazonEKSWorkerNodePolicy` |

#### Common interview questions — AWS IAM

**Q: What is the difference between an IAM Role and an Instance Profile?**
An IAM Role is the permission definition — it has a trust policy (who can assume it) and permission policies (what it can do). An Instance Profile is a container that wraps a role so an EC2 instance can assume it. EC2 cannot directly assume an IAM Role — it needs the Instance Profile as an intermediary. When you attach an Instance Profile to an EC2 instance, the instance metadata service (`169.254.169.254`) provides temporary credentials for that role.

**Q: What is a trust policy and why is it required?**
A trust policy defines which principals are allowed to assume the role via `sts:AssumeRole`. Without it, the role exists but nothing can use it. For EC2 instance roles, the principal is `ec2.amazonaws.com`. For EKS nodes, it is also `ec2.amazonaws.com` (nodes are EC2 instances). For cross-account access, the principal is another AWS account ID. This is the AWS equivalent of GCP's Workload Identity binding — it defines who is allowed to impersonate the identity.

**Q: Why do EKS node groups need three separate policy attachments?**
`AmazonEKSWorkerNodePolicy` allows the node to register with the EKS control plane and receive pod scheduling instructions. `AmazonEC2ContainerRegistryReadOnly` allows the node to pull container images from ECR. `AmazonEKS_CNI_Policy` allows the VPC CNI plugin to manage ENIs and assign pod IP addresses from the VPC CIDR. All three are required — missing any one causes node registration failures, image pull errors, or pod networking failures respectively.

---

### 5. Instance Module — AWS EC2

AWS equivalent uses `terraform-aws-modules/ec2-instance/aws`. The key difference from GCP is AMI selection via a data source, key pair for SSH, and `associate_public_ip_address` instead of `access_config`.

#### Data source — latest Ubuntu 22.04 AMI

```hcl
data "aws_ami" "ubuntu" {
  most_recent = true
  owners      = ["099720109477"]   # Canonical's official AWS account ID

  filter {
    name   = "name"
    values = ["ubuntu/images/hvm-ssd/ubuntu-jammy-22.04-amd64-server-*"]
  }

  filter {
    name   = "virtualization-type"
    values = ["hvm"]
  }
}
```

#### Private instance (no public IP)

```hcl
module "private_instance" {
  source  = "terraform-aws-modules/ec2-instance/aws"
  version = "~> 5.0"

  name          = "${module.label.id}-backend"
  ami           = data.aws_ami.ubuntu.id
  instance_type = var.instance_type

  subnet_id                   = aws_subnet.subnets["private-subnet"].id
  associate_public_ip_address = false   # private — no public IP

  vpc_security_group_ids = [aws_security_group.private_sg.id]
  iam_instance_profile   = aws_iam_instance_profile.ec2_nodes.name
  key_name               = aws_key_pair.deployer.key_name

  root_block_device = [{
    volume_size           = 20
    volume_type           = "gp3"
    delete_on_termination = true
    encrypted             = true
  }]

  tags = merge(module.label.tags, { role = "backend" })
}
```

#### Public instance (with public IP)

```hcl
# SSH key pair — reference existing public key
resource "aws_key_pair" "deployer" {
  key_name   = "${module.label.id}-key"
  public_key = file("~/.ssh/aws_key.pub")
}

module "public_instance" {
  source  = "terraform-aws-modules/ec2-instance/aws"
  version = "~> 5.0"

  name          = "${module.label.id}-bastion"
  ami           = data.aws_ami.ubuntu.id
  instance_type = "t3.micro"

  subnet_id                   = aws_subnet.subnets["public-subnet"].id
  associate_public_ip_address = true    # public IP assigned on launch

  vpc_security_group_ids = [aws_security_group.ingress_sg.id]
  iam_instance_profile   = aws_iam_instance_profile.ec2_nodes.name
  key_name               = aws_key_pair.deployer.key_name

  tags = merge(module.label.tags, { role = "bastion" })
}
```

#### GCP vs AWS Instance Comparison

| Setting | GCP | AWS |
|---|---|---|
| OS image | `source_image_family = "ubuntu-2204-lts"` | `ami = data.aws_ami.ubuntu.id` (data source) |
| Public IP | `access_config = [{ nat_ip = "" }]` | `associate_public_ip_address = true` |
| No public IP | `access_config = []` | `associate_public_ip_address = false` |
| SSH key | GCP OS Login or metadata SSH keys | `key_name` referencing `aws_key_pair` |
| IAM identity | `service_account.email` | `iam_instance_profile` |
| Disk type | `pd-standard`, `pd-ssd` | `gp3`, `io2` |
| Machine type | `e2-medium`, `n2-standard-4` | `t3.medium`, `m5.xlarge` |

#### Common interview questions — AWS EC2 Module

**Q: Why use a data source for the AMI instead of hardcoding the AMI ID?**
AMI IDs are region-specific and change with every new Ubuntu release. Hardcoding `ami-0abc123...` ties your code to one region and one point-in-time snapshot. The `aws_ami` data source with `most_recent = true` resolves to the latest stable Ubuntu image at apply time in the target region — the same code works in any region and always uses a patched image without manual updates.

**Q: What is the difference between `associate_public_ip_address` on the instance and `map_public_ip_on_launch` on the subnet?**
`map_public_ip_on_launch` on the subnet sets the default — instances launched without specifying either way inherit the subnet default. `associate_public_ip_address` on the instance overrides the subnet default for that specific instance. Best practice is to set `map_public_ip_on_launch = false` on private subnets and `true` on public subnets, then rely on the subnet default — only override at the instance level when you need an exception.

---

### 6. Dynamic Loops — AWS Subnets and EC2 Instances

The `for_each` patterns from GCP translate directly to AWS with the same syntax — only the resource types change.

#### `terraform/variables.tf`

```hcl
variable "instances" {
  description = "Map of EC2 instances to create"
  type = map(object({
    instance_type = string
    subnet        = string
    public_ip     = bool
    root_vol_gb   = number
    tags          = map(string)
  }))
  default = {
    bastion = {
      instance_type = "t3.micro"
      subnet        = "public-subnet"
      public_ip     = true
      root_vol_gb   = 20
      tags          = { role = "bastion" }
    }
    backend-1 = {
      instance_type = "t3.medium"
      subnet        = "private-subnet"
      public_ip     = false
      root_vol_gb   = 20
      tags          = { role = "backend" }
    }
    db = {
      instance_type = "t3.medium"
      subnet        = "db-subnet"
      public_ip     = false
      root_vol_gb   = 50
      tags          = { role = "database" }
    }
  }
}
```

#### `terraform/main.tf` — dynamic EC2 instances

```hcl
module "instances" {
  for_each = var.instances
  source   = "terraform-aws-modules/ec2-instance/aws"
  version  = "~> 5.0"

  name          = "${module.label.id}-${each.key}"
  ami           = data.aws_ami.ubuntu.id
  instance_type = each.value.instance_type

  subnet_id                   = aws_subnet.subnets[each.value.subnet].id
  associate_public_ip_address = each.value.public_ip

  vpc_security_group_ids = each.value.public_ip ? [
    aws_security_group.ingress_sg.id
  ] : [
    aws_security_group.private_sg.id
  ]

  iam_instance_profile = aws_iam_instance_profile.ec2_nodes.name
  key_name             = aws_key_pair.deployer.key_name

  root_block_device = [{
    volume_size           = each.value.root_vol_gb
    volume_type           = "gp3"
    delete_on_termination = true
    encrypted             = true
  }]

  tags = merge(module.label.tags, each.value.tags)
}
```

#### `terraform/outputs.tf`

```hcl
output "public_ips" {
  value = {
    for name, instance in var.instances :
    name => module.instances[name].public_ip
    if instance.public_ip
  }
}

output "private_ips" {
  value = {
    for name in keys(var.instances) :
    name => module.instances[name].private_ip
  }
}

output "subnet_ids" {
  value = {
    for name, subnet in aws_subnet.subnets :
    name => subnet.id
  }
}
```

#### Common interview questions — AWS dynamic loops

**Q: Can you use `for_each` with both maps and sets in AWS Terraform resources?**
Yes — `for_each` accepts any map or set of strings. For AWS resources, maps are preferred because each resource gets a meaningful key (e.g. `aws_subnet.subnets["private-subnet"]`) instead of a numeric index. The key becomes part of the Terraform state address — changing a key destroys and recreates the resource, so choose stable keys that won't change.

**Q: How do you conditionally assign different security groups to public vs private instances in a loop?**
Use a ternary expression inside the loop: `each.value.public_ip ? [public_sg_id] : [private_sg_id]`. This evaluates per iteration — public instances get the internet-facing SG, private instances get the VPC-only SG, all from a single module block with no code duplication.

---

### 7. Terraform Workspaces — AWS

Identical pattern to GCP — workspace name drives environment naming and variable selection. Only the resource types in the tfvars differ.

#### `terraform/workspaces/dev.tfvars`

```hcl
region       = "us-east-1"
vpc_cidr     = "10.0.0.0/16"
cluster_name = "sample-poc"

subnets = {
  public-subnet = {
    cidr    = "10.0.1.0/24"
    az      = "us-east-1a"
    private = false
  }
  private-subnet = {
    cidr    = "10.0.2.0/24"
    az      = "us-east-1b"
    private = true
  }
  db-subnet = {
    cidr    = "10.0.3.0/24"
    az      = "us-east-1c"
    private = true
  }
}

instances = {
  bastion = {
    instance_type = "t3.micro"
    subnet        = "public-subnet"
    public_ip     = true
    root_vol_gb   = 20
    tags          = { role = "bastion" }
  }
  backend-1 = {
    instance_type = "t3.micro"
    subnet        = "private-subnet"
    public_ip     = false
    root_vol_gb   = 20
    tags          = { role = "backend" }
  }
  db = {
    instance_type = "t3.micro"
    subnet        = "db-subnet"
    public_ip     = false
    root_vol_gb   = 20
    tags          = { role = "database" }
  }
}
```

#### `terraform/workspaces/prod.tfvars`

```hcl
region       = "us-east-1"
vpc_cidr     = "10.2.0.0/16"
cluster_name = "sample-poc"

subnets = {
  public-subnet = {
    cidr    = "10.2.1.0/24"
    az      = "us-east-1a"
    private = false
  }
  private-subnet = {
    cidr    = "10.2.2.0/24"
    az      = "us-east-1b"
    private = true
  }
  db-subnet = {
    cidr    = "10.2.3.0/24"
    az      = "us-east-1c"
    private = true
  }
}

instances = {
  bastion = {
    instance_type = "t3.small"
    subnet        = "public-subnet"
    public_ip     = true
    root_vol_gb   = 20
    tags          = { role = "bastion" }
  }
  backend-1 = {
    instance_type = "t3.medium"
    subnet        = "private-subnet"
    public_ip     = false
    root_vol_gb   = 20
    tags          = { role = "backend" }
  }
  backend-2 = {
    instance_type = "t3.medium"
    subnet        = "private-subnet"
    public_ip     = false
    root_vol_gb   = 20
    tags          = { role = "backend" }
  }
  db = {
    instance_type = "t3.large"
    subnet        = "db-subnet"
    public_ip     = false
    root_vol_gb   = 100
    tags          = { role = "database" }
  }
}
```

#### `terraform/main.tf` — workspace-aware naming

```hcl
locals {
  env = terraform.workspace   # dev | staging | prod
}

module "label" {
  source      = "cloudposse/label/null"
  version     = "~> 0.25"
  namespace   = "sap"
  environment = local.env
  name        = var.cluster_name
  stage       = local.env
  tags = {
    managed_by = "terraform"
    workspace  = terraform.workspace
    region     = var.region
  }
}
```

#### Deploy commands

```bash
cd terraform
terraform init

terraform workspace new dev
terraform workspace new staging
terraform workspace new prod

# Deploy dev
terraform workspace select dev
terraform plan  -var-file="workspaces/dev.tfvars"
terraform apply -var-file="workspaces/dev.tfvars"

# Deploy prod
terraform workspace select prod
terraform plan  -var-file="workspaces/prod.tfvars"
terraform apply -var-file="workspaces/prod.tfvars"
```

#### Environment differences

| Resource | dev | staging | prod |
|---|---|---|---|
| VPC CIDR | `10.0.0.0/16` | `10.1.0.0/16` | `10.2.0.0/16` |
| Backend instance type | `t3.micro` | `t3.small` | `t3.medium` |
| DB instance type | `t3.micro` | `t3.small` | `t3.large` |
| DB disk | 20 GB | 50 GB | 100 GB |
| Backend count | 1 | 1 | 2 |

---

### 8. Ansible — AWS Private Instance Configuration

The Ansible playbooks for private instance configuration, disk management, and repository management are **identical in structure** to the GCP versions. The only differences are:

1. **Inventory** — uses AWS key pair (`~/.ssh/aws_key`) instead of GCP key
2. **Bastion public IP** — from `terraform output public_ips` (bastion instance)
3. **Disk device names** — AWS Nitro instances use NVMe naming (`/dev/nvme1n1`) instead of `/dev/sdb`

#### Updated inventory for AWS

```ini
# ansible/inventory/hosts.ini

[bastion]
<AWS_BASTION_EIP> ansible_user=ubuntu ansible_ssh_private_key_file=~/.ssh/aws_key

[private]
10.0.2.11 ansible_user=ubuntu ansible_ssh_private_key_file=~/.ssh/aws_key
10.0.2.12 ansible_user=ubuntu ansible_ssh_private_key_file=~/.ssh/aws_key
10.0.3.10 ansible_user=ubuntu ansible_ssh_private_key_file=~/.ssh/aws_key

[private:vars]
ansible_ssh_common_args='-o StrictHostKeyChecking=no -o ProxyJump=ubuntu@<AWS_BASTION_EIP>'
ansible_python_interpreter=/usr/bin/python3
```

#### Updated disk variables for AWS NVMe naming

```yaml
# ansible/group_vars/private.yml — AWS version

managed_disks:
  - device: /dev/nvme1n1          # AWS Nitro NVMe — not /dev/sdb
    partition: /dev/nvme1n1p1
    fstype: ext4
    mount_point: /mnt/data
    mount_opts: defaults,noatime
    label: data-disk
    owner: appuser
    group: appuser
    mode: "0755"

  - device: /dev/nvme2n1          # second EBS volume
    partition: /dev/nvme2n1p1
    fstype: xfs
    mount_point: /mnt/logs
    mount_opts: defaults,noatime,nodiratime
    label: logs-disk
    owner: root
    group: root
    mode: "0755"
```

> The `configure-private-instance.yml`, `disk-management.yml`, and `repository-management.yml` playbooks are **unchanged** from Part 14 — they use OS-level modules (`apt`, `parted`, `filesystem`, `mount`, `lineinfile`) that are cloud-agnostic. Only the inventory and variable values differ.

#### GCP vs AWS Ansible Differences

| Concern | GCP | AWS |
|---|---|---|
| SSH key | GCP OS Login or `~/.ssh/gcp_key` | `~/.ssh/aws_key` (EC2 key pair) |
| Bastion public IP | `terraform output ubuntu_public_ip` | `terraform output public_ips["bastion"]` |
| Disk device name | `/dev/sdb`, `/dev/sdc` | `/dev/nvme1n1`, `/dev/nvme2n1` (Nitro) |
| Instance metadata | `169.254.169.254` (same) | `169.254.169.254` (same) |
| Playbook tasks | Same | Same |

#### Common interview questions — AWS Ansible

**Q: Why do AWS EC2 disk device names differ from what you specify in Terraform?**
On AWS Nitro-based instances (all modern instance types — t3, m5, c5, etc.), EBS volumes are exposed as NVMe devices regardless of what device name you specify in the Terraform `ebs_block_device`. The kernel assigns `/dev/nvme0n1` (root), `/dev/nvme1n1` (first additional), `/dev/nvme2n1` (second additional), etc. Always use `lsblk` after launch to discover the actual device names rather than assuming `/dev/sdb`.

**Q: Is the `ProxyJump` pattern for reaching private instances identical on AWS and GCP?**
Yes — `ProxyJump` is an SSH feature, not a cloud feature. The `ansible_ssh_common_args` setting with `-o ProxyJump=user@<bastion-ip>` works identically on both clouds. The only cloud-specific parts are the bastion's public IP (from Terraform output) and the SSH key file (`~/.ssh/aws_key` vs `~/.ssh/gcp_key`). All Ansible tasks that run on the private instance are completely cloud-agnostic.

---

### 9. OpenVPN on AWS

The OpenVPN server provisioning playbook (`provision-openvpn.yml`) is **identical** to the GCP version in Part 12 — OpenVPN and EasyRSA are OS-level software. The AWS-specific differences are only in Terraform: the instance is an EC2 resource, the public IP is an Elastic IP (`aws_eip`), and the firewall is a Security Group.

#### Terraform — OpenVPN EC2 instance with Elastic IP

```hcl
# ─── Security Group for OpenVPN ───────────────────────────────────────────────
resource "aws_security_group" "openvpn" {
  name        = "${module.label.id}-openvpn-sg"
  description = "OpenVPN server — SSH + UDP 1194"
  vpc_id      = aws_vpc.main.id

  ingress {
    description = "SSH for Ansible provisioning"
    from_port   = 22
    to_port     = 22
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }

  ingress {
    description = "OpenVPN UDP"
    from_port   = 1194
    to_port     = 1194
    protocol    = "udp"
    cidr_blocks = ["0.0.0.0/0"]
  }

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = { Name = "${module.label.id}-openvpn-sg" }
}

# ─── OpenVPN EC2 instance ─────────────────────────────────────────────────────
module "openvpn_instance" {
  source  = "terraform-aws-modules/ec2-instance/aws"
  version = "~> 5.0"

  name          = "${module.label.id}-openvpn"
  ami           = data.aws_ami.ubuntu.id
  instance_type = "t3.micro"

  subnet_id                   = aws_subnet.subnets["public-subnet"].id
  associate_public_ip_address = true    # ephemeral public IP — replaced by EIP below

  vpc_security_group_ids = [aws_security_group.openvpn.id]
  iam_instance_profile   = aws_iam_instance_profile.ec2_nodes.name
  key_name               = aws_key_pair.deployer.key_name

  tags = merge(module.label.tags, { role = "openvpn" })
}

# ─── Elastic IP — stable public IP for VPN clients ───────────────────────────
resource "aws_eip" "openvpn" {
  instance = module.openvpn_instance.id
  domain   = "vpc"

  tags = { Name = "${module.label.id}-openvpn-eip" }

  depends_on = [aws_internet_gateway.igw]
}
```

#### Output — EIP for Ansible inventory

```hcl
output "openvpn_public_ip" {
  value       = aws_eip.openvpn.public_ip
  description = "Stable public IP for OpenVPN server — use in Ansible inventory"
}
```

#### Ansible inventory — uses EIP

```ini
[openvpn]
<EIP_FROM_TERRAFORM_OUTPUT> ansible_user=ubuntu ansible_ssh_private_key_file=~/.ssh/aws_key

[openvpn:vars]
ansible_python_interpreter=/usr/bin/python3
vpn_port=1194
vpn_proto=udp
vpn_network=10.8.0.0
vpn_subnet=255.255.255.0
```

#### Run — same as GCP

```bash
# Get EIP from Terraform
terraform output openvpn_public_ip
# e.g. 54.210.45.123

# Update inventory then run
ansible-playbook playbooks/provision-openvpn.yml \
  -i inventory/hosts.ini \
  --limit openvpn
```

#### GCP vs AWS OpenVPN Infrastructure Comparison

| Component | GCP | AWS |
|---|---|---|
| Instance | `google_compute_instance` / instance module | `terraform-aws-modules/ec2-instance/aws` |
| Stable public IP | GCP assigns on instance (can use static `google_compute_address`) | `aws_eip` attached to instance |
| Firewall | `google_compute_firewall` with target tags | `aws_security_group` attached to instance |
| SSH key | GCP OS Login / metadata key | EC2 `aws_key_pair` |
| Provision playbook | `provision-openvpn.yml` (identical) | `provision-openvpn.yml` (identical) |

#### Common interview questions — AWS OpenVPN

**Q: Why use an Elastic IP for the OpenVPN server instead of the instance's auto-assigned public IP?**
An EC2 instance's auto-assigned public IP changes every time the instance is stopped and started. VPN clients connect to a specific IP address hardcoded in their `.ovpn` profile — if the IP changes, every client profile breaks. An Elastic IP is a static public address allocated to your account that persists independently of the instance lifecycle. Stopping, restarting, or even replacing the instance does not change the EIP.

**Q: What happens to the Elastic IP if the OpenVPN instance is terminated?**
The EIP is disassociated from the terminated instance and returns to your account as an unattached EIP. AWS charges for unattached EIPs (to discourage IP hoarding). To reattach it, run `terraform apply` after recreating the instance — Terraform's `aws_eip` resource with `instance = ...` will re-associate it. The EIP address itself does not change.

---

### 10. OpenVPN User Management — AWS

The OpenVPN user management playbooks (`openvpn-add-user.yml`, `openvpn-revoke-user.yml`, `openvpn-configure-auth.yml`) from Part 13 are **completely identical** on AWS.

**Why:** EasyRSA, OpenVPN's PKI, PAM authentication, and the CRL mechanism are all OS-level software running inside the Ubuntu instance. They have no dependency on the cloud provider. The playbooks connect to the instance via SSH (using the EIP) and configure software on the OS — the cloud provider is irrelevant at that point.

The only change needed is the inventory entry — replace the GCP public IP with the AWS Elastic IP:

```ini
# GCP inventory
[openvpn]
34.70.123.45 ansible_user=ubuntu ansible_ssh_private_key_file=~/.ssh/gcp_key

# AWS inventory — only the IP and key file change
[openvpn]
54.210.45.123 ansible_user=ubuntu ansible_ssh_private_key_file=~/.ssh/aws_key
```

Everything else — `openvpn-add-user.yml`, `openvpn-revoke-user.yml`, `openvpn-configure-auth.yml` — runs unchanged.

#### Common interview questions — cloud-agnostic Ansible

**Q: Which parts of your Ansible playbooks are cloud-specific and which are cloud-agnostic?**
Cloud-specific parts: the inventory (IP addresses and SSH key paths), and any tasks that call cloud APIs (`gcloud`, `aws`, GCP metadata server). Cloud-agnostic parts: everything that uses OS-level modules — `apt`, `user`, `file`, `copy`, `template`, `systemd`, `mount`, `parted`, `lineinfile`, `blockinfile`. The OpenVPN, disk management, and repository management playbooks are entirely cloud-agnostic — only the inventory changes between GCP and AWS.

**Q: How would you structure Ansible to manage both GCP and AWS instances from the same playbook?**
Use separate inventory files (`inventory/gcp/hosts.ini` and `inventory/aws/hosts.ini`) or dynamic inventory scripts that query the cloud provider's API. The playbooks themselves stay unchanged — pass the inventory file at runtime with `-i inventory/aws/hosts.ini`. Cloud-specific variables (like disk device names) go in `group_vars` files that are inventory-specific. The playbook logic stays identical.

---

### AWS Full Infrastructure Stack — Deployment Order

```
1.  module.label               → names + tags (no cloud resource)
2.  aws_vpc.main               → VPC
3.  aws_internet_gateway.igw   → internet gateway (attached to VPC)
4.  aws_subnet.subnets         → public + private + db subnets (for_each)
5.  aws_eip.nat                → Elastic IPs for NAT gateways (for_each, public only)
6.  aws_nat_gateway.nat        → NAT gateways in public subnets (for_each)
7.  aws_route_table.public     → public route table (0.0.0.0/0 → IGW)
8.  aws_route_table.private    → private route tables (0.0.0.0/0 → NAT)
9.  aws_route_table_association → link subnets to route tables (for_each)
10. aws_security_group.*       → ingress SG + private SG
11. aws_iam_role.*             → EC2, CI/CD, Terraform, EKS roles (parallel)
12. aws_iam_instance_profile.* → instance profiles wrapping EC2/EKS roles
13. data.aws_ami.ubuntu        → resolve latest Ubuntu AMI (read-only)
14. aws_key_pair.deployer      → SSH key pair
15. module.instances           → EC2 instances (for_each)
16. aws_eip.openvpn            → Elastic IP for VPN server
```

---

### GCP vs AWS — Full Side-by-Side Reference

| Concept | GCP Resource | AWS Resource |
|---|---|---|
| Virtual network | `google_compute_network` | `aws_vpc` |
| Internet gateway | Built-in (`default-internet-gateway`) | `aws_internet_gateway` |
| NAT gateway | `google_compute_router_nat` | `aws_nat_gateway` + `aws_eip` |
| Subnet | `google_compute_subnetwork` | `aws_subnet` |
| Route | `google_compute_route` | `aws_route` inside `aws_route_table` |
| Route table | Implicit (routes filtered by tag) | `aws_route_table` + `aws_route_table_association` |
| Firewall | `google_compute_firewall` (VPC-wide, tag-based) | `aws_security_group` (instance-attached) |
| VM identity | `google_service_account` | `aws_iam_role` + `aws_iam_instance_profile` |
| VM image | `source_image_family` (string) | `data.aws_ami` (data source) |
| Static public IP | `google_compute_address` | `aws_eip` |
| Public IP on VM | `access_config = [{nat_ip=""}]` | `associate_public_ip_address = true` |
| SSH key | GCP OS Login / metadata | `aws_key_pair` |
| Container registry | Artifact Registry | ECR |
| Kubernetes | GKE | EKS |
| Tag defaults | Per-resource `resource_labels` | Provider-level `default_tags` |
| Null label | `cloudposse/label/null` (identical) | `cloudposse/label/null` (identical) |
| Workspaces | `terraform workspace` (identical) | `terraform workspace` (identical) |
| Ansible playbooks | OS-level tasks (cloud-agnostic) | OS-level tasks (cloud-agnostic) |

---

## Part N — Enterprise Networking: Public and Private Subnets

### What a subnet actually is

A subnet is a range of IP addresses within your VPC. Every resource (EC2 node, RDS instance, pod) gets an IP from the subnet it lives in. The subnet itself does not make a resource public or private — **the route table attached to it does**.

### The three-tier model in this enterprise setup

```
VPC  10.0.0.0/16
│
├── Public subnets      10.0.0.0/24, 10.0.1.0/24, 10.0.2.0/24     (one per AZ)
├── Private subnets     10.0.10.0/22, 10.0.14.0/22, 10.0.18.0/22  (one per AZ)
└── Database subnets    10.0.40.0/24, 10.0.41.0/24, 10.0.42.0/24  (one per AZ)
```

### What makes a subnet public vs private — the route table

```
Public subnet route table:
  Destination     Target
  10.0.0.0/16    local                ← VPC-internal stays local
  0.0.0.0/0      igw-xxxxxxxx         ← everything else → Internet Gateway
                                         ↑ THIS is what makes it public

Private subnet route table:
  Destination     Target
  10.0.0.0/16    local
  0.0.0.0/0      nat-xxxxxxxx         ← outbound goes through NAT (no inbound)
                                         ↑ THIS is what makes it private

Database subnet route table:
  Destination     Target
  10.0.0.0/16    local                ← no default route at all — fully isolated
```

### What lives in each tier

| Tier | Resources | Reachable from internet |
|---|---|---|
| Public | NAT Gateway, NLB (ingress-nginx), Elastic IPs | Yes (inbound + outbound) |
| Private | EKS worker nodes, application pods | No (outbound via NAT only) |
| Database | RDS PostgreSQL | No (VPC-internal only) |

### NAT Gateway — dev vs prod

```hcl
# layers/01-networking/aws/main.tf:47
single_nat_gateway = var.environment != "prod"
```

| | dev / staging | prod |
|---|---|---|
| NAT Gateways | 1 total | 1 per AZ (3 total) |
| All private subnets route to | Same NAT | Each AZ's own NAT |
| Cost | ~$32/month | ~$96/month |
| Failure impact | All private traffic down if NAT fails | Only one AZ affected |

### EKS subnet tags — why they matter

```hcl
private_subnet_tags = {
  "kubernetes.io/role/internal-elb"              = "1"
  "kubernetes.io/cluster/enterprise-dev-eks"     = "shared"
}
public_subnet_tags = {
  "kubernetes.io/role/elb"                       = "1"
  "kubernetes.io/cluster/enterprise-dev-eks"     = "shared"
}
```

The AWS Load Balancer Controller reads these tags to decide where to place load balancers:
- `kubernetes.io/role/elb = 1` → public subnets receive internet-facing NLBs
- `kubernetes.io/role/internal-elb = 1` → private subnets receive internal NLBs

Without these tags, ingress resources stay in `Pending` state indefinitely.

### Common interview questions — subnets

**Q: What is the difference between a public and private subnet?**
The difference is the route table. A public subnet has a route `0.0.0.0/0 → Internet Gateway` — resources can receive inbound traffic from the internet. A private subnet routes `0.0.0.0/0 → NAT Gateway` — resources can initiate outbound connections but cannot be reached from the internet directly.

**Q: Why put EKS nodes in a private subnet?**
Nodes should not be publicly reachable. They only need outbound internet access (to pull images, call AWS APIs) which the NAT Gateway provides. Putting them in a private subnet eliminates the attack surface — the only inbound path is through the load balancer in the public subnet.

**Q: Why does the database subnet have no NAT route?**
RDS never needs to initiate connections to the internet. Giving it no default route means even if an attacker compromised the database, it cannot exfiltrate data outbound. It is only reachable from within the VPC, enforced at the routing level not just the security group level.

**Q: What is a NAT Gateway and why is it in the public subnet?**
A NAT Gateway translates private IP addresses to its own public Elastic IP when forwarding outbound traffic. It must live in the public subnet because it needs a route to the Internet Gateway to forward that traffic. Private subnet resources get outbound internet access through it without being directly reachable themselves.

**Q: What is the difference between a Security Group and a subnet route table?**
They operate at different layers. A route table controls whether traffic can reach a subnet at all — it is network-level routing. A security group is a stateful firewall on each resource — it controls which ports and sources are allowed even after traffic arrives at the subnet. In this setup, the database subnet has no route to the internet (routing level) AND the RDS security group only allows port 5432 from the EKS node security group (instance level) — defense in depth.

**Q: Why three availability zones?**
AWS AZs are physically separate data centers. Spreading subnets across three AZs means if one AZ fails, the other two keep running. EKS manages this automatically — if a node in one AZ goes down, pods are rescheduled in the surviving AZs.

---

## Part N+1 — Identity Layers

### Where identity lives across the layer stack

Identity is not a single layer — it is split across layers 00, 02, 03, and 04 because each layer owns identity at its own level:

```
Layer 00 — Foundation     Who can touch infrastructure (humans + CI/CD)
Layer 02 — Security       Who can touch cloud resources from a pod
Layer 03 — Compute        OIDC issuer URL that connects 02 and 04
Layer 04 — Workloads      Kubernetes ServiceAccount that uses the IAM role
```

### The full pod-to-cloud identity chain

#### AWS (IRSA — IAM Roles for Service Accounts)

```
Pod runs with KSA "backend" in namespace "backend"
        │
        │  AWS SDK calls STS using projected service account token
        ▼
STS validates OIDC token against provider created in Layer 02
  Subject must match: system:serviceaccount:backend:backend
        │
        │  Layer 02 created IAM role trust policy with this condition
        ▼
Pod receives temporary AWS credentials for backend-role
        │  valid ~1 hour, auto-rotated — no static credentials
        ▼
Pod connects to RDS / reads Secrets Manager
```

#### GCP (Workload Identity)

```
Pod runs with KSA "backend" in namespace "backend"
        │
        │  GKE metadata server intercepts token request
        ▼
GKE checks annotation on KSA:
  iam.gke.io/gcp-service-account = ent-backend-sa@project.iam.gserviceaccount.com
        │
        │  Layer 02 created IAM binding:
        │  ent-backend-sa → roles/iam.workloadIdentityUser
        │  for member: project.svc.id.goog[backend/backend]
        ▼
Pod receives GCP access token for ent-backend-sa
        │
        ▼
Pod connects to Cloud SQL / reads Secret Manager secrets
```

### Why identity is split across layers

| Concern | Layer | Reason |
|---|---|---|
| Account password policy, CloudTrail | 00 | Must exist before any resource is created |
| IAM roles, KMS policies, OIDC provider | 02 | Owns all IAM; compute reads from here, never writes back |
| Cluster OIDC URL | 03 | Only exists after the cluster is created |
| Kubernetes ServiceAccount annotation | 04 | Kubernetes object — needs the cluster to exist |

### Common interview questions — identity

**Q: What is IRSA?**
IAM Roles for Service Accounts. It lets a Kubernetes pod assume an AWS IAM role without any credentials in the pod. The EKS control plane issues a signed OIDC token for the pod's Kubernetes ServiceAccount. The AWS SDK exchanges that token with STS for temporary credentials. The IAM role trust policy restricts which namespace and service account name can assume it.

**Q: What is Workload Identity on GKE?**
The GCP equivalent of IRSA. A Kubernetes ServiceAccount is annotated with a GCP service account email. When a pod calls the GCP metadata server for a token, GKE checks the annotation and returns a GCP access token for that service account — no key file needed.

**Q: Why is there a chicken-and-egg problem between Layer 02 and Layer 03 on AWS?**
The OIDC provider in Layer 02 needs the EKS cluster's OIDC issuer URL as input, but the cluster does not exist until Layer 03 is applied. The solution is to apply Layer 02 twice: once with a placeholder URL to create the KMS keys and other resources, then again after Layer 03 outputs the real OIDC URL.

**Q: What is the GitHub Actions OIDC provider in Layer 00?**
GitHub Actions can issue short-lived OIDC tokens containing claims about the repository and branch. Layer 00 creates an AWS IAM OIDC provider that trusts GitHub's token endpoint. A CI/CD IAM role trusts that provider with a condition scoped to your org and repo. The pipeline assumes that role with `aws-actions/configure-aws-credentials` — no `AWS_SECRET_ACCESS_KEY` stored anywhere.

**Q: What is the principle of least privilege and how is it applied here?**
Each IAM role has only the permissions it needs. The backend role gets `AmazonRDSDataFullAccess` — not `AdministratorAccess`. The CI/CD role gets `AmazonEKSClusterPolicy` and ECR write — not broad IAM permissions. The trust policy on each role scopes it to exactly one Kubernetes service account in one namespace — another pod in a different namespace cannot assume it.

---

## Part N+2 — ArgoCD and GitOps

### Where ArgoCD fits

ArgoCD is installed by Terraform in Layer 04 (Workloads) and then configured by Ansible's `bootstrap-cluster.yml`. It acts as the continuous delivery engine after Terraform finishes building the platform.

```
Terraform builds the platform       ArgoCD runs on that platform
─────────────────────────────       ────────────────────────────
Cluster, VPC, DB, IAM               Application Deployments, Services
Runs once per infra change           Runs continuously, watches Git
Triggered by engineers               Triggered by Git commits
State stored in S3 / GCS             Desired state IS the Git repo
```

### The end-to-end GitOps flow

```
Developer pushes code
        │
        ▼
GitHub Actions CI
  builds Docker image
  pushes to ECR / Artifact Registry
  updates image tag in GitOps repo
        │
        ▼
ArgoCD detects Git diff (polls every 3 min or via webhook)
        │
        ▼
ArgoCD syncs the Deployment to the cluster
        │
        ▼
Kubernetes rolling-updates the pods (zero downtime)
        │
        ▼
Prometheus scrapes metrics → Grafana shows the deploy
```

### prod vs non-prod sync behaviour

| | dev / staging | prod |
|---|---|---|
| Sync policy | `automated` — applies on every commit | `none` — human must approve sync |
| Auto-prune | yes — deleted manifests removed | no — prevents accidental deletion |
| Self-heal | yes — reverts manual kubectl changes | no — allows emergency hotfixes |

This is encoded in `group_vars/dev/main.yml` → `argocd_sync_policy: automated` and `group_vars/prod/main.yml` → `argocd_sync_policy: none`.

### Common interview questions — ArgoCD

**Q: What is GitOps?**
GitOps is the practice of using a Git repository as the single source of truth for the desired state of a system. All changes go through Git (pull request, review, merge). The GitOps operator (ArgoCD) continuously reconciles the live cluster state to match Git — if someone runs `kubectl` manually, ArgoCD reverts it.

**Q: Why not just run kubectl apply from the CI pipeline directly?**
Running kubectl from CI requires storing kubeconfig credentials in GitHub Secrets, creates no audit trail, and means the cluster state can diverge from Git if the pipeline fails halfway. With ArgoCD, Git is the record of truth — every deploy is a Git commit that is reviewed, traceable, and reversible with `git revert`.

**Q: What is the difference between ArgoCD sync policies?**
`automated` means ArgoCD applies changes immediately when it detects a diff — suitable for dev/staging where fast iteration matters. `none` means ArgoCD shows the diff but waits for a human to click Sync — required in prod to prevent unreviewed changes from going live automatically.

**Q: How does ArgoCD handle a failed deployment?**
ArgoCD marks the application `Degraded`. With `self-heal` disabled (prod), it does not retry — the failed state is visible in the UI and can be investigated. With `self-heal` enabled, ArgoCD continuously re-applies until the cluster matches Git. A rollback is done by reverting the Git commit — ArgoCD then syncs the previous image tag.

