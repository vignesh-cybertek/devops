variable "name"        { type = string }
variable "cidr"        { type = string }
variable "aws_region"  { type = string }
variable "environment" { type = string }
variable "azs"         { type = list(string) }

variable "public_subnets"   { type = list(string) }
variable "private_subnets"  { type = list(string) }
variable "database_subnets" { type = list(string) }

variable "enable_nat_gateway"   { type = bool; default = true }
variable "single_nat_gateway"   { type = bool; default = false }
variable "enable_dns_hostnames" { type = bool; default = true }
variable "enable_dns_support"   { type = bool; default = true }

variable "private_subnet_tags"  { type = map(string); default = {} }
variable "public_subnet_tags"   { type = map(string); default = {} }
