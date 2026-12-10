output "cluster_name"     { value = aws_eks_cluster.primary.name }
output "cluster_endpoint" { value = aws_eks_cluster.primary.endpoint; sensitive = true }
output "cluster_ca"       { value = aws_eks_cluster.primary.certificate_authority[0].data; sensitive = true }
output "oidc_issuer_url"  { value = aws_eks_cluster.primary.identity[0].oidc[0].issuer }
output "oidc_thumbprint"  { value = data.tls_certificate.eks_oidc.certificates[0].sha1_fingerprint }
output "node_role_arn"    { value = aws_iam_role.node.arn }
