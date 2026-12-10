output "endpoint"        { value = aws_db_instance.primary.endpoint; sensitive = true }
output "port"            { value = aws_db_instance.primary.port }
output "instance_id"     { value = aws_db_instance.primary.identifier }
output "db_name"         { value = aws_db_instance.primary.db_name }
