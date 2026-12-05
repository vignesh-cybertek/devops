# Security Practices — Sample POC

This document covers every security control implemented across the infrastructure, Kubernetes, CI/CD pipeline, and application layers — along with known gaps and how to fix them for production.

---

## Security Posture at a Glance

| Layer | Control | Status |
|---|---|---|
| GCP authentication | Workload Identity Federation — keyless, no SA keys | Implemented |
| IAM | Least privilege — CI/CD SA has only `artifactregistry.writer` | Implemented |
| Secrets management | Kubernetes Secret — credentials never hardcoded in YAML | Implemented |
| Config separation | ConfigMap for non-sensitive config, Secret for credentials | Implemented |
| Network isolation | NetworkPolicy — only backend pods can reach postgres | Implemented |
| Resource protection | CPU/memory limits on all pods — prevents DoS within cluster | Implemented |
| Git hygiene | `.gitignore` — tfstate, tfvars, keys, credentials excluded | Implemented |
| Terraform state | Remote encrypted state in HCP Terraform — never stored locally | Implemented |
| Node security | Auto-repair + auto-upgrade — OS CVEs patched automatically | Implemented |
| Pipeline permissions | Minimal `GITHUB_TOKEN` scopes per job | Implemented |
| WIF trust boundary | Attribute condition — only this repo can authenticate | Implemented |
| API security | CORS `allow_origins: ["*"]` — open to any origin | Gap — POC only |
| Transport security | No TLS / HTTPS on ingress | Gap — POC only |
| Secret encryption at rest | Kubernetes Secret is base64 only, not encrypted | Gap — POC only |
| Container security | No `securityContext` — containers may run as root | Gap — POC only |
| Cluster deletion | `deletion_protection = false` | Gap — POC only |

---

## Layer 1 — GCP Identity and Access Management

### 1.1 Keyless authentication — Workload Identity Federation

**Problem being solved:** The GCP org policy `constraints/iam.disableServiceAccountKeyCreation` blocks creation of service account key files. Even without that policy, SA keys are long-lived JSON credentials — a leaked key grants permanent access until manually discovered and rotated.

**Solution:** Workload Identity Federation (WIF) — GitHub Actions authenticates using a short-lived OIDC token issued by GitHub, which GCP exchanges for a temporary access token (~1 hour lifetime). No key file is ever created, stored, or transmitted.

**How it works:**

```
GitHub Actions job starts
        │
        │  GitHub issues OIDC token (JWT):
        │  {
        │    "iss": "https://token.actions.githubusercontent.com",
        │    "repository": "vignesh-cybertek/devops",
        │    "ref": "refs/heads/main"
        │  }
        ▼
GCP Security Token Service (STS)
        │  fetches JWKS from GitHub to verify token signature
        │  evaluates attribute condition:
        │    assertion.repository == 'vignesh-cybertek/devops'  ✓
        ▼
GCP issues short-lived access token for github-actions-cicd SA
        │  valid: ~1 hour
        │  scope: artifactregistry.writer only
        ▼
GitHub Actions pushes Docker image to Artifact Registry
```

**Configuration:**

| Component | Value |
|---|---|
| WIF Pool | `terraform-pool` (shared with Terraform Cloud) |
| WIF Provider | `projects/346069403420/locations/global/workloadIdentityPools/terraform-pool/providers/github-actions` |
| Issuer | `https://token.actions.githubusercontent.com` |
| Attribute condition | `assertion.repository == 'vignesh-cybertek/devops'` |
| Service Account | `github-actions-cicd@project-2ebacf4c-df2d-4e62-b11.iam.gserviceaccount.com` |

**Why reuse `terraform-pool` instead of creating a new one:**
A second provider (`github-actions`) was added to the existing `terraform-pool` rather than creating a new pool. Each provider has its own attribute condition and is independently isolated — the GitHub provider cannot cross-authenticate using Terraform's condition, and vice versa. This avoids creating an additional GCP resource while maintaining full isolation.

---

### 1.2 Principle of least privilege — service account permissions

**Problem being solved:** Overly permissive service accounts mean that if one system is compromised, an attacker has access to everything that service account can do.

**Solution:** The `github-actions-cicd` service account has exactly one IAM role:

```
roles/artifactregistry.writer
```

It cannot:
- Read or modify the GKE cluster
- Access Kubernetes secrets or config
- Read or write to Cloud Storage
- Modify IAM policies
- Create or delete any GCP resource

