output "eks_cluster_name"     { value = module.eks.cluster_name }
output "eks_cluster_endpoint" { value = module.eks.cluster_endpoint; sensitive = true }
output "eks_cluster_ca"       { value = module.eks.cluster_ca; sensitive = true }
output "eks_oidc_issuer_url"  { value = module.eks.oidc_issuer_url }
output "rds_endpoint"         { value = module.rds.endpoint; sensitive = true }
output "rds_port"             { value = module.rds.port }
