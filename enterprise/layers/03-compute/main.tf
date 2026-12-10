terraform {
  required_version = ">= 1.5"
  required_providers {
    google = {
      source  = "hashicorp/google"
      version = "~> 5.0"
    }
    google-beta = {
      source  = "hashicorp/google-beta"
      version = "~> 5.0"
    }
  }

  backend "gcs" {
    bucket = "enterprise-tfstate-compute"
    prefix = "compute"
  }
}

provider "google" {
  project = var.project_id
  region  = var.region
}

provider "google-beta" {
  project = var.project_id
  region  = var.region
}

# Remote state — read VPC + security outputs
data "terraform_remote_state" "networking" {
  backend = "gcs"
  config = {
    bucket = "enterprise-tfstate-networking"
    prefix = "networking"
  }
}

data "terraform_remote_state" "security" {
  backend = "gcs"
  config = {
    bucket = "enterprise-tfstate-security"
    prefix = "security"
  }
}

locals {
  vpc_name        = data.terraform_remote_state.networking.outputs.vpc_name
  gke_subnet_name = data.terraform_remote_state.networking.outputs.subnet_names["enterprise-gke-nodes"]
  kms_etcd_key    = data.terraform_remote_state.security.outputs.kms_key_ids["gke-etcd"]
  kms_db_key      = data.terraform_remote_state.security.outputs.kms_key_ids["cloud-sql-db"]
}

# --- GKE cluster (private, with Workload Identity) ---
module "gke" {
  source = "../../modules/gke-cluster"

  project_id   = var.project_id
  region       = var.region
  cluster_name = "${var.name_prefix}-gke"
  network      = local.vpc_name
  subnetwork   = local.gke_subnet_name

  pods_range_name     = "pods"
  services_range_name = "services"

  release_channel       = var.gke_release_channel
  min_master_version    = var.gke_min_master_version
  database_encryption_key = local.kms_etcd_key

  node_pools = var.node_pools

  labels = {
    managed_by  = "terraform"
    environment = var.environment
    layer       = "compute"
  }
}

# --- Cloud SQL (PostgreSQL, private IP) ---
module "cloud_sql" {
  source = "../../modules/cloud-sql"

  project_id  = var.project_id
  region      = var.region
  name_prefix = var.name_prefix
  environment = var.environment

  network          = local.vpc_name
  kms_key_name     = local.kms_db_key

  database_version    = var.db_version
  tier                = var.db_tier
  availability_type   = var.environment == "prod" ? "REGIONAL" : "ZONAL"

  databases = var.databases
  users     = var.db_users
}
