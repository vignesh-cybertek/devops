variable "project_id" {
  type        = string
  description = "GCP project ID"
}

variable "region" {
  type        = string
  description = "GCP region for KMS and secret replication"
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

variable "name_prefix" {
  type        = string
  description = "Prefix applied to all resource names"
}

variable "kms_keys" {
  description = "KMS crypto keys to provision"
  type = map(object({
    rotation_period = string
    purpose         = optional(string, "ENCRYPT_DECRYPT")
  }))
  default = {
    "gke-etcd"     = { rotation_period = "7776000s" }  # 90 days
    "cloud-sql-db" = { rotation_period = "7776000s" }
    "app-secrets"  = { rotation_period = "2592000s" }  # 30 days
  }
}

variable "workload_service_accounts" {
  description = "GCP service accounts for each workload"
  type = map(object({
    display_name = string
    description  = string
    roles        = list(string)
    kubernetes_service_accounts = optional(list(object({
      namespace = string
      name      = string
    })), [])
  }))
  default = {
    "ent-backend-sa" = {
      display_name = "Backend workload SA"
      description  = "Used by the backend application pods"
      roles        = ["roles/cloudsql.client", "roles/secretmanager.secretAccessor"]
      kubernetes_service_accounts = [
        { namespace = "backend", name = "backend" }
      ]
    }
    "ent-cicd-sa" = {
      display_name = "CI/CD pipeline SA"
      description  = "Used by the CI/CD pipeline to deploy resources"
      roles = [
        "roles/container.developer",
        "roles/storage.objectAdmin",
        "roles/artifactregistry.writer",
      ]
      kubernetes_service_accounts = []
    }
  }
}

variable "secrets" {
  description = "Secret Manager secrets to create and their IAM accessors"
  type = map(object({
    accessors = list(string)
  }))
  default = {}
}
