# Enterprise Terraform — Execution Runbook

This document explains how to apply every layer, in order, for both the GCP
and AWS tracks. Each layer depends on the one before it via remote state —
**never skip a layer or apply them out of order**.

---

## Prerequisites

### Tools required

| Tool | Version | Install |
|---|---|---|
| Terraform | >= 1.5 | `brew install terraform` |
| gcloud CLI | latest | `brew install --cask google-cloud-sdk` |
| AWS CLI | >= 2.0 | `brew install awscli` |
| kubectl | >= 1.28 | `brew install kubectl` |
| helm | >= 3.14 | `brew install helm` |

### Authentication

**GCP**
```bash
gcloud auth login
gcloud auth application-default login
gcloud config set project <your-project-id>
```

**AWS**
```bash
aws configure        # or use AWS SSO:
aws sso login --profile enterprise-dev
export AWS_PROFILE=enterprise-dev
```

---

## Repository layout

```
enterprise/
├── layers/
│   ├── 00-foundation/        # GCP foundation
│   │   └── aws/              # AWS foundation
│   ├── 01-networking/
│   │   └── aws/
│   ├── 02-security/
│   │   └── aws/
│   ├── 03-compute/
│   │   └── aws/
│   └── 04-workloads/
│       └── aws/
├── modules/                  # Reusable modules (not applied directly)
└── environments/
    ├── dev/
    │   ├── common.tfvars       # GCP dev vars
    │   ├── overrides.tfvars
    │   └── aws/
    │       ├── common.tfvars   # AWS dev vars
    │       └── overrides.tfvars
    └── prod/
        ├── common.tfvars
        ├── overrides.tfvars
        └── aws/
            ├── common.tfvars
            └── overrides.tfvars
```

---

## Helper — apply any layer

The pattern is identical for every layer. Set `LAYER` and `ENV`, then run:

```bash
# GCP
LAYER=01-networking
ENV=dev

cd enterprise/layers/${LAYER}
terraform init
terraform plan \
  -var-file="../../environments/${ENV}/common.tfvars" \
  -var-file="../../environments/${ENV}/overrides.tfvars" \
  -out=tfplan
terraform apply tfplan
cd -

# AWS
LAYER=01-networking/aws
ENV=dev

cd enterprise/layers/${LAYER}
terraform init
terraform plan \
  -var-file="../../../environments/${ENV}/aws/common.tfvars" \
  -var-file="../../../environments/${ENV}/aws/overrides.tfvars" \
  -out=tfplan
terraform apply tfplan
cd -
```

---

## GCP track — step by step

### Layer 00 — Foundation

**What it creates:** GCP project, billing link, enabled APIs, audit log config,
GCS buckets for all subsequent layers' remote state.

**Bootstrap note:** The `enterprise-tfstate-foundation` GCS bucket must exist
before `terraform init` can run, because Terraform needs somewhere to store
the foundation layer's own state. Create it once manually:

```bash
gsutil mb -l us-central1 gs://enterprise-tfstate-foundation
gsutil versioning set on gs://enterprise-tfstate-foundation
```

Then apply:

```bash
cd enterprise/layers/00-foundation

terraform init

terraform plan \
  -var-file="../../environments/dev/common.tfvars" \
  -var-file="../../environments/dev/overrides.tfvars" \
  -out=tfplan

terraform apply tfplan
```

**Verify:**
```bash
gsutil ls gs://enterprise-tfstate-foundation/foundation/
# Should show: terraform.tfstate
```

---

### Layer 01 — Networking

**What it creates:** VPC, subnets (with secondary ranges for pods/services),
Cloud Router, Cloud NAT, default-deny firewall, private services access
peering for Cloud SQL.

**Depends on:** Layer 00 (project must exist with Compute API enabled)

```bash
cd enterprise/layers/01-networking

terraform init

terraform plan \
  -var-file="../../environments/dev/common.tfvars" \
  -var-file="../../environments/dev/overrides.tfvars" \
  -out=tfplan

terraform apply tfplan
```

