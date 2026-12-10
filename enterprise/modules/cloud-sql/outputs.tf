output "instance_name" {
  value = google_sql_database_instance.primary.name
}

output "private_ip_address" {
  value     = google_sql_database_instance.primary.private_ip_address
  sensitive = true
}

output "connection_name" {
  value = google_sql_database_instance.primary.connection_name
}

output "database_names" {
  value = [for db in google_sql_database.databases : db.name]
}
