variable "identifier"           { type = string }
variable "aws_region"           { type = string }
variable "environment"          { type = string }
variable "vpc_id"               { type = string }
variable "subnet_ids"           { type = list(string) }
variable "security_group_ids"   { type = list(string) }
variable "kms_key_arn"          { type = string }
variable "password_secret_arn"  { type = string }
variable "master_username"      { type = string; default = "appuser" }
variable "engine_version"       { type = string; default = "16.2" }
variable "instance_class"       { type = string; default = "db.t4g.medium" }
variable "allocated_storage"    { type = number; default = 100 }
variable "multi_az"             { type = bool; default = false }
variable "databases"            { type = list(string); default = ["appdb"] }
