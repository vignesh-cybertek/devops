variable "aws_region" {
  type        = string
  description = "AWS region"
  default     = "us-east-1"
}

variable "environment" {
  type = string
  validation {
    condition     = contains(["dev", "staging", "prod"], var.environment)
    error_message = "environment must be dev, staging, or prod"
  }
}

variable "name_prefix" {
  type        = string
  description = "Prefix for all resource names"
}

variable "tfstate_buckets" {
  type        = list(string)
  description = "S3 bucket names for Terraform remote state per layer"
  default = [
    "enterprise-tfstate-foundation-aws",
    "enterprise-tfstate-networking-aws",
    "enterprise-tfstate-security-aws",
    "enterprise-tfstate-compute-aws",
    "enterprise-tfstate-workloads-aws",
  ]
}

variable "tags" {
  type    = map(string)
  default = {}
}
