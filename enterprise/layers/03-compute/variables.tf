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

variable "name_prefix" {
  type        = string
  description = "Prefix for all resource names"
}

# GKE
variable "gke_release_channel" {
  type        = string
  description = "GKE release channel"
  default     = "REGULAR"
}

variable "gke_min_master_version" {
  type        = string
  description = "Minimum GKE master version"
  default     = "1.30"
}

variable "node_pools" {
  description = "Node pool definitions"
  type = map(object({
    machine_type    = string
    min_node_count  = number
    max_node_count  = number
    disk_size_gb    = optional(number, 100)
    disk_type       = optional(string, "pd-ssd")
    preemptible     = optional(bool, false)
    spot            = optional(bool, false)
    labels          = optional(map(string), {})
    taints          = optional(list(object({
      key    = string
      value  = string
      effect = string
    })), [])
  }))

  default = {
    "general" = {
      machine_type   = "e2-standard-4"
      min_node_count = 1
      max_node_count = 10
    }
    "spot" = {
      machine_type   = "e2-standard-8"
      min_node_count = 0
      max_node_count = 20
      spot           = true
      labels         = { "workload-type" = "batch" }
      taints = [{
        key    = "workload-type"
        value  = "batch"
        effect = "NO_SCHEDULE"
      }]
    }
  }
}

# Cloud SQL
variable "db_version" {
  type        = string
  description = "Cloud SQL database version"
  default     = "POSTGRES_16"
}

variable "db_tier" {
  type        = string
  description = "Cloud SQL machine tier"
  default     = "db-custom-2-7680"
}

variable "databases" {
  type        = list(string)
  description = "Database names to create"
  default     = ["appdb"]
}

variable "db_users" {
  description = "Cloud SQL users (passwords managed via Secret Manager)"
  type = map(object({
    password_secret = string
  }))
  default = {
    "appuser" = { password_secret = "db-appuser-password" }
  }
}
