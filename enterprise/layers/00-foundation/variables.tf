variable "project_id" {
  type        = string
  description = "GCP project ID"
}

variable "project_name" {
  type        = string
  description = "Human-readable project name"
}

variable "region" {
  type        = string
  description = "Default GCP region"
  default     = "us-central1"
}

variable "environment" {
  type        = string
  description = "Deployment environment (dev | staging | prod)"
  validation {
    condition     = contains(["dev", "staging", "prod"], var.environment)
    error_message = "environment must be dev, staging, or prod"
  }
}

variable "billing_account_id" {
  type        = string
  description = "GCP billing account ID to associate with the project"
}

variable "folder_id" {
  type        = string
  description = "GCP folder ID under which the project lives"
}

variable "enabled_apis" {
  type        = list(string)
  description = "GCP APIs to enable on the project"
  default = [
    "compute.googleapis.com",
    "container.googleapis.com",
    "iam.googleapis.com",
    "logging.googleapis.com",
    "monitoring.googleapis.com",
    "secretmanager.googleapis.com",
    "sqladmin.googleapis.com",
    "cloudkms.googleapis.com",
    "servicenetworking.googleapis.com",
    "cloudresourcemanager.googleapis.com",
  ]
}

variable "tfstate_buckets" {
  type        = list(string)
  description = "Names of GCS buckets to create for Terraform remote state"
  default = [
    "enterprise-tfstate-foundation",
    "enterprise-tfstate-networking",
    "enterprise-tfstate-security",
    "enterprise-tfstate-compute",
    "enterprise-tfstate-workloads",
  ]
}

variable "labels" {
  type        = map(string)
  description = "Additional labels to apply to all resources"
  default     = {}
}
