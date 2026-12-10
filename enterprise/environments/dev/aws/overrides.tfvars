# environments/dev/aws/overrides.tfvars — dev-specific sizing

node_groups = {
  general = {
    instance_types = ["t3.large"]
    min_size       = 1
    max_size       = 3
    desired_size   = 1
  }
}

db_instance_class = "db.t4g.micro"

# Single NAT gateway saves cost in dev
# (set via vpc module's single_nat_gateway; handled by name_prefix env)
