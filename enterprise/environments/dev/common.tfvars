# dev environment — values shared across all layers
# Apply per layer: terraform -chdir=layers/<layer> apply -var-file=../../environments/dev/common.tfvars

project_id   = "my-enterprise-dev"
project_name = "Enterprise Dev"
region       = "us-central1"
environment  = "dev"
name_prefix  = "enterprise-dev"

labels = {
  team       = "platform"
  cost_center = "eng"
}