**Blast radius if the pipeline is compromised:** An attacker can push malicious Docker images to Artifact Registry. They cannot access the database, modify infrastructure, or escalate privileges to other GCP services.

---

### 1.3 GKE node service account — Artifact Registry pull

**Problem being solved:** GKE nodes need to pull Docker images from Artifact Registry to run pods.

**Solution:** The default Compute Engine service account (`346069403420-compute@developer.gserviceaccount.com`) is granted `roles/artifactregistry.reader` — read-only pull access.

```bash
gcloud projects add-iam-policy-binding project-2ebacf4c-df2d-4e62-b11 \
  --member="serviceAccount:346069403420-compute@developer.gserviceaccount.com" \
  --role="roles/artifactregistry.reader"
```

Nodes can pull images but cannot push, delete, or modify the registry.

---

## Layer 2 — Kubernetes Security

### 2.1 Secrets vs ConfigMap — credential separation

**Problem being solved:** Hardcoding database credentials in Deployment YAML means they are committed to Git, visible in `kubectl describe`, and cannot be rotated independently of the deployment.

**Solution:** Credentials go in a Kubernetes Secret; non-sensitive config goes in a ConfigMap.

```yaml
# postgres-secret.yaml — credentials (base64-encoded in etcd)
kind: Secret
stringData:
  POSTGRES_DB: itemsdb
  POSTGRES_USER: itemsuser
  POSTGRES_PASSWORD: itemspass

# configmap.yaml — non-sensitive config
kind: ConfigMap
data:
  DB_HOST: postgres-service
  DB_PORT: "5432"
```

Pods reference them by key — the value is never written into the Deployment YAML:

```yaml
env:
  - name: DB_PASS
    valueFrom:
      secretKeyRef:          # pulled from Secret at runtime
        name: postgres-secret
        key: POSTGRES_PASSWORD
  - name: DB_HOST
    valueFrom:
      configMapKeyRef:       # pulled from ConfigMap at runtime
        name: app-config
        key: DB_HOST
```

**What this prevents:** `kubectl describe deployment backend-deployment` shows the env var names but not the values. The credentials are not in Git history.

---

### 2.2 Network isolation — NetworkPolicy

**Problem being solved:** By default, Kubernetes allows all pods in a namespace to communicate with each other. A compromised frontend pod could directly connect to the postgres port and run arbitrary SQL.

**Solution:** A NetworkPolicy that restricts ingress to the postgres pod:

```yaml
# network-policy.yaml
kind: NetworkPolicy
spec:
  podSelector:
    matchLabels:
      app: postgres          # applies to: postgres pod
  policyTypes:
    - Ingress
  ingress:
    - from:
        - podSelector:
            matchLabels:
              app: backend   # allowed source: backend pods only
      ports:
        - port: 5432         # allowed port: postgres only
```

**Effect:**

| Source | Can reach postgres:5432? |
|---|---|
| backend pods (`app=backend`) | Yes |
| frontend pods (`app=frontend`) | No — blocked |
| ArgoCD pods | No — blocked |
| ingress-nginx pods | No — blocked |
| Any new pod without `app=backend` | No — blocked by default |

---

### 2.3 Resource limits — denial-of-service protection

**Problem being solved:** A pod with no resource limits can consume all CPU and memory on a node, starving other pods — effectively a denial-of-service within the cluster from a single runaway process.

**Solution:** Every pod has explicit `requests` and `limits`:

| Pod | CPU request | CPU limit | Memory request | Memory limit |
|---|---|---|---|---|
| backend | 100m (0.1 core) | 500m (0.5 core) | 128Mi | 256Mi |
| frontend | 50m | 200m | 64Mi | 128Mi |
| postgres | 100m | 500m | 256Mi | 512Mi |

- **`requests`** — the guaranteed minimum; the scheduler only places pods on nodes with this capacity available
- **`limits`** — the hard ceiling; a pod exceeding its memory limit is OOMKilled; a pod exceeding its CPU limit is throttled

---

### 2.4 Init container — startup dependency ordering

**Problem being solved:** The backend calls `init_db()` at startup which requires a live PostgreSQL connection. If the backend pod starts before postgres is ready, it crashes with a connection error and enters a CrashLoopBackOff.

**Solution:** An init container runs before the main container and blocks until postgres is accepting connections:

```yaml
initContainers:
  - name: wait-for-postgres
    image: postgres:16-alpine
    command:
      - sh
      - -c
      - until pg_isready -h postgres-service -p 5432 -U itemsuser; do sleep 2; done
```

