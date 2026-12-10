output "vpc_id"              { value = module.vpc.vpc_id }
output "vpc_cidr"            { value = module.vpc.vpc_cidr_block }
output "private_subnet_ids"  { value = module.vpc.private_subnets }
output "public_subnet_ids"   { value = module.vpc.public_subnets }
output "database_subnet_ids" { value = module.vpc.database_subnets }
output "database_subnet_group_name" { value = module.vpc.database_subnet_group_name }
output "eks_node_sg_id"      { value = aws_security_group.eks_nodes.id }
output "rds_sg_id"           { value = aws_security_group.rds.id }
