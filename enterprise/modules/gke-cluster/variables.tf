variable "project_id"   { type = string }
variable "region"       { type = string }
variable "cluster_name" { type = string }
variable "network"      { type = string }
variable "subnetwork"   { type = string }

variable "pods_range_name"     { type = string; default = "pods" }
variable "services_range_name" { type = string; default = "services" }

variable "master_ipv4_cidr" {
  type    = string
  default = "172.16.0.0/28"
}

variable "release_channel" {
  type    = string
  default = "REGULAR"
}

variable "min_master_version" {
  type    = string
  default = "1.30"
}

variable "database_encryption_key" {
  type        = string
  description = "KMS key name for etcd CMEK encryption"
}

variable "node_pools" {
  type = map(object({
    machine_type   = string
    min_node_count = number
    max_node_count = number
    disk_size_gb   = optional(number, 100)
    disk_type      = optional(string, "pd-ssd")
    preemptible    = optional(bool, false)
    spot           = optional(bool, false)
    labels         = optional(map(string), {})
    taints = optional(list(object({
      key    = string
      value  = string
      effect = string
    })), [])
  }))
}

variable "labels" {
  type    = map(string)
  default = {}
}
