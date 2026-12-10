terraform {
  required_version = ">= 1.5"
  required_providers {
    google = {
      source  = "hashicorp/google"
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

  backend "gcs" {
    bucket = "enterprise-tfstate-workloads"
    prefix = "workloads"
  }
}

# Remote state — read compute outputs
data "terraform_remote_state" "compute" {
  backend = "gcs"
  config = {
    bucket = "enterprise-tfstate-compute"
    prefix = "compute"
  }
}

data "terraform_remote_state" "security" {
  backend = "gcs"
  config = {
    bucket = "enterprise-tfstate-security"
    prefix = "security"
  }
}

# GKE cluster auth data source
data "google_client_config" "default" {}

data "google_container_cluster" "primary" {
  name     = data.terraform_remote_state.compute.outputs.gke_cluster_name
  location = var.region
  project  = var.project_id
}

provider "google" {
  project = var.project_id
  region  = var.region
}

provider "kubernetes" {
  host                   = "https://${data.terraform_remote_state.compute.outputs.gke_cluster_endpoint}"
  token                  = data.google_client_config.default.access_token
  cluster_ca_certificate = base64decode(data.terraform_remote_state.compute.outputs.gke_cluster_ca_certificate)
}

provider "helm" {
  kubernetes {
    host                   = "https://${data.terraform_remote_state.compute.outputs.gke_cluster_endpoint}"
    token                  = data.google_client_config.default.access_token
    cluster_ca_certificate = base64decode(data.terraform_remote_state.compute.outputs.gke_cluster_ca_certificate)
  }
}

# --- Namespaces ---
resource "kubernetes_namespace" "namespaces" {
  for_each = toset(var.namespaces)

  metadata {
    name = each.key
    labels = {
      managed_by  = "terraform"
      environment = var.environment
    }
  }
}

# --- cert-manager (TLS certificate automation) ---
resource "helm_release" "cert_manager" {
  name             = "cert-manager"
  repository       = "https://charts.jetstack.io"
  chart            = "cert-manager"
  version          = var.cert_manager_version
  namespace        = "cert-manager"
  create_namespace = true

  set {
    name  = "installCRDs"
    value = "true"
  }

  set {
    name  = "global.leaderElection.namespace"
    value = "cert-manager"
  }
}

# --- ingress-nginx ---
resource "helm_release" "ingress_nginx" {
  name             = "ingress-nginx"
  repository       = "https://kubernetes.github.io/ingress-nginx"
  chart            = "ingress-nginx"
  version          = var.ingress_nginx_version
  namespace        = "ingress-nginx"
  create_namespace = true

  values = [
    yamlencode({
      controller = {
        replicaCount = var.environment == "prod" ? 3 : 1
        service = {
          externalTrafficPolicy = "Local"
        }
        metrics = {
          enabled = true
        }
      }
    })
  ]
}

# --- Prometheus + Grafana (kube-prometheus-stack) ---
resource "helm_release" "kube_prometheus" {
  name             = "kube-prometheus-stack"
  repository       = "https://prometheus-community.github.io/helm-charts"
  chart            = "kube-prometheus-stack"
  version          = var.kube_prometheus_version
  namespace        = "monitoring"
  create_namespace = true

  values = [
    yamlencode({
      grafana = {
        adminPassword    = "CHANGE_ME_VIA_SECRET_MANAGER"
        persistence = { enabled = true, size = "10Gi" }
      }
      prometheus = {
        prometheusSpec = {
          retention           = "30d"
          storageSpec = {
            volumeClaimTemplate = {
              spec = {
                resources = { requests = { storage = "50Gi" } }
              }
            }
          }
        }
      }
    })
  ]

  depends_on = [kubernetes_namespace.namespaces]
}

# --- Workload Kubernetes service accounts (tied to GCP SAs via Workload Identity) ---
resource "kubernetes_service_account" "workload_ksas" {
  for_each = var.workload_service_account_bindings

  metadata {
    name      = each.value.ksa_name
    namespace = each.value.namespace
    annotations = {
      "iam.gke.io/gcp-service-account" = data.terraform_remote_state.security.outputs.workload_sa_emails[each.value.gcp_sa_key]
    }
  }

  depends_on = [kubernetes_namespace.namespaces]
}
