# dev — layer-specific overrides

# 00-foundation
billing_account_id = "XXXXXX-XXXXXX-XXXXXX"
folder_id          = "folders/123456789"

# 03-compute
node_pools = {
  "general" = {
    machine_type   = "e2-standard-2"
    min_node_count = 1
    max_node_count = 3
  }
}

db_tier = "db-f1-micro"
