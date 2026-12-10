output "project_id" {
  description = "GCP project ID"
  value       = google_project.this.project_id
}

output "project_number" {
  description = "GCP project number"
  value       = google_project.this.number
}

output "enabled_apis" {
  description = "APIs enabled on the project"
  value       = [for svc in google_project_service.apis : svc.service]
}

output "tfstate_bucket_names" {
  description = "GCS bucket names for Terraform remote state"
  value       = { for k, b in google_storage_bucket.tfstate : k => b.name }
}
