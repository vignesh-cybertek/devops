variable "project_id"       { type = string }
variable "region"           { type = string }
variable "name_prefix"      { type = string }
variable "environment"      { type = string }
variable "network"          { type = string }
variable "kms_key_name"     { type = string }

variable "database_version" {
  type    = string
  default = "POSTGRES_16"
}

variable "tier" {
  type    = string
  default = "db-custom-2-7680"
}

variable "availability_type" {
  type    = string
  default = "ZONAL"
}

variable "databases" {
  type    = list(string)
  default = ["appdb"]
}

variable "users" {
  type = map(object({
    password_secret = string
  }))
  default = {}
}