**Verify:**
```bash
gcloud compute networks list --project=<project-id>
gcloud compute routers list --project=<project-id>
```

---

### Layer 02 — Security

**What it creates:** KMS key ring and crypto keys (for GKE etcd and Cloud SQL),
GCP service accounts with Workload Identity bindings, Secret Manager secrets
and IAM accessors.

**Depends on:** Layer 00 (project, IAM API, Secret Manager API enabled)

```bash
cd enterprise/layers/02-security

terraform init

terraform plan \
  -var-file="../../environments/dev/common.tfvars" \
  -var-file="../../environments/dev/overrides.tfvars" \
  -out=tfplan

terraform apply tfplan
```

**Verify:**
```bash
gcloud kms keyrings list --location=us-central1 --project=<project-id>
gcloud iam service-accounts list --project=<project-id>
```

---

### Layer 03 — Compute

**What it creates:** Private GKE cluster (CMEK etcd, Workload Identity enabled,
no public node IPs), node pools with autoscaling, Cloud SQL PostgreSQL instance
(private IP, CMEK, automated backups).

**Depends on:** Layers 01 and 02 (reads VPC name, subnet names, KMS key IDs
from remote state)

```bash
cd enterprise/layers/03-compute

terraform init

terraform plan \
  -var-file="../../environments/dev/common.tfvars" \
  -var-file="../../environments/dev/overrides.tfvars" \
  -out=tfplan

terraform apply tfplan
```

> GKE cluster creation takes ~10 minutes. Cloud SQL takes ~5 minutes.

**Verify:**
```bash
gcloud container clusters list --project=<project-id>
gcloud container clusters get-credentials enterprise-dev-gke \
  --region=us-central1 --project=<project-id>
kubectl get nodes
```

---

### Layer 04 — Workloads

**What it creates:** Kubernetes namespaces, cert-manager + ClusterIssuer,
ingress-nginx, kube-prometheus-stack (Prometheus + Grafana + Alertmanager),
Kubernetes service accounts with Workload Identity annotations.

**Depends on:** Layer 03 (reads cluster endpoint, CA certificate, cluster name
from remote state)

```bash
cd enterprise/layers/04-workloads

terraform init

terraform plan \
  -var-file="../../environments/dev/common.tfvars" \
  -var-file="../../environments/dev/overrides.tfvars" \
  -out=tfplan

terraform apply tfplan
```

**Verify:**
```bash
kubectl get namespaces
kubectl get pods -n cert-manager
kubectl get pods -n ingress-nginx
kubectl get pods -n monitoring
```

---

## AWS track — step by step

### Layer 00 — Foundation (AWS)

**What it creates:** S3 state buckets (versioned, KMS-encrypted) for all
layers, DynamoDB lock table, KMS key for state encryption, CloudTrail
(multi-region), IAM account password policy.

**Bootstrap note:** The S3 bucket and DynamoDB table used by this layer's
own backend must exist before `terraform init`. Create them once manually:

```bash
# Create the bootstrap state bucket
aws s3api create-bucket \
  --bucket enterprise-tfstate-foundation-aws \
  --region us-east-1

aws s3api put-bucket-versioning \
  --bucket enterprise-tfstate-foundation-aws \
  --versioning-configuration Status=Enabled

aws s3api put-public-access-block \
  --bucket enterprise-tfstate-foundation-aws \
  --public-access-block-configuration \
    "BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true"

# Create the DynamoDB lock table
aws dynamodb create-table \
  --table-name enterprise-tfstate-lock \
  --attribute-definitions AttributeName=LockID,AttributeType=S \
  --key-schema AttributeName=LockID,KeyType=HASH \
  --billing-mode PAY_PER_REQUEST \
  --region us-east-1
```

Then apply:

```bash
cd enterprise/layers/00-foundation/aws

terraform init

terraform plan \
  -var-file="../../../environments/dev/aws/common.tfvars" \
  -var-file="../../../environments/dev/aws/overrides.tfvars" \
  -out=tfplan

terraform apply tfplan
```

