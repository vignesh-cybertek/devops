variable "aws_region"          { type = string; default = "us-east-1" }
variable "environment"          { type = string }
variable "name_prefix"          { type = string }
variable "tags"                 { type = map(string); default = {} }

variable "eks_oidc_issuer_url" {
  type        = string
  description = "OIDC issuer URL of the EKS cluster (output from compute layer)"
}

variable "eks_oidc_thumbprint" {
  type        = string
  description = "TLS root CA thumbprint for the EKS OIDC endpoint"
  default     = "9e99a48a9960b14926bb7f3b02e22da2b0ab7280"
}

variable "kms_keys" {
  type = map(object({
    description  = string
    multi_region = optional(bool, false)
  }))
  default = {
    eks     = { description = "EKS secrets envelope encryption" }
    rds     = { description = "RDS storage encryption" }
    secrets = { description = "Secrets Manager encryption" }
  }
}

variable "workload_roles" {
  type = map(object({
    namespace       = string
    service_account = string
    policy_arns     = list(string)
  }))
  default = {
    backend = {
      namespace       = "backend"
      service_account = "backend"
      policy_arns     = ["arn:aws:iam::aws:policy/AmazonRDSDataFullAccess"]
    }
  }
}

variable "secrets" {
  type = map(object({
    description = string
  }))
  default = {
    "db/appuser" = { description = "RDS appuser password" }
  }
}

variable "github_org"  { type = string; default = "your-org" }
variable "github_repo" { type = string; default = "enterprise-gitops" }

variable "cicd_policy_arns" {
  type = list(string)
  default = [
    "arn:aws:iam::aws:policy/AmazonEKSClusterPolicy",
    "arn:aws:iam::aws:policy/AmazonEC2ContainerRegistryPowerUser",
  ]
}
