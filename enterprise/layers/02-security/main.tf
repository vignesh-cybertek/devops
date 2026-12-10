terraform {
  required_version = ">= 1.5"
  required_providers {
    google = {
      source  = "hashicorp/google"
      version = "~> 5.0"
    }
  }

  backend "gcs" {
    bucket = "enterprise-tfstate-security"
    prefix = "security"
  }
}

provider "google" {
  project = var.project_id
  region  = var.region
}

# --- KMS key ring + keys ---
resource "google_kms_key_ring" "enterprise" {
  name     = "${var.name_prefix}-keyring"
  location = var.region
}

resource "google_kms_crypto_key" "keys" {
  for_each = var.kms_keys

  name            = each.key
  key_ring        = google_kms_key_ring.enterprise.id
  rotation_period = each.value.rotation_period
  purpose         = each.value.purpose

  lifecycle {
    prevent_destroy = true
  }
}

# --- Workload Identity service accounts ---
resource "google_service_account" "workload_sas" {
  for_each = var.workload_service_accounts

  account_id   = each.key
  display_name = each.value.display_name
  description  = each.value.description
}

# Bind each SA to its declared IAM roles
resource "google_project_iam_member" "workload_sa_roles" {
  for_each = {
    for binding in flatten([
      for sa_key, sa in var.workload_service_accounts : [
        for role in sa.roles : {
          key  = "${sa_key}/${role}"
          sa   = sa_key
          role = role
        }
      ]
    ]) : binding.key => binding
  }

  project = var.project_id
  role    = each.value.role
  member  = "serviceAccount:${google_service_account.workload_sas[each.value.sa].email}"
}

# Allow Kubernetes service accounts to impersonate GCP SAs (Workload Identity)
resource "google_service_account_iam_member" "workload_identity_bindings" {
  for_each = {
    for binding in flatten([
      for sa_key, sa in var.workload_service_accounts : [
        for ksa in sa.kubernetes_service_accounts : {
          key      = "${sa_key}/${ksa.namespace}/${ksa.name}"
          sa       = sa_key
          ksa_ns   = ksa.namespace
          ksa_name = ksa.name
        }
      ]
    ]) : binding.key => binding
  }

  service_account_id = google_service_account.workload_sas[each.value.sa].name
  role               = "roles/iam.workloadIdentityUser"
  member             = "serviceAccount:${var.project_id}.svc.id.goog[${each.value.ksa_ns}/${each.value.ksa_name}]"
}

# --- Secret Manager secrets ---
resource "google_secret_manager_secret" "secrets" {
  for_each = var.secrets

  secret_id = each.key

  replication {
    user_managed {
      replicas {
        location = var.region
      }
    }
  }

  labels = {
    managed_by  = "terraform"
    environment = var.environment
  }
}

# Grant secret accessors
resource "google_secret_manager_secret_iam_member" "secret_access" {
  for_each = {
    for binding in flatten([
      for secret_key, secret in var.secrets : [
        for accessor in secret.accessors : {
          key        = "${secret_key}/${accessor}"
          secret_key = secret_key
          member     = accessor
        }
      ]
    ]) : binding.key => binding
  }

  secret_id = google_secret_manager_secret.secrets[each.value.secret_key].id
  role      = "roles/secretmanager.secretAccessor"
  member    = each.value.member
}
