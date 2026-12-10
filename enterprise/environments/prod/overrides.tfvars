billing_account_id = "XXXXXX-XXXXXX-XXXXXX"
folder_id          = "folders/987654321"

node_pools = {
  "general" = {
    machine_type   = "e2-standard-8"
    min_node_count = 3
    max_node_count = 20
  }
  "spot" = {
    machine_type   = "e2-standard-8"
    min_node_count = 0
    max_node_count = 50
    spot           = true
    labels         = { "workload-type" = "batch" }
    taints = [{
      key    = "workload-type"
      value  = "batch"
      effect = "NO_SCHEDULE"
    }]
  }
}

db_tier             = "db-custom-8-30720"
gke_release_channel = "STABLE"
