output "tfstate_bucket_names" {
  description = "S3 bucket names for Terraform remote state"
  value       = { for k, b in aws_s3_bucket.tfstate : k => b.id }
}

output "tfstate_kms_key_arn" {
  description = "KMS key ARN used to encrypt state buckets"
  value       = aws_kms_key.tfstate.arn
}

output "dynamodb_lock_table" {
  description = "DynamoDB table name used for state locking"
  value       = aws_dynamodb_table.tfstate_lock.name
}

output "cloudtrail_name" {
  description = "CloudTrail trail name"
  value       = aws_cloudtrail.enterprise.name
}

output "account_id" {
  description = "AWS account ID"
  value       = data.aws_caller_identity.current.account_id
}
