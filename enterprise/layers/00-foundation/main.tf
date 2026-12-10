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
    bucket = "enterprise-tfstate-foundation"
    prefix = "foundation"
  }
}

provider "google" {
  project = var.project_id
  region  = var.region
}

# Enable required APIs
resource "google_project_service" "apis" {
  for_each = toset(var.enabled_apis)

  project            = var.project_id
  service            = each.value
  disable_on_destroy = false
}

# Project-level labels
resource "google_project" "this" {
  name            = var.project_name
  project_id      = var.project_id
  billing_account = var.billing_account_id
  folder_id       = var.folder_id

  labels = merge(var.labels, {
    managed_by  = "terraform"
    environment = var.environment
    layer       = "foundation"
  })
}

# Audit log config — capture all admin + data access events
resource "google_project_iam_audit_config" "default" {
  project = var.project_id
  service = "allServices"

  audit_log_config {
    log_type = "ADMIN_READ"
  }
  audit_log_config {
    log_type = "DATA_WRITE"
  }
  audit_log_config {
    log_type = "DATA_READ"
  }
}

# Shared GCS bucket for Terraform remote state (bootstrap-only, created manually first)
resource "google_storage_bucket" "tfstate" {
  for_each = toset(var.tfstate_buckets)

  name          = each.value
  location      = var.region
  force_destroy = false

  versioning {
    enabled = true
  }

  lifecycle_rule {
    action {
      type = "Delete"
    }
    condition {
      num_newer_versions = 10
    }
  }

  uniform_bucket_level_access = true

  labels = {
    managed_by = "terraform"
    purpose    = "tfstate"
  }
}
