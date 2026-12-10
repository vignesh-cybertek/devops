variable "project_id" {
  type        = string
  description = "GCP project ID"
}

variable "region" {
  type        = string
  description = "GCP region"
  default     = "us-central1"
}

variable "environment" {
  type        = string
  description = "Deployment environment"
  validation {
    condition     = contains(["dev", "staging", "prod"], var.environment)
    error_message = "environment must be dev, staging, or prod"
  }
}

variable "namespaces" {
  type        = list(string)
  description = "Kubernetes namespaces to create"
  default     = ["backend", "frontend", "monitoring", "tools"]
}

variable "cert_manager_version" {
  type    = string
  default = "1.14.5"
}

variable "ingress_nginx_version" {
  type    = string
  default = "4.10.1"
}

variable "kube_prometheus_version" {
  type    = string
  default = "58.2.2"
}

variable "workload_service_account_bindings" {
  description = "Kubernetes SA → GCP SA bindings via Workload Identity"
  type = map(object({
    ksa_name   = string
    namespace  = string
    gcp_sa_key = string
  }))
  default = {
    "backend" = {
      ksa_name   = "backend"
      namespace  = "backend"
      gcp_sa_key = "ent-backend-sa"
    }
  }
}
