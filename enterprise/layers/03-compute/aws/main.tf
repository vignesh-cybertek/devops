terraform {
  required_version = ">= 1.5"
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.0"
    }
  }

  backend "s3" {
    bucket         = "enterprise-tfstate-compute-aws"
    key            = "compute/terraform.tfstate"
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
      Layer       = "compute"
    })
  }
}

data "terraform_remote_state" "networking" {
  backend = "s3"
  config = {
    bucket = "enterprise-tfstate-networking-aws"
    key    = "networking/terraform.tfstate"
    region = var.aws_region
  }
}

data "terraform_remote_state" "security" {
  backend = "s3"
  config = {
    bucket = "enterprise-tfstate-security-aws"
    key    = "security/terraform.tfstate"
    region = var.aws_region
  }
}

locals {
  vpc_id              = data.terraform_remote_state.networking.outputs.vpc_id
  private_subnet_ids  = data.terraform_remote_state.networking.outputs.private_subnet_ids
  database_subnet_ids = data.terraform_remote_state.networking.outputs.database_subnet_ids
  eks_node_sg_id      = data.terraform_remote_state.networking.outputs.eks_node_sg_id
  rds_sg_id           = data.terraform_remote_state.networking.outputs.rds_sg_id
  kms_eks_arn         = data.terraform_remote_state.security.outputs.kms_key_arns["eks"]
  kms_rds_arn         = data.terraform_remote_state.security.outputs.kms_key_arns["rds"]
}

# --- EKS cluster ---
module "eks" {
  source = "../../../modules/eks-cluster"

  cluster_name    = "${var.name_prefix}-eks"
  aws_region      = var.aws_region
  environment     = var.environment
  vpc_id          = local.vpc_id
  subnet_ids      = local.private_subnet_ids
  node_sg_id      = local.eks_node_sg_id
  kms_key_arn     = local.kms_eks_arn

  kubernetes_version      = var.kubernetes_version
  cluster_log_types       = var.cluster_log_types
  node_groups             = var.node_groups
  cluster_addons          = var.cluster_addons
}

# --- RDS PostgreSQL ---
module "rds" {
  source = "../../../modules/rds-postgres"

  identifier          = "${var.name_prefix}-rds"
  aws_region          = var.aws_region
  environment         = var.environment
  vpc_id              = local.vpc_id
  subnet_ids          = local.database_subnet_ids
  security_group_ids  = [local.rds_sg_id]
  kms_key_arn         = local.kms_rds_arn

  engine_version   = var.db_engine_version
  instance_class   = var.db_instance_class
  multi_az         = var.environment == "prod"

  databases        = var.databases
  master_username  = var.db_master_username
  password_secret_arn = data.terraform_remote_state.security.outputs.secret_arns["db/appuser"]
}
