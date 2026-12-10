node_groups = {
  general = {
    instance_types = ["m6i.2xlarge"]
    min_size       = 3
    max_size       = 20
    desired_size   = 3
  }
  spot = {
    instance_types = ["m6i.2xlarge", "m5.2xlarge"]
    capacity_type  = "SPOT"
    min_size       = 0
    max_size       = 50
    desired_size   = 0
    labels         = { "workload-type" = "batch" }
    taints = [{
      key    = "workload-type"
      value  = "batch"
      effect = "NO_SCHEDULE"
    }]
  }
}

db_instance_class  = "db.r6g.xlarge"
kubernetes_version = "1.30"