**Verify:**
```bash
aws s3 ls | grep enterprise-tfstate
aws dynamodb describe-table --table-name enterprise-tfstate-lock \
  --query 'Table.TableStatus'
```

---

### Layer 01 — Networking (AWS)

**What it creates:** VPC with public, private, and database subnet tiers across
3 AZs, NAT gateways (1 in dev, 3 in prod), VPC Flow Logs to CloudWatch,
EKS node security group, RDS security group.

**Depends on:** Layer 00 (state bucket must exist)

```bash
cd enterprise/layers/01-networking/aws

terraform init

terraform plan \
  -var-file="../../../environments/dev/aws/common.tfvars" \
  -var-file="../../../environments/dev/aws/overrides.tfvars" \
  -out=tfplan

terraform apply tfplan
```

**Verify:**
```bash
aws ec2 describe-vpcs --filters "Name=tag:Name,Values=enterprise-dev-vpc" \
  --query 'Vpcs[*].{ID:VpcId,CIDR:CidrBlock}'
aws ec2 describe-subnets --filters "Name=tag:ManagedBy,Values=terraform" \
  --query 'Subnets[*].{ID:SubnetId,AZ:AvailabilityZone,CIDR:CidrBlock}'
```

---

### Layer 02 — Security (AWS)

**What it creates:** KMS CMKs for EKS, RDS, and Secrets Manager; EKS OIDC
IAM provider (for IRSA); workload IAM roles with scoped trust policies;
Secrets Manager secrets; GitHub Actions OIDC provider and CI/CD IAM role.

**Depends on:** Layer 03 provides the EKS OIDC URL — but since IRSA needs the
OIDC provider before workloads deploy, run security after compute in the
apply order. For the first apply, pass a placeholder OIDC URL and re-apply
after layer 03 outputs the real one.

```bash
cd enterprise/layers/02-security/aws

terraform init

# First pass — KMS keys and Secrets Manager only (OIDC URL not yet known)
terraform plan \
  -var-file="../../../environments/dev/aws/common.tfvars" \
  -var-file="../../../environments/dev/aws/overrides.tfvars" \
  -var='eks_oidc_issuer_url=https://placeholder.example.com' \
  -out=tfplan

terraform apply tfplan

# After layer 03 runs, re-apply with the real OIDC URL:
# terraform plan -var="eks_oidc_issuer_url=$(terraform -chdir=../03-compute/aws output -raw eks_oidc_issuer_url)" ...
```

**Verify:**
```bash
aws kms list-aliases | grep enterprise
aws iam list-open-id-connect-providers
```

---

### Layer 03 — Compute (AWS)

**What it creates:** EKS cluster with private endpoint, envelope encryption,
control-plane logs; managed node groups (on-demand + spot); cluster add-ons
(VPC CNI, CoreDNS, kube-proxy, EBS CSI driver); RDS PostgreSQL with
Multi-AZ (prod), Performance Insights, and automated backups.

**Depends on:** Layers 01 and 02 (reads VPC ID, subnet IDs, security group
IDs, KMS key ARNs from remote state)

```bash
cd enterprise/layers/03-compute/aws

terraform init

terraform plan \
  -var-file="../../../environments/dev/aws/common.tfvars" \
  -var-file="../../../environments/dev/aws/overrides.tfvars" \
  -out=tfplan

terraform apply tfplan
```

> EKS cluster creation takes ~12 minutes. RDS takes ~10 minutes.

**After apply — update layer 02 with the real OIDC URL:**
```bash
OIDC_URL=$(terraform output -raw eks_oidc_issuer_url)

cd ../02-security/aws
terraform plan \
  -var-file="../../../environments/dev/aws/common.tfvars" \
  -var-file="../../../environments/dev/aws/overrides.tfvars" \
  -var="eks_oidc_issuer_url=${OIDC_URL}" \
  -out=tfplan
terraform apply tfplan
cd -
```

