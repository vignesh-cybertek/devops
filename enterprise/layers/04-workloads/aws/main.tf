terraform {
  required_version = ">= 1.5"
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.0"
    }
    helm = {
      source  = "hashicorp/helm"
      version = "~> 2.13"
    }
    kubernetes = {
      source  = "hashicorp/kubernetes"
      version = "~> 2.30"
    }
  }

  backend "s3" {
    bucket         = "enterprise-tfstate-workloads-aws"
    key            = "workloads/terraform.tfstate"
    region         = "us-east-1"
    encrypt        = true
    dynamodb_table = "enterprise-tfstate-lock"
  }
}

data "terraform_remote_state" "compute" {
  backend = "s3"
  config = {
    bucket = "enterprise-tfstate-compute-aws"
    key    = "compute/terraform.tfstate"
    region = var.aws_region
  }
}

data "terraform_remote_state" "security" {
  backend = "s3"
  config = {
    bucket = "enterprise-tfstate-security-aws"
    key    = "security/terraform.tfstate"
    region = var.aws_region
  }
}

data "aws_eks_cluster_auth" "primary" {
  name = data.terraform_remote_state.compute.outputs.eks_cluster_name
}

provider "aws" {
  region = var.aws_region
  default_tags {
    tags = merge(var.tags, {
      ManagedBy   = "terraform"
      Environment = var.environment
      Layer       = "workloads"
    })
  }
}

provider "kubernetes" {
  host                   = data.terraform_remote_state.compute.outputs.eks_cluster_endpoint
  token                  = data.aws_eks_cluster_auth.primary.token
  cluster_ca_certificate = base64decode(data.terraform_remote_state.compute.outputs.eks_cluster_ca)
}

provider "helm" {
  kubernetes {
    host                   = data.terraform_remote_state.compute.outputs.eks_cluster_endpoint
    token                  = data.aws_eks_cluster_auth.primary.token
    cluster_ca_certificate = base64decode(data.terraform_remote_state.compute.outputs.eks_cluster_ca)
  }
}

# --- Namespaces ---
resource "kubernetes_namespace" "namespaces" {
  for_each = toset(var.namespaces)

  metadata {
    name = each.key
    labels = {
      managed-by  = "terraform"
      environment = var.environment
    }
  }
}

# --- AWS Load Balancer Controller (replaces in-tree ELB controller) ---
resource "helm_release" "aws_lb_controller" {
  name             = "aws-load-balancer-controller"
  repository       = "https://aws.github.io/eks-charts"
  chart            = "aws-load-balancer-controller"
  version          = var.aws_lb_controller_version
  namespace        = "kube-system"

  set {
    name  = "clusterName"
    value = data.terraform_remote_state.compute.outputs.eks_cluster_name
  }
  set {
    name  = "serviceAccount.annotations.eks\\.amazonaws\\.com/role-arn"
    value = data.terraform_remote_state.security.outputs.workload_role_arns["lb-controller"]
  }
}

# --- cert-manager ---
resource "helm_release" "cert_manager" {
  name             = "cert-manager"
  repository       = "https://charts.jetstack.io"
  chart            = "cert-manager"
  version          = var.cert_manager_version
  namespace        = "cert-manager"
  create_namespace = true

  set { name = "installCRDs"; value = "true" }
}

# --- ingress-nginx ---
resource "helm_release" "ingress_nginx" {
  name             = "ingress-nginx"
  repository       = "https://kubernetes.github.io/ingress-nginx"
  chart            = "ingress-nginx"
  version          = var.ingress_nginx_version
  namespace        = "ingress-nginx"
  create_namespace = true

  values = [yamlencode({
    controller = {
      replicaCount = var.environment == "prod" ? 3 : 1
      service = {
        annotations = {
          "service.beta.kubernetes.io/aws-load-balancer-type"            = "external"
          "service.beta.kubernetes.io/aws-load-balancer-nlb-target-type" = "ip"
          "service.beta.kubernetes.io/aws-load-balancer-scheme"          = "internet-facing"
        }
      }
    }
  })]

  depends_on = [helm_release.aws_lb_controller]
}

# --- kube-prometheus-stack ---
resource "helm_release" "kube_prometheus" {
  name             = "kube-prometheus-stack"
  repository       = "https://prometheus-community.github.io/helm-charts"
  chart            = "kube-prometheus-stack"
  version          = var.kube_prometheus_version
  namespace        = "monitoring"
  create_namespace = true

  values = [yamlencode({
    grafana = {
      adminPassword = "CHANGE_ME_VIA_SECRETS_MANAGER"
      persistence   = { enabled = true, size = "10Gi" }
    }
    prometheus = {
      prometheusSpec = {
        retention = var.environment == "prod" ? "90d" : "7d"
        storageSpec = {
          volumeClaimTemplate = {
            spec = { resources = { requests = { storage = var.environment == "prod" ? "100Gi" : "20Gi" } } }
          }
        }
      }
    }
  })]
}

# --- IRSA service accounts for workloads ---
resource "kubernetes_service_account" "workload_sas" {
  for_each = var.irsa_bindings

  metadata {
    name      = each.value.sa_name
    namespace = each.value.namespace
    annotations = {
      "eks.amazonaws.com/role-arn" = data.terraform_remote_state.security.outputs.workload_role_arns[each.value.role_key]
    }
  }

  depends_on = [kubernetes_namespace.namespaces]
}
