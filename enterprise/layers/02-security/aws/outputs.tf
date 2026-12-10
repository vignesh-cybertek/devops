output "kms_key_arns" {
  value = { for k, key in aws_kms_key.keys : k => key.arn }
}

output "eks_oidc_provider_arn" {
  value = aws_iam_openid_connect_provider.eks.arn
}

output "workload_role_arns" {
  value = { for k, role in aws_iam_role.workload_roles : k => role.arn }
}

output "secret_arns" {
  value = { for k, s in aws_secretsmanager_secret.secrets : k => s.arn }
}

output "cicd_role_arn" {
  value = aws_iam_role.cicd.arn
}
