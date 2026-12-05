# Infrastructure Implementation — Interview Preparation

This document explains how Terraform and Kubernetes are implemented in this project, covering the design decisions, what each piece does, and how to answer interview questions about it.

---

## Project Overview

A full-stack app (Python FastAPI + React) deployed on Google Kubernetes Engine (GKE) with:
- **Terraform** — provisions the GKE cluster on GCP
- **Kubernetes** — runs the app as containers inside the cluster
- **ArgoCD** — GitOps controller that auto-deploys on every git push
- **Artifact Registry** — stores Docker images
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
┌─────────────────────────────────────────────────────────────┐
│  GCP Project: project-2ebacf4c-df2d-4e62-b11               │
│                                                             │
│  ┌─────────────────── GKE Cluster ─────────────────────┐   │
│  │  sample-poc-cluster  (us-central1-a)                 │   │
│  │                                                       │   │
│  │  Node 1 (e2-medium)   Node 2 (e2-medium)   Node 3    │   │
│  │  ┌──────────────┐     ┌──────────────┐              │   │
│  │  │ backend pod  │     │ backend pod  │              │   │
│  │  │ FastAPI:8000 │     │ FastAPI:8000 │              │   │
│  │  └──────────────┘     └──────────────┘              │   │
│  │  ┌──────────────┐     ┌──────────────┐              │   │
│  │  │frontend pod  │     │frontend pod  │              │   │
│  │  │  nginx:80    │     │  nginx:80    │              │   │
│  │  └──────────────┘     └──────────────┘              │   │
│  │  ┌────────────┐  ┌──────────────────┐               │   │
│  │  │ argocd     │  │  ingress-nginx   │               │   │
│  │  │  pods      │  │  controller pod  │               │   │
│  │  └────────────┘  └──────────────────┘               │   │
│  └───────────────────────────────────────────────────────┘   │
│                              │                               │
│  Artifact Registry           │  GCP LoadBalancer            │
│  (Docker images)             │  35.188.133.180              │
└─────────────────────────────────────────────────────────────┘
              ▲                              ▲
              │ docker push                  │ HTTP
              │                             │
         Your machine               Browser / API client
              │
         git push
              │
              ▼
   github.com/vignesh-cybertek/devops
              │
              │ ArgoCD polls
              ▼
         ArgoCD syncs k8s/ → cluster
```

---

## Terraform vs Kubernetes — Responsibility Split

| Layer | Tool | What it manages |
|---|---|---|
| Infrastructure | Terraform | GKE cluster, node pool, GCP resources |
| Container runtime | Kubernetes | Pods, services, ingress, deployments |
| Deployment automation | ArgoCD | Keeps cluster in sync with Git |
| Image storage | Artifact Registry | Docker images |
| Image builds | Docker / Cloud Build | Compiles code into container images |

Terraform creates the **platform**. Kubernetes runs the **app**. ArgoCD connects **Git to the cluster**.
