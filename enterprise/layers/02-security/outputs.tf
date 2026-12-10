output "kms_key_ring_id" {
  description = "KMS key ring ID"
  value       = google_kms_key_ring.enterprise.id
}

output "kms_key_ids" {
  description = "Map of key name → KMS crypto key ID"
  value       = { for k, key in google_kms_crypto_key.keys : k => key.id }
}

output "workload_sa_emails" {
  description = "Map of SA key → service account email"
  value       = { for k, sa in google_service_account.workload_sas : k => sa.email }
}

output "secret_ids" {
  description = "Map of secret name → Secret Manager resource ID"
  value       = { for k, s in google_secret_manager_secret.secrets : k => s.id }
}
