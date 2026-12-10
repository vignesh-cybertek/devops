terraform {
  required_version = ">= 1.5"
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.0"
    }
  }

  backend "s3" {
    bucket         = "enterprise-tfstate-security-aws"
    key            = "security/terraform.tfstate"
    region         = "us-east-1"
    encrypt        = true
    dynamodb_table = "enterprise-tfstate-lock"
  }
}

provider "aws" {
  region = var.aws_region

  default_tags {
    tags = merge(var.tags, {
      ManagedBy   = "terraform"
      Environment = var.environment
      Layer       = "security"
    })
  }
}

data "aws_caller_identity" "current" {}

# --- KMS customer-managed keys ---
resource "aws_kms_key" "keys" {
  for_each = var.kms_keys

  description             = each.value.description
  deletion_window_in_days = 10
  enable_key_rotation     = true
  multi_region            = each.value.multi_region
}

resource "aws_kms_alias" "keys" {
  for_each = aws_kms_key.keys

  name          = "alias/${var.name_prefix}-${each.key}"
  target_key_id = each.value.key_id
}

# --- IAM OIDC provider for IRSA (EKS pod identity) ---
# The EKS cluster OIDC URL is read from the networking/compute remote state;
# here we create the provider so the security layer owns IAM concerns.
resource "aws_iam_openid_connect_provider" "eks" {
  url             = var.eks_oidc_issuer_url
  client_id_list  = ["sts.amazonaws.com"]
  thumbprint_list = [var.eks_oidc_thumbprint]
}

# --- Workload IAM roles (IRSA) ---
resource "aws_iam_role" "workload_roles" {
  for_each = var.workload_roles

  name = "${var.name_prefix}-${each.key}"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect = "Allow"
      Principal = {
        Federated = aws_iam_openid_connect_provider.eks.arn
      }
      Action = "sts:AssumeRoleWithWebIdentity"
      Condition = {
        StringEquals = {
          "${replace(aws_iam_openid_connect_provider.eks.url, "https://", "")}:sub" = "system:serviceaccount:${each.value.namespace}:${each.value.service_account}"
          "${replace(aws_iam_openid_connect_provider.eks.url, "https://", "")}:aud" = "sts.amazonaws.com"
        }
      }
    }]
  })
}

resource "aws_iam_role_policy_attachment" "workload_roles" {
  for_each = {
    for binding in flatten([
      for role_key, role in var.workload_roles : [
        for policy_arn in role.policy_arns : {
          key        = "${role_key}/${policy_arn}"
          role_key   = role_key
          policy_arn = policy_arn
        }
      ]
    ]) : binding.key => binding
  }

  role       = aws_iam_role.workload_roles[each.value.role_key].name
  policy_arn = each.value.policy_arn
}

# --- Secrets Manager secrets ---
resource "aws_secretsmanager_secret" "secrets" {
  for_each = var.secrets

  name                    = "${var.name_prefix}/${each.key}"
  description             = each.value.description
  kms_key_id              = aws_kms_key.keys["secrets"].arn
  recovery_window_in_days = var.environment == "prod" ? 30 : 7
}

# --- CI/CD OIDC provider (GitHub Actions) ---
resource "aws_iam_openid_connect_provider" "github" {
  url             = "https://token.actions.githubusercontent.com"
  client_id_list  = ["sts.amazonaws.com"]
  thumbprint_list = ["6938fd4d98bab03faadb97b34396831e3780aea1"]
}

resource "aws_iam_role" "cicd" {
  name = "${var.name_prefix}-cicd"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect = "Allow"
      Principal = { Federated = aws_iam_openid_connect_provider.github.arn }
      Action    = "sts:AssumeRoleWithWebIdentity"
      Condition = {
        StringLike = {
          "token.actions.githubusercontent.com:sub" = "repo:${var.github_org}/${var.github_repo}:*"
        }
        StringEquals = {
          "token.actions.githubusercontent.com:aud" = "sts.amazonaws.com"
        }
      }
    }]
  })
}

resource "aws_iam_role_policy_attachment" "cicd" {
  for_each = toset(var.cicd_policy_arns)

  role       = aws_iam_role.cicd.name
  policy_arn = each.value
}