**Verify:**
```bash
aws eks describe-cluster --name enterprise-dev-eks \
  --query 'cluster.status'

aws eks update-kubeconfig --name enterprise-dev-eks --region us-east-1
kubectl get nodes

aws rds describe-db-instances \
  --db-instance-identifier enterprise-dev-rds \
  --query 'DBInstances[0].DBInstanceStatus'
```

---

### Layer 04 — Workloads (AWS)

**What it creates:** Kubernetes namespaces, AWS Load Balancer Controller,
cert-manager, ingress-nginx (NLB-backed), kube-prometheus-stack, Kubernetes
service accounts with IRSA annotations.

**Depends on:** Layer 03 (reads cluster endpoint, CA, cluster name) and
Layer 02 (reads workload IAM role ARNs)

```bash
cd enterprise/layers/04-workloads/aws

terraform init

terraform plan \
  -var-file="../../../environments/dev/aws/common.tfvars" \
  -var-file="../../../environments/dev/aws/overrides.tfvars" \
  -out=tfplan

terraform apply tfplan
```

**Verify:**
```bash
kubectl get namespaces
kubectl get pods -n kube-system -l app.kubernetes.io/name=aws-load-balancer-controller
kubectl get pods -n cert-manager
kubectl get pods -n ingress-nginx
kubectl get pods -n monitoring
```

---

## Full apply order — quick reference

```
GCP                             AWS
───────────────────────         ────────────────────────────
00-foundation                   00-foundation/aws  (+ bootstrap S3/DynamoDB)
01-networking                   01-networking/aws
02-security                     02-security/aws    (placeholder OIDC first)
03-compute                      03-compute/aws
  └─ re-apply 02-security         └─ re-apply 02-security/aws (real OIDC URL)
04-workloads                    04-workloads/aws
```

---

## Destroy order (reverse)

Always destroy in reverse layer order to avoid dependency errors:

```bash
# Example: GCP teardown
for LAYER in 04-workloads 03-compute 02-security 01-networking 00-foundation; do
  cd enterprise/layers/${LAYER}
  terraform destroy \
    -var-file="../../environments/dev/common.tfvars" \
    -var-file="../../environments/dev/overrides.tfvars" \
    -auto-approve
  cd -
done

# Example: AWS teardown
for LAYER in 04-workloads/aws 03-compute/aws 02-security/aws 01-networking/aws 00-foundation/aws; do
  cd enterprise/layers/${LAYER}
  terraform destroy \
    -var-file="../../../environments/dev/aws/common.tfvars" \
    -var-file="../../../environments/dev/aws/overrides.tfvars" \
    -auto-approve
  cd -
done
```

> **Warning:** Destroying `00-foundation` deletes the state buckets.
> Export all state files before running this layer's destroy.

---

## Switching environments

Replace `dev` with `staging` or `prod` in the `-var-file` paths:

```bash
# GCP prod
terraform plan \
  -var-file="../../environments/prod/common.tfvars" \
  -var-file="../../environments/prod/overrides.tfvars" \
  -out=tfplan

# AWS prod
terraform plan \
  -var-file="../../../environments/prod/aws/common.tfvars" \
  -var-file="../../../environments/prod/aws/overrides.tfvars" \
  -out=tfplan
```

---

## Troubleshooting

| Symptom | Likely cause | Fix |
|---|---|---|
| `Error acquiring the state lock` | A previous run crashed mid-apply | `terraform force-unlock <lock-id>` (shown in the error) |
| `Error: Bucket not found` | State bucket not bootstrapped | Follow the bootstrap steps for layer 00 |
| `Error: 403 on GCS` | gcloud ADC not configured | `gcloud auth application-default login` |
| `Error: no valid credential sources` | AWS credentials expired | `aws sso login` or `aws configure` |
| `Error reading remote state` | Previous layer not applied | Apply layers in order; check the state bucket for the upstream layer's `.tfstate` |
| GKE nodes `NotReady` | Node pool still provisioning | Wait 2–3 min; check `kubectl describe node` |
| EKS nodes `NotReady` | Add-ons still initialising | Wait for `aws-node` DaemonSet pods to be Running |