This is also a defence-in-depth measure — the backend container never starts until the network path to postgres is confirmed open, reducing attack surface during the startup window.

---

### 2.5 Readiness and liveness probes

**Problem being solved:** Without probes, Kubernetes sends traffic to pods that are still starting up (causing errors) and never restarts pods that have crashed internally (causing silent failures).

**Solution:**

```yaml
readinessProbe:          # controls traffic routing
  httpGet:
    path: /api/health
    port: 8000
  initialDelaySeconds: 5
  periodSeconds: 10

livenessProbe:           # controls pod restart
  httpGet:
    path: /api/health
    port: 8000
  initialDelaySeconds: 15
  periodSeconds: 20
```

**Security implication:** Readiness probes ensure traffic only reaches healthy pods — a pod with a broken database connection is removed from the load balancer until it recovers. Liveness probes restart pods that are deadlocked or unresponsive, preventing a stale pod from being a persistent attack surface.

---

## Layer 3 — CI/CD Pipeline Security

### 3.1 GitHub Actions and ArgoCD — no cluster credentials in pipeline

**Problem being solved:** A naive CI/CD setup runs `kubectl apply` directly from the pipeline — which requires storing a kubeconfig or GKE credentials as a GitHub Secret. If GitHub is compromised or the secret leaks, an attacker has direct `kubectl` access to the production cluster.

**Solution:** GitHub Actions never touches the cluster. The pipeline only writes to two places:
1. **Artifact Registry** — pushes the new Docker image
2. **GitHub** — commits the updated image tag in `k8s/*.yaml`

ArgoCD, running **inside** the GKE cluster, polls GitHub and applies the manifest changes from within the cluster. No kubeconfig, no GKE credentials, no cluster API access ever enters the pipeline.

```
GitHub Actions                        GKE Cluster
──────────────                        ──────────────────────────
Builds image → Artifact Registry      ArgoCD pod polls GitHub
Updates k8s YAML → GitHub       ──→   Detects manifest change
                                      kubectl apply (inside cluster)
                                      No external credentials needed
```

**Security boundary:**

| Attack scenario | With kubectl in pipeline | With ArgoCD GitOps |
|---|---|---|
| GitHub Actions token leaked | Attacker has `kubectl` cluster access | Attacker can only push images / edit manifests |
| GitHub repo compromised | Attacker controls the cluster | Attacker can push malicious images — cluster access still requires ArgoCD inside GKE |
| Pipeline misconfiguration | Could run `kubectl delete` on live cluster | Cannot — pipeline has no cluster API access |

---

### 3.2 Minimal GitHub Actions permissions

**Problem being solved:** GitHub Actions jobs inherit broad `GITHUB_TOKEN` permissions by default. A compromised build step could push to branches, modify releases, or change repository settings.

**Solution:** Each job declares only the permissions it needs:

```yaml
# build jobs — read code + request OIDC token
permissions:
  contents: read
  id-token: write

# manifest update job — write to repo
permissions:
  contents: write
```

`id-token: write` is required specifically to request the OIDC token for WIF authentication. Without it, GitHub refuses to issue the token.

---

### 3.3 No secrets in the pipeline

**Problem being solved:** Storing credentials as GitHub Secrets means they can be accessed by any workflow in the repo, logged accidentally, or exposed if the GitHub organisation is compromised.

**Solution:** The pipeline has zero GitHub Secrets. Authentication to GCP is entirely via WIF (keyless). Database credentials never flow through the pipeline — they are applied directly to the cluster via `kubectl` and stored in a Kubernetes Secret.

---

### 3.4 `[skip ci]` on manifest commits

**Problem being solved:** Job 4 commits updated image tags back to Git. Without a guard, this commit triggers the pipeline again — causing an infinite loop of builds.

**Solution:** The commit message includes `[skip ci]`:

```bash
git commit -m "ci: update image tags [skip ci]"
```

GitHub Actions recognises this token and skips triggering workflows for that commit.

---

### 3.5 Versioned image tags — no `:latest` in production deploys

**Problem being solved:** Using `:latest` means you cannot know which exact image is running in the cluster. Rolling back is guesswork. ArgoCD cannot detect a change if the tag doesn't change.

**Solution:** Every CI/CD deploy uses the git commit SHA as the image tag:

