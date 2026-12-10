variable "aws_region"   { type = string; default = "us-east-1" }
variable "environment"  { type = string }
variable "name_prefix"  { type = string }
variable "tags"         { type = map(string); default = {} }

variable "vpc_cidr" {
  type    = string
  default = "10.0.0.0/16"
}

variable "availability_zones" {
  type    = list(string)
  default = ["us-east-1a", "us-east-1b", "us-east-1c"]
}

variable "public_subnets" {
  type    = list(string)
  default = ["10.0.0.0/24", "10.0.1.0/24", "10.0.2.0/24"]
}

variable "private_subnets" {
  type    = list(string)
  default = ["10.0.10.0/22", "10.0.14.0/22", "10.0.18.0/22"]
}

variable "database_subnets" {
  type    = list(string)
  default = ["10.0.40.0/24", "10.0.41.0/24", "10.0.42.0/24"]
}
