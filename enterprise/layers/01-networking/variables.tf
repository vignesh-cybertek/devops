variable "project_id" {
  type        = string
  description = "GCP project ID"
}

variable "region" {
  type        = string
  description = "Default GCP region"
  default     = "us-central1"
}

variable "name_prefix" {
  type        = string
  description = "Prefix applied to all resource names (e.g. 'enterprise-prod')"
}

variable "internal_cidr" {
  type        = string
  description = "CIDR block considered internal; used for firewall allow-internal rule"
  default     = "10.0.0.0/8"
}

variable "subnets" {
  description = "Map of subnet name → config"
  type = map(object({
    cidr    = string
    region  = optional(string)
    purpose = optional(string, "PRIVATE")
    secondary_ranges = optional(list(object({
      range_name = string
      cidr       = string
    })), [])
  }))

  default = {
    "enterprise-gke-nodes" = {
      cidr = "10.10.0.0/22"
      secondary_ranges = [
        { range_name = "pods", cidr = "10.20.0.0/16" },
        { range_name = "services", cidr = "10.30.0.0/20" },
      ]
    }
    "enterprise-data" = {
      cidr             = "10.40.0.0/24"
      secondary_ranges = []
    }
    "enterprise-tools" = {
      cidr             = "10.50.0.0/24"
      secondary_ranges = []
    }
  }
}
