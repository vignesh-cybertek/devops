resource "google_sql_database_instance" "primary" {
  name             = "${var.name_prefix}-sql-${var.environment}"
  database_version = var.database_version
  region           = var.region
  project          = var.project_id

  encryption_key_name = var.kms_key_name

  settings {
    tier              = var.tier
    availability_type = var.availability_type
    disk_autoresize   = true
    disk_type         = "PD_SSD"

    ip_configuration {
      ipv4_enabled    = false
      private_network = "projects/${var.project_id}/global/networks/${var.network}"
      require_ssl     = true
    }

    backup_configuration {
      enabled                        = true
      binary_log_enabled             = false
      point_in_time_recovery_enabled = true
      start_time                     = "03:00"
      transaction_log_retention_days = 7
      backup_retention_settings {
        retained_backups = 30
      }
    }

    maintenance_window {
      day          = 7
      hour         = 4
      update_track = "stable"
    }

    database_flags {
      name  = "log_min_duration_statement"
      value = "1000"
    }

    insights_config {
      query_insights_enabled  = true
      query_string_length     = 1024
      record_application_tags = true
      record_client_address   = false
    }
  }

  deletion_protection = var.environment == "prod"
}

resource "google_sql_database" "databases" {
  for_each = toset(var.databases)

  name     = each.key
  instance = google_sql_database_instance.primary.name
  project  = var.project_id
}

resource "google_sql_user" "users" {
  for_each = var.users

  name     = each.key
  instance = google_sql_database_instance.primary.name
  project  = var.project_id

  # Passwords are stored in Secret Manager; retrieved here via data source
  password = data.google_secret_manager_secret_version.db_passwords[each.key].secret_data
}

data "google_secret_manager_secret_version" "db_passwords" {
  for_each = var.users

  secret = each.value.password_secret
}
