# GCP Cost Optimization — Sample POC

## Current Monthly Cost Estimate (Always-On)

| GCP Service | Resource | Est. Cost/Month |
|---|---|---|
| Compute Engine | 3 × e2-medium nodes (2 vCPU, 4GB RAM) | ~$75–$90 |
| Cloud Load Balancing | 1 external LoadBalancer (nginx Ingress) | ~$18 |
| Artifact Registry | Docker image storage (~500MB) | ~$0.05 |
| GKE Cluster Fee | 1 zonal cluster (1 free per billing account) | $0 |
| Cloud Build | First 120 min/day free | $0 |
| HCP Terraform | Up to 500 resources free | $0 |
| **Total** | | **~$93–$108/month** |

> These are estimates based on `us-central1` pricing. Actual costs depend on usage, network egress, and GCP pricing changes.

---

## Where the Money Goes

```
Compute Engine VMs (nodes)      ████████████████████  ~83%
Cloud Load Balancing            ████                  ~17%
Everything else                 ░                     <1%
```

The 3 e2-medium VMs running 24/7 are the dominant cost. The cluster charges for VM time regardless of whether pods are running or traffic is flowing.

---

## Optimization Options

### Option 1 — Destroy When Not in Use (Biggest Saving)

**Saving: ~$93–$108/month → $0 when destroyed**

The fastest way to stop all costs. Terraform makes this safe and reversible.

```bash
# Destroy everything (stops all VM billing)
cd terraform
terraform destroy

# Recreate when needed (~5 minutes)
terraform apply
```

After recreating:
```bash
# Reconnect kubectl
gcloud container clusters get-credentials sample-poc-cluster \
  --zone us-central1-a \
  --project project-2ebacf4c-df2d-4e62-b11

# Redeploy the app
kubectl apply -f k8s/

# Reinstall nginx Ingress controller
kubectl apply -f https://raw.githubusercontent.com/kubernetes/ingress-nginx/controller-v1.10.0/deploy/static/provider/cloud/deploy.yaml

# Restart ArgoCD port-forward
kubectl port-forward svc/argocd-server -n argocd 8443:443 &
```

> ArgoCD and all app manifests are stored in Git — nothing is lost when the cluster is destroyed.

---

### Option 2 — Reduce Node Count

**Saving: ~$25–$30/month per node removed**

Change `node_count` in `terraform/terraform.tfvars`:

```hcl
# From
node_count = 3

# To
node_count = 1
```

Apply the change:
```bash
cd terraform
terraform apply
```

| Nodes | Est. Cost/Month | Trade-off |
|---|---|---|
| 3 (current) | ~$75–$90 | High availability, ArgoCD has headroom |
| 2 | ~$50–$60 | Still survives one node failure |
| 1 | ~$25–$30 | Cheapest — no redundancy, all pods on one VM |

> For a POC with no real traffic, 1 node is sufficient. ArgoCD, ingress controller, and both app deployments (backend + frontend) all fit on a single e2-medium.

---

### Option 3 — Downsize Machine Type

**Saving: ~$10–$20/month per node**

Change `machine_type` in `terraform/terraform.tfvars`:

```hcl
# From
machine_type = "e2-medium"   # 2 vCPU, 4GB RAM — ~$25/month per node

# To
machine_type = "e2-small"    # 2 vCPU, 2GB RAM — ~$14/month per node
# or
machine_type = "e2-micro"    # 2 vCPU, 1GB RAM — ~$7/month per node
```

| Machine | vCPU | RAM | Est. Cost/node/month |
|---|---|---|---|
| e2-medium (current) | 2 | 4 GB | ~$25 |
| e2-small | 2 | 2 GB | ~$14 |
| e2-micro | 2 | 1 GB | ~$7 |

> e2-micro may cause OOMKilled pods — ArgoCD alone uses ~400MB RAM. e2-small is the safer downsize for this stack.

