variable "aws_region"   { type = string; default = "us-east-1" }
variable "environment"  { type = string }
variable "tags"         { type = map(string); default = {} }

variable "namespaces" {
  type    = list(string)
  default = ["backend", "frontend", "monitoring", "tools"]
}

variable "aws_lb_controller_version" { type = string; default = "1.8.1" }
variable "cert_manager_version"      { type = string; default = "1.14.5" }
variable "ingress_nginx_version"     { type = string; default = "4.10.1" }
variable "kube_prometheus_version"   { type = string; default = "58.2.2" }

variable "irsa_bindings" {
  type = map(object({
    sa_name   = string
    namespace = string
    role_key  = string
  }))
  default = {
    backend = { sa_name = "backend", namespace = "backend", role_key = "backend" }
  }
}
