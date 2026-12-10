# environments/dev/aws/common.tfvars
aws_region  = "us-east-1"
environment = "dev"
name_prefix = "enterprise-dev"

tags = {
  Team       = "platform"
  CostCenter = "eng"
}