```bash
TAG=$(git rev-parse --short HEAD)
# produces: us-central1-docker.pkg.dev/.../backend:a1b2c3d
```

Every image in the registry is traceable to a specific commit. Rollback is `git revert` — ArgoCD re-applies the previous tag automatically.

---

## Layer 4 — Infrastructure Security (Terraform)

### 4.1 Sensitive files excluded from Git

**Problem being solved:** Terraform state files contain the full infrastructure topology including cluster endpoints, service account details, and sensitive output values. Committing them is one of the most common causes of cloud infrastructure compromise.

**Solution:** `.gitignore` explicitly excludes:

```
terraform/*.tfvars         # variable values (project IDs, regions)
terraform/*.tfstate        # infrastructure state
terraform/*.tfstate.backup # state backups
*.env                      # environment files
*.pem / *.key / *.p12      # certificate and private key files
credentials.json           # GCP service account key files
service-account*.json      # SA key files
```

---

### 4.2 Remote Terraform state — HCP Terraform

**Problem being solved:** Local state files get committed to Git accidentally, left on developer machines, or lost when a machine is wiped.

**Solution:** State is stored remotely in HCP Terraform (app.terraform.io):

```hcl
cloud {
  organization = "Dinkosaur"
  workspaces {
    name = "sample-poc-gke"
  }
}
```

| Feature | Benefit |
|---|---|
| Encrypted at rest | State data is not stored in plaintext |
| Access-controlled | Only authorised HCP Terraform users can read state |
| State locking | Prevents two simultaneous `terraform apply` runs from corrupting state |
| Audit log | Every plan and apply is recorded with who ran it and when |

---

### 4.3 GKE node auto-repair and auto-upgrade

**Problem being solved:** Unpatched node OS vulnerabilities (CVEs) are a common entry point for cluster compromise. Manually tracking and applying GKE patches is operationally difficult.

**Solution:**

```hcl
management {
  auto_repair  = true   # unhealthy nodes are automatically replaced
  auto_upgrade = true   # node OS and kubelet are automatically patched
}

release_channel {
  channel = "REGULAR"   # receives patches on a tested, stable cadence
}
```

**`REGULAR` release channel** means GKE upgrades the cluster ~2–4 weeks after a new version is released — giving time for early-adopter clusters to find bugs before the patch reaches production.

---

### 4.4 Container-Optimized OS (COS)

**Problem being solved:** A general-purpose Linux OS has a large attack surface — many services, tools, and libraries that are unnecessary for running containers.

**Solution:**

```hcl
image_type = "COS_CONTAINERD"
```

COS is a minimal, hardened OS built specifically for running containers on GKE. It has a read-only root filesystem, verified boot, and ships only the components needed to run containerd. The attack surface is significantly smaller than a standard Ubuntu or Debian node.

---

## Layer 5 — Known Gaps (POC Trade-offs)

These are intentional shortcuts taken because this is a proof of concept. Each is a security risk in production.

---

### Gap 1 — CORS open to all origins

**Current state:**
```python
app.add_middleware(
    CORSMiddleware,
    allow_origins=["*"],    # any website can call the API
    allow_credentials=True,
    allow_methods=["*"],
    allow_headers=["*"],
)
```

**Risk:** Any website can make cross-origin requests to the API — enabling cross-site request forgery (CSRF) and data exfiltration from browser sessions.

**Production fix:**
```python
allow_origins=["http://35.188.133.180", "https://your-domain.com"]
```

---

### Gap 2 — No TLS / HTTPS

**Current state:** Ingress serves HTTP only. All traffic between the browser and the GCP LoadBalancer is unencrypted.

**Risk:** Credentials, session tokens, and API responses can be intercepted in transit (man-in-the-middle).

**Production fix:** Add cert-manager and a Let's Encrypt ClusterIssuer to the cluster:

```bash
helm install cert-manager jetstack/cert-manager \
  --namespace cert-manager --create-namespace \
  --set installCRDs=true
```

Then annotate the Ingress:
```yaml
annotations:
  cert-manager.io/cluster-issuer: letsencrypt-prod
spec:
  tls:
    - hosts: [your-domain.com]
      secretName: tls-secret
```

---

### Gap 3 — Kubernetes Secrets are not encrypted at rest

**Current state:** Kubernetes Secrets are base64-encoded — this is encoding, not encryption. Anyone with access to the cluster's etcd database can read all secrets.

**Risk:** If etcd is compromised (e.g. a misconfigured backup), all secret values are readable.

**Production fix options:**