Apply:
```bash
cd terraform
terraform apply
```

---

### Option 4 — Delete the LoadBalancer When Not Demoing

**Saving: ~$18/month**

The GCP LoadBalancer is created by the nginx Ingress controller and billed continuously.

```bash
# Remove the ingress (stops LoadBalancer billing)
kubectl delete -f k8s/ingress.yaml

# Restore when needed
kubectl apply -f k8s/ingress.yaml
# Wait ~2 minutes for LoadBalancer IP to be assigned
kubectl get ingress
```

> The external IP may change when you recreate the ingress. Use `kubectl get ingress` to find the new IP.

---

### Option 5 — Use Spot (Preemptible) Nodes

**Saving: ~60–70% on VM cost**

Spot VMs are unused GCP capacity sold at a discount. They can be interrupted with 30 seconds notice, but for a POC this is acceptable.

Add to `terraform/main.tf` inside `node_config`:

```hcl
node_config {
  machine_type = var.machine_type
  disk_size_gb = 20
  disk_type    = "pd-standard"
  image_type   = "COS_CONTAINERD"

  # Add this block
  spot = true

  oauth_scopes = [
    "https://www.googleapis.com/auth/cloud-platform",
  ]
}
```

```bash
cd terraform
terraform apply
```

| Node type | Est. Cost/node/month | Risk |
|---|---|---|
| On-demand (current) | ~$25 | None |
| Spot | ~$7–$10 | Node can be reclaimed anytime |

> Not recommended for production. Fine for a POC you're not actively demoing.

---

### Option 6 — Use Cloud Build Instead of Local Docker

**Saving: No direct cost saving — avoids local compute**

Cloud Build's free tier covers 120 build-minutes/day — more than enough for POC builds. This avoids running Docker locally (no Colima resource usage) and always produces AMD64 images without `--platform` flags.

```bash
# Backend
gcloud builds submit \
  --tag us-central1-docker.pkg.dev/project-2ebacf4c-df2d-4e62-b11/sample-poc/backend:latest \
  ./backend

# Frontend
gcloud builds submit \
  --tag us-central1-docker.pkg.dev/project-2ebacf4c-df2d-4e62-b11/sample-poc/frontend:latest \
  ./frontend
```

---

## Recommended Strategy by Scenario

### Active development (working on the app daily)

```
Node count:   2
Machine type: e2-medium
LoadBalancer: keep (needed to test via browser)
Spot nodes:   no (interruptions disrupt dev flow)

Est. cost: ~$68/month
```

### Occasional demo (a few times a week)

```
Node count:   1
Machine type: e2-small
LoadBalancer: delete between demos, recreate before
Spot nodes:   no

Est. cost: ~$14–$18/month
```

### Idle / just keeping it alive

```
Destroy the cluster entirely.
Recreate with terraform apply in ~5 minutes when needed.

Est. cost: $0
```

---

## Cost Monitoring

Set a budget alert in GCP so you're notified before costs exceed expectations:

```bash
# View current month spend
gcloud billing accounts list
gcloud alpha billing budgets list --billing-account=<BILLING_ACCOUNT_ID>
```

Or in GCP Console: **Billing → Budgets & alerts → Create budget** — set threshold at $20/month with email alert.

---

## Summary

| Action | Monthly Saving | Effort |
|---|---|---|
| `terraform destroy` when idle | ~$108 | Low — 1 command |
| Reduce to 1 node | ~$50–$60 | Low — edit tfvars |
| Downsize to e2-small | ~$33 | Low — edit tfvars |
| Delete LoadBalancer when idle | ~$18 | Low — 1 command |
| Switch to Spot nodes | ~$45 | Medium — edit main.tf |

The single highest-impact action is **`terraform destroy` when not using the cluster** — it eliminates 100% of the cost with full recovery in ~5 minutes.

---

## Committed Use Discount (CUD) vs No Commitment

