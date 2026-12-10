variable "aws_region"   { type = string; default = "us-east-1" }
variable "environment"  { type = string }
variable "name_prefix"  { type = string }
variable "tags"         { type = map(string); default = {} }

variable "kubernetes_version" {
  type    = string
  default = "1.30"
}

variable "cluster_log_types" {
  type    = list(string)
  default = ["api", "audit", "authenticator", "controllerManager", "scheduler"]
}

variable "node_groups" {
  type = map(object({
    instance_types  = list(string)
    capacity_type   = optional(string, "ON_DEMAND")
    min_size        = number
    max_size        = number
    desired_size    = number
    disk_size_gb    = optional(number, 100)
    labels          = optional(map(string), {})
    taints = optional(list(object({
      key    = string
      value  = string
      effect = string
    })), [])
  }))
  default = {
    general = {
      instance_types = ["m6i.xlarge"]
      min_size       = 1
      max_size       = 10
      desired_size   = 2
    }
    spot = {
      instance_types = ["m6i.2xlarge", "m5.2xlarge"]
      capacity_type  = "SPOT"
      min_size       = 0
      max_size       = 20
      desired_size   = 0
      labels         = { "workload-type" = "batch" }
      taints = [{
        key    = "workload-type"
        value  = "batch"
        effect = "NO_SCHEDULE"
      }]
    }
  }
}

variable "cluster_addons" {
  type = map(object({
    version = optional(string)
  }))
  default = {
    vpc-cni            = {}
    coredns            = {}
    kube-proxy         = {}
    aws-ebs-csi-driver = {}
  }
}

variable "db_engine_version"  { type = string; default = "16.2" }
variable "db_instance_class"  { type = string; default = "db.t4g.medium" }
variable "db_master_username" { type = string; default = "appuser" }
variable "databases"          { type = list(string); default = ["appdb"] }
