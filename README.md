# Kubernetes Sample App

A simple full-stack app (Python FastAPI + React) deployed on GKE with ArgoCD GitOps.

## Overview

The app manages a list of items:
- **Backend** – FastAPI (Python 3.11) REST API backed by SQLite
- **Frontend** – React + Vite served via nginx
- **Kubernetes** – GKE cluster (3 × e2-medium nodes), nginx Ingress, ArgoCD for GitOps CD

## Live URLs (GKE)

| URL | What it serves |
|---|---|
| `http://35.188.133.180/` | React frontend |
| `http://35.188.133.180/api/health` | Backend health check |
| `http://35.188.133.180/api/items` | Items REST API |

> Pods must be `Running` for these to respond. If you see 503, check `kubectl get pods` — images may need to be built and pushed (see DEPLOYMENT.md Step 3).

## API Endpoints

| Method | Path | Description |
|---|---|---|
| `GET` | `/api/health` | Health check — returns `{"status":"ok"}` |
| `GET` | `/api/items` | List all items |
| `POST` | `/api/items` | Create item `{"name": "...", "description": "..."}` |
| `DELETE` | `/api/items/{id}` | Delete item by ID |

---

## 1. Local Development (without Docker)

A `dev.sh` script handles venv creation and process management.

### One-time setup

```bash
./dev.sh setup
```

This creates `backend/.venv`, installs Python dependencies into it, and runs `npm install` for the frontend.

### Run both services

```bash
./dev.sh all
```

Or start them separately in two terminals:

```bash
# Terminal 1 – backend (http://localhost:8000, docs at /docs)
./dev.sh backend

# Terminal 2 – frontend (http://localhost:5173)
./dev.sh frontend
```

The venv lives entirely inside `backend/.venv` — nothing is installed globally. The frontend proxies `/api` calls to `localhost:8000`.

### Manual venv (if you prefer)

```bash
cd backend
python3 -m venv .venv
source .venv/bin/activate        # Windows: .venv\Scripts\activate
pip install -r requirements.txt
uvicorn main:app --reload --port 8000
```

---

## 2. Docker Compose (easiest way to test containers locally)

```bash
# From the project root
docker-compose up --build
```

| Service  | URL                        |
|----------|----------------------------|
| Frontend | http://localhost:5173       |
| Backend  | http://localhost:8000/docs  |

Stop with `Ctrl+C`, then `docker-compose down` to remove containers.

---

## 3. Kubernetes with Minikube

### Prerequisites

- [Minikube](https://minikube.sigs.k8s.io/docs/start/)
- [kubectl](https://kubernetes.io/docs/tasks/tools/)
- Docker

### Step-by-step

```bash
# 1. Start minikube
minikube start

# 2. Point your shell's Docker CLI at minikube's Docker daemon
#    (images built here are visible inside the cluster)
eval $(minikube docker-env)

# 3. Build images inside minikube
docker build -t sample-poc-backend:latest ./backend
docker build -t sample-poc-frontend:latest ./frontend

# 4. Deploy everything
kubectl apply -f k8s/

# 5. Verify pods are running
kubectl get pods

# 6. Get the frontend URL
minikube service frontend-service --url
```

Open the URL printed by step 6 in your browser.

### Enabling the Ingress addon (optional)

```bash
minikube addons enable ingress
kubectl apply -f k8s/ingress.yaml
# Access via minikube IP:
minikube ip   # e.g. 192.168.49.2 → open http://192.168.49.2
```

---

## 4. Useful kubectl Commands

```bash
# List all pods
kubectl get pods

# List all services
kubectl get services

# Describe a pod (replace <pod-name> with actual name from get pods)
kubectl describe pod <pod-name>

# Stream logs from a pod
kubectl logs -f <pod-name>

# Scale the backend to 3 replicas
kubectl scale deployment backend-deployment --replicas=3

# Scale back down
kubectl scale deployment backend-deployment --replicas=2

# View the rollout status
kubectl rollout status deployment/backend-deployment

# Delete all resources created from the k8s/ folder
kubectl delete -f k8s/
```

---

## Project Structure

```
sample_poc/
├── backend/
│   ├── main.py              # FastAPI app — all API routes and SQLite logic
│   ├── requirements.txt
│   └── Dockerfile
├── frontend/
│   ├── src/
│   │   ├── App.jsx          # Main React component — calls /api/* endpoints
│   │   ├── App.css
│   │   └── main.jsx
│   ├── index.html
│   ├── package.json
│   ├── vite.config.js       # Dev proxy: /api → localhost:8000
│   ├── nginx.conf           # Production nginx config inside the container
│   └── Dockerfile           # Multi-stage build (node build → nginx serve)
├── k8s/
│   ├── backend-deployment.yaml   # 2 replicas, port 8000, GCR image
│   ├── backend-service.yaml      # ClusterIP :8000
│   ├── frontend-deployment.yaml  # 2 replicas, port 80, GCR image
│   ├── frontend-service.yaml     # NodePort :30080
│   └── ingress.yaml              # nginx ingress — /api/* → backend, /* → frontend
├── terraform/               # GKE cluster provisioning (HCP Terraform)
├── docker-compose.yml
├── dev.sh                   # Local dev helper script
├── README.md
└── DEPLOYMENT.md            # Full step-by-step deployment guide
```

## Key Kubernetes Concepts in This App

| Concept | File(s) | What it does |
|---|---|---|
| **Deployment** | `backend-deployment.yaml`, `frontend-deployment.yaml` | Manages replica sets; rolling updates; self-healing |
| **ClusterIP** | `backend-service.yaml` | Internal DNS name `backend-service` used by nginx ingress |
| **NodePort** | `frontend-service.yaml` | Exposes frontend on node port 30080 |
| **Ingress** | `ingress.yaml` | Single entry point; routes `/api/*` → backend, `/*` → frontend |
| **imagePullPolicy: Always** | Both deployments | Always pull latest image from GCR on pod start |

## GKE Infrastructure

| Resource | Value |
|---|---|
| Cluster | `sample-poc-cluster` |
| Zone | `us-central1-a` |
| Nodes | 3 × `e2-medium` |
| Registry | `us-central1-docker.pkg.dev/project-2ebacf4c-df2d-4e62-b11/sample-poc` |
| External IP | `35.188.133.180` |
| GitOps | ArgoCD (watches `k8s/` folder) |

## Fixing ImagePullBackOff

If pods show `ImagePullBackOff`, either images haven't been pushed to GCR or the node service account lacks pull permissions.

**Push images (must use `--platform linux/amd64` for GKE AMD64 nodes):**
```bash
docker buildx build --platform linux/amd64 --push \
  -t us-central1-docker.pkg.dev/project-2ebacf4c-df2d-4e62-b11/sample-poc/backend:latest ./backend
docker buildx build --platform linux/amd64 --push \
  -t us-central1-docker.pkg.dev/project-2ebacf4c-df2d-4e62-b11/sample-poc/frontend:latest ./frontend
```

**Grant GKE nodes pull access (run once):**
```bash
gcloud projects add-iam-policy-binding project-2ebacf4c-df2d-4e62-b11 \
  --member="serviceAccount:346069403420-compute@developer.gserviceaccount.com" \
  --role="roles/artifactregistry.reader"
```

**Restart pods:**
```bash
kubectl rollout restart deployment/backend-deployment deployment/frontend-deployment
```

> See DEPLOYMENT.md for the full guide.
