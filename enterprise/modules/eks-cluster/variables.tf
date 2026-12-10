variable "cluster_name"        { type = string }
variable "aws_region"          { type = string }
variable "environment"         { type = string }
variable "vpc_id"              { type = string }
variable "subnet_ids"          { type = list(string) }
variable "node_sg_id"          { type = string }
variable "kms_key_arn"         { type = string }

variable "kubernetes_version" { type = string; default = "1.30" }

variable "public_access_cidrs" {
  type    = list(string)
  default = ["0.0.0.0/0"]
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
}

variable "cluster_addons" {
  type = map(object({
    version = optional(string)
  }))
  default = {}
}
