# Enterprise Terraform — Layered Architecture

This directory organises infrastructure into five independent layers that must be
applied **in order** (each layer reads the previous layer's remote state).

```
enterprise/
├── layers/
│   ├── 00-foundation/   # Project, APIs, audit logs, remote-state buckets
│   ├── 01-networking/   # VPC, subnets, Cloud NAT, firewall rules
│   ├── 02-security/     # KMS keys, service accounts, Workload Identity, Secret Manager
│   ├── 03-compute/      # GKE cluster, node pools, Cloud SQL (PostgreSQL)
│   └── 04-workloads/    # Kubernetes namespaces, Helm releases, Workload Identity KSAs
├── modules/
│   ├── gke-cluster/     # Reusable private GKE module (CMEK, Workload Identity, node pools)
│   └── cloud-sql/       # Reusable Cloud SQL module (private IP, CMEK, Secret Manager passwords)
├── environments/
│   ├── dev/             # common.tfvars + overrides.tfvars for dev
│   ├── staging/         # (copy dev, adjust sizing)
│   └── prod/            # common.tfvars + overrides.tfvars for prod
└── .github/workflows/
    └── terraform.yml    # CI: plan on PR, apply on merge to main
```

## Layer dependency chain

```
00-foundation ──► 01-networking ──► 02-security ──► 03-compute ──► 04-workloads
```

Each layer stores its state in a dedicated GCS bucket
(`enterprise-tfstate-<layer>`) and reads upstream outputs via
`data "terraform_remote_state"`.

## Applying a layer

```bash
ENV=dev
LAYER=01-networking

cd layers/${LAYER}

terraform init

terraform plan \
  -var-file="../../environments/${ENV}/common.tfvars" \
  -var-file="../../environments/${ENV}/overrides.tfvars" \
  -out=tfplan

terraform apply tfplan
```

## Bootstrap (first-time only)

The GCS state buckets are created by layer `00-foundation`, but the
foundation layer itself needs a bucket to store *its* state. For the
very first run:

1. Create `enterprise-tfstate-foundation` manually in GCP Console.
2. `terraform init` and `terraform apply` layer `00-foundation`.
3. The remaining buckets are then created by this layer and usable by
   subsequent layers.

## CI/CD

The GitHub Actions workflow (`.github/workflows/terraform.yml`):
- **PR** — runs `terraform plan` for every changed layer, posts output as a PR comment.
- **merge to main** — runs `terraform apply` for changed layers, in order.

Required secrets:
| Secret | Description |
|---|---|
| `GCP_WIF_PROVIDER` | Workload Identity Federation provider resource name |
| `GCP_CICD_SA` | CI/CD service account email (`ent-cicd-sa@…`) |

## Security highlights

| Concern | Mechanism |
|---|---|
| Node access | Private cluster — no public node IPs |
| Pod→GCP auth | Workload Identity (no key files) |
| Secrets | Secret Manager (passwords never in tfvars) |
| Encryption at rest | KMS CMEK for GKE etcd and Cloud SQL |
| Network | Deny-all-ingress default + explicit allow rules |
| Audit | Cloud Audit Logs on all services, VPC Flow Logs |
| Certificates | cert-manager (automated TLS via Let's Encrypt) |

---

## Networking — Public and Private Subnets

### Three-tier subnet model (AWS)

```
VPC  10.0.0.0/16
│
├── Public subnets      10.0.0.0/24 · 10.0.1.0/24 · 10.0.2.0/24     (one per AZ)
│   └── NAT Gateway, internet-facing NLB (ingress-nginx)
│
├── Private subnets     10.0.10.0/22 · 10.0.14.0/22 · 10.0.18.0/22  (one per AZ)
│   └── EKS worker nodes, application pods
│
└── Database subnets    10.0.40.0/24 · 10.0.41.0/24 · 10.0.42.0/24  (one per AZ)
    └── RDS PostgreSQL — no internet route at all
```

### What makes a subnet public or private — the route table

```
Public subnet                     Private subnet                Database subnet
─────────────────────────         ───────────────────────────   ──────────────────────
0.0.0.0/0 → Internet Gateway      0.0.0.0/0 → NAT Gateway      (no default route)
10.0.0.0/16 → local               10.0.0.0/16 → local          10.0.0.0/16 → local

Inbound from internet: YES         Inbound from internet: NO    Inbound from internet: NO
Outbound to internet: YES          Outbound via NAT: YES        Outbound to internet: NO
```

### NAT Gateway — dev vs prod

```hcl
single_nat_gateway = var.environment != "prod"
```

| | dev / staging | prod |
|---|---|---|
| NAT Gateways | 1 total | 1 per AZ (3 total) |
| Cost | ~$32/month | ~$96/month |
| AZ failure impact | All private outbound down | Only one AZ affected |

### EKS subnet tags (required)

The AWS Load Balancer Controller reads these tags to place load balancers correctly:

```hcl
private_subnet_tags = { "kubernetes.io/role/internal-elb" = "1" }
public_subnet_tags  = { "kubernetes.io/role/elb"          = "1" }
```

Without these tags, `Ingress` resources stay in `Pending` state indefinitely.

---

## Identity — Where It Lives Across Layers

Identity is split across layers because each layer owns identity at its own level:

```
Layer 00  Who can touch infrastructure        → IAM password policy, CloudTrail, CI/CD OIDC
Layer 02  Who can touch cloud resources       → IAM roles, KMS policies, OIDC provider, SAs
Layer 03  Bridge between IAM and Kubernetes   → emits OIDC issuer URL as output
Layer 04  Pod-level identity                  → Kubernetes ServiceAccount with annotation
```

### Pod-to-cloud identity chain

**AWS (IRSA)**
```
Pod (KSA: backend/backend)
  → AWS SDK calls STS with OIDC token
  → STS validates token against OIDC provider (Layer 02)
  → STS checks trust policy: system:serviceaccount:backend:backend
  → Pod receives temporary credentials for backend-role
  → Pod connects to RDS / Secrets Manager
```

**GCP (Workload Identity)**
```
Pod (KSA: backend/backend)
  → GKE metadata server checks KSA annotation
  → Annotation: iam.gke.io/gcp-service-account = ent-backend-sa@project.iam...
  → Layer 02 binding: project.svc.id.goog[backend/backend] → workloadIdentityUser
  → Pod receives GCP access token for ent-backend-sa
  → Pod connects to Cloud SQL / Secret Manager
```

### AWS Layer 02 ↔ 03 chicken-and-egg

The OIDC provider (Layer 02) needs the EKS cluster's OIDC URL, but the cluster
does not exist until Layer 03. Apply in this order:

1. Apply Layer 02 with a placeholder OIDC URL (creates KMS keys, Secrets Manager)
2. Apply Layer 03 (creates EKS cluster, outputs real OIDC URL)
3. Re-apply Layer 02 with the real OIDC URL (creates the OIDC provider + IRSA roles)

See `RUNBOOK.md` for the exact commands.

---

## ArgoCD — GitOps Engine

ArgoCD is installed by Terraform in Layer 04 and configured by Ansible
`bootstrap-cluster.yml`. It owns the application lifecycle after Terraform
finishes building the platform.

```
Terraform (platform)                ArgoCD (applications)
────────────────────────────        ──────────────────────────────────
Cluster, VPC, DB, IAM               Deployments, Services, ConfigMaps
Runs once per infra change          Runs continuously, watches Git
Triggered by engineers              Triggered by Git commits / merges
State in S3 / GCS                   Desired state IS the Git repo
```

### Sync policy per environment

| Environment | Sync policy | Effect |
|---|---|---|
| dev | `automated` | Applies on every Git commit automatically |
| staging | `automated` | Same — fast iteration |
| prod | `none` | Human must approve each sync in the UI |

Configured via `group_vars/<env>/main.yml` → `argocd_sync_policy`.

---

## Ansible — Post-Terraform Cluster Bootstrap

Ansible runs **after** Terraform and handles everything that requires the cluster
to already exist — ArgoCD setup, cert-manager ClusterIssuer, secrets sync,
Workload Identity verification, and Velero DR configuration.

```
terraform apply (Layer 04)
        │  cluster + Helm releases exist
        ▼
ansible-playbook playbooks/bootstrap-cluster.yml -i inventory/<env>
        │
        ├── role: gke-credentials     fetches kubeconfig
        ├── role: namespaces          creates namespaces + NetworkPolicies
        ├── role: cert-manager        creates ClusterIssuer (Let's Encrypt)
        ├── role: secrets             syncs Secret Manager → Kubernetes Secrets
        ├── role: workload-identity   annotates Kubernetes ServiceAccounts
        ├── role: monitoring          deploys kube-prometheus-stack + alert rules
        ├── role: argocd              installs ArgoCD, registers repo, creates app
        └── role: dr                  installs Velero, creates daily backup schedule
```

See `ansible/` for all playbooks, roles, and per-environment `group_vars`.