GCP offers Committed Use Discounts — you commit to a minimum level of compute (vCPU + RAM) for 1 or 3 years in exchange for a significant price reduction. This section compares the cost of this POC's current setup with and without a 3-year CUD.

### Current setup (from terraform.tfvars)

```
3 × e2-medium nodes (2 vCPU, 4 GB RAM each)
Region: us-central1
1 × GCP LoadBalancer (nginx Ingress)
```

### e2-medium pricing — us-central1

| Pricing model | vCPU/hour | RAM GB/hour | Cost/node/month | 3 nodes/month |
|---|---|---|---|---|
| On-demand (no commitment) | $0.02220 | $0.00298 | ~$24.70 | ~$74.10 |
| 3-year CUD (~57% discount) | $0.00952 | $0.00128 | ~$10.60 | ~$31.80 |

### Full monthly and 3-year cost breakdown

| Component | No Commitment | 3-Year CUD |
|---|---|---|
| 3 × e2-medium nodes | $74.10/month | $31.80/month |
| GCP LoadBalancer | $18.00/month | $18.00/month |
| Artifact Registry | ~$0.05/month | ~$0.05/month |
| GKE cluster fee | $0 (1 free zonal) | $0 |
| **Monthly total** | **~$92/month** | **~$50/month** |
| **Annual total** | **~$1,104/year** | **~$600/year** |
| **3-year total** | **~$3,312** | **~$1,800** |

> LoadBalancer, Artifact Registry, and egress are not covered by CUD — they remain on-demand pricing regardless of commitment.

### Savings with 3-year CUD

```
No commitment over 3 years:   $3,312
3-year CUD over 3 years:      $1,800
─────────────────────────────────────
Total saving with CUD:        $1,512  (46% reduction)
Monthly saving:                 ~$42/month
```

### How to purchase a CUD

In GCP Console: **Compute Engine → Committed use discounts → Purchase commitment**

Or via gcloud:

```bash
gcloud compute commitments create sample-poc-commitment \
  --plan=36-month \
  --region=us-central1 \
  --resources=vcpu=6,memory=12GB
```

> 6 vCPU and 12 GB covers 3 × e2-medium (2 vCPU, 4 GB each). Adjust if node count changes.

### Important considerations before committing

| Factor | Detail |
|---|---|
| **Billing continues if cluster is deleted** | You pay for committed vCPU/RAM whether the cluster runs or not |
| **No refund or cancellation** | Once purchased, the commitment cannot be reversed |
| **Region-locked** | Commitment applies to `us-central1` only — cannot move to another region |
| **CUD covers vCPU + RAM only** | LoadBalancer, storage, and egress remain on-demand |
| **1-year CUD also available** | ~37% discount vs 57% for 3-year — lower risk, lower saving |

### 1-year vs 3-year CUD comparison

| Commitment | Discount | 3 nodes/month | 3-year total | Total saving vs no commitment |
|---|---|---|---|---|
| None | 0% | $74.10 | $3,312 | — |
| 1-year (renewed 3×) | ~37% | ~$46.70 | ~$2,332 | ~$980 |
| 3-year | ~57% | ~$31.80 | ~$1,800 | ~$1,512 |

### Recommendation for this POC

**Do not commit** — for the following reasons:

1. The 3-year saving is only **$1,512** — not significant for a POC
2. If the POC is shut down, you continue paying **~$32/month** for committed compute with nothing running
3. `terraform destroy` when idle already saves **~$92/month** — far more impactful than any CUD
4. POC workloads are unpredictable — node count and machine type may change

**CUD makes sense when:**
- The workload is stable, production-grade, and confirmed to run 24/7
- Node count and machine type are unlikely to change for 3 years
- You have Finance/procurement approval for a multi-year commitment
- The cluster is for a live product, not a proof of concept

If this POC graduates to production, re-evaluate CUD at that point with actual usage data.