| Option | Complexity | What it does |
|---|---|---|
| GKE Application-layer encryption | Low | Encrypts etcd secrets with a Cloud KMS key |
| GCP Secret Manager | Medium | Stores secrets outside the cluster entirely |
| Sealed Secrets | Medium | Encrypts secrets before committing to Git |

Simplest fix for GKE:
```bash
# Enable application-layer secret encryption on the cluster
gcloud container clusters update sample-poc-cluster \
  --database-encryption-key projects/.../cryptoKeyVersions/1 \
  --zone us-central1-a
```

---

### Gap 4 — Containers run as root

**Current state:** No `securityContext` is set — containers default to running as `root` (UID 0).

**Risk:** If a container is compromised (e.g. via a code injection vulnerability), the attacker has root inside the container. Combined with a container escape vulnerability, this could mean root on the node.

**Production fix:**
```yaml
securityContext:
  runAsNonRoot: true
  runAsUser: 1000
  allowPrivilegeEscalation: false
  readOnlyRootFilesystem: true
  capabilities:
    drop: ["ALL"]
```

---

### Gap 5 — Weak postgres password

**Current state:** `itemspass` — a dictionary word, trivially brute-forceable.

**Risk:** If the NetworkPolicy is bypassed or misconfigured, the database is trivially accessible.

**Production fix:** Generate a strong random password and store it in GCP Secret Manager:

```bash
openssl rand -base64 32
```

---

### Gap 6 — `deletion_protection = false` on GKE cluster

**Current state:**
```hcl
deletion_protection = false
```

**Risk:** A mistaken `terraform destroy` or a CI/CD pipeline error deletes the entire cluster and all running workloads.

**Production fix:**
```hcl
deletion_protection = true
```

---

### Gap 7 — No pod security context — no RBAC

**Current state:** No Kubernetes RBAC roles or RoleBindings are defined. Any authenticated Kubernetes user can read secrets, exec into pods, or delete deployments.

**Production fix:** Define a Role per service with minimal permissions:

```yaml
kind: Role
rules:
  - apiGroups: ["apps"]
    resources: ["deployments"]
    verbs: ["get", "list"]   # read-only
```

---

### Gap 8 — No PostgreSQL backups

**Current state:** Data lives on a single 5Gi PersistentVolumeClaim. If the PVC is corrupted or the disk fails, all data is lost.

**Production fix:** Schedule automated `pg_dump` to Cloud Storage:

```bash
kubectl create cronjob pg-backup --schedule="0 2 * * *" \
  --image=postgres:16-alpine \
  -- sh -c "pg_dump -h postgres-service -U itemsuser itemsdb | gzip | gsutil cp - gs://your-backup-bucket/$(date +%Y%m%d).sql.gz"
```

---

## Production Hardening Checklist

```
Infrastructure
  [ ] Set deletion_protection = true on GKE cluster
  [ ] Enable GKE audit logging → Cloud Logging
  [ ] Enable etcd encryption with Cloud KMS
  [ ] Use a dedicated VPC instead of default network

Kubernetes
  [ ] Add securityContext: runAsNonRoot: true to all pods
  [ ] Define RBAC Roles and RoleBindings
  [ ] Add NetworkPolicy for frontend → backend (not just backend → postgres)
  [ ] Enable PodDisruptionBudget for backend and frontend

Application
  [ ] Restrict CORS allow_origins to specific domains
  [ ] Add TLS via cert-manager + Let's Encrypt
  [ ] Replace weak postgres password with generated secret in GCP Secret Manager
  [ ] Add rate limiting annotation on ingress

CI/CD
  [ ] Pin all GitHub Actions to commit SHAs (not version tags)
  [ ] Add container image vulnerability scanning (Artifact Registry or Trivy)
  [ ] Add SAST (static analysis) step to PR validation workflow

Database
  [ ] Schedule automated pg_dump backups to Cloud Storage
  [ ] Consider CloudNativePG operator for HA postgres
  [ ] Enable postgres SSL connections
```

---

## Drift Detection

### What is drift

Drift is when the live cluster state no longer matches what is defined in Git. It happens when someone runs `kubectl edit`, `kubectl scale`, or `kubectl set image` directly on the cluster without updating Git — or when a pod restarts and picks up a different config.

Without drift detection, the cluster silently diverges from its intended state. You lose the guarantee that what's in Git is what's running.

### How ArgoCD prevents drift in this POC

The ArgoCD Application is created with three flags:

```bash
argocd app create sample-poc \
  --sync-policy automated \   # auto-deploy on every Git change (~3 min poll)
  --auto-prune \              # delete cluster resources removed from Git
  --self-heal \               # re-sync if cluster state drifts from Git
  --grpc-web
```

#### `--self-heal`

Continuously compares live cluster state against Git. If they differ, ArgoCD re-applies the Git version — Git always wins.

```
Manual change:  kubectl scale deployment backend-deployment --replicas=5
                        │
ArgoCD detects: live=5 replicas, Git=2 replicas  → OutOfSync
                        │
ArgoCD re-applies backend-deployment.yaml from Git
                        │
Cluster restored to replicas=2
```

This means the **only valid way to change the cluster is through Git**. Manual `kubectl` changes are reverted within ~3 minutes.

#### `--auto-prune`

If a manifest is deleted from Git, ArgoCD deletes the corresponding resource from the cluster. Without this flag, deleted manifests leave orphaned resources running indefinitely.

#### `--sync-policy automated`

ArgoCD polls GitHub every ~3 minutes. When GitHub Actions pushes an updated manifest (new image tag), ArgoCD detects the change and applies it without manual `argocd app sync`.

### Drift detection flow

```
Every ~3 minutes:

ArgoCD repo-server  →  clones k8s/ from GitHub
        │
        ▼
application-controller diffs Git vs live cluster
        │
        ├── No diff        →  Status: Synced ✓
        │
        └── Diff detected  →  Status: OutOfSync
                │
                self-heal enabled
                        │
                        ▼
                kubectl apply (Git version) → Status: Synced
```

---

## Hardening

Hardening reduces the attack surface — it limits what an attacker can do if a vulnerability is exploited.

### Implemented hardening

#### Node OS — COS_CONTAINERD

```hcl
image_type = "COS_CONTAINERD"
```

| COS feature | Security benefit |
|---|---|
| Read-only root filesystem | Cannot write to the OS layer |
| Verified boot | Firmware and OS cryptographically verified at boot |
| Minimal package set | No SSH, no shell, no package manager — tiny attack surface |
| containerd runtime | No Docker socket — eliminates Docker socket privilege escalation |
| Automatic kernel updates | CVEs patched via `auto_upgrade` |

#### Node auto-upgrade on REGULAR channel

```hcl
management { auto_upgrade = true }
release_channel { channel = "REGULAR" }
```

Patches node OS and kubelet ~2–4 weeks after a GKE release — tested cadence, not bleeding edge, not stale.

#### NetworkPolicy — lateral movement prevention

Restricts pod-to-pod communication. Even if the frontend pod is compromised, it cannot reach the database:

```
frontend pod  --X-->  postgres:5432   (blocked)
backend pod   ──────> postgres:5432   (allowed)
all others    --X-->  postgres:5432   (blocked)
```

#### Resource limits — DoS hardening

```yaml
resources:
  limits:
    memory: 256Mi   # OOMKilled if exceeded
    cpu: 500m       # throttled if exceeded
```

Prevents a runaway or compromised pod from exhausting node resources and starving other pods.

---

### Hardening gaps (not implemented — POC)

#### No pod securityContext — containers run as root

**Risk:** A code injection in FastAPI gives an attacker root inside the container. With a container escape CVE, this becomes root on the node.

**Fix:**
```yaml
securityContext:
  runAsNonRoot: true
  runAsUser: 1000
  allowPrivilegeEscalation: false
  readOnlyRootFilesystem: true
  capabilities:
    drop: ["ALL"]
```

#### No RBAC

**Risk:** Any authenticated Kubernetes user can read Secrets, exec into pods, or delete Deployments.

**Fix:** Define `Role` and `RoleBinding` per service account with minimum required verbs.

#### No TLS

**Risk:** Traffic between browser and GCP LoadBalancer is unencrypted — credentials and responses can be intercepted.

**Fix:** cert-manager + Let's Encrypt on the Ingress.

---

### Drift vs hardening — distinction

| | Drift detection | Hardening |
|---|---|---|
| **Protects against** | Cluster diverging from intended state | Attacker exploiting a vulnerability |
| **Mechanism** | ArgoCD continuous reconciliation | Restricting what code/users can do |
| **Triggers** | Manual cluster changes, pod restarts | Active exploitation attempt |
| **Status in POC** | Fully implemented (`--self-heal`) | Partially implemented (node-level only) |
