output "instance_id" {
  value = aws_instance.this.id
}

output "private_ip" {
  value = aws_instance.this.private_ip
}

output "security_group_id" {
  value = aws_security_group.this.id
}

output "admin_secret_arn" {
  value = aws_secretsmanager_secret.admin.arn
}

output "replication_secret_arn" {
  description = "Replication account Secret ARN"
  value       = aws_secretsmanager_secret.replication.arn
}

output "app_secret_arn" {
  description = "EC2 MySQL application Secret ARN"
  value       = aws_secretsmanager_secret.replica_app.arn
}

output "reverse_replication_secret_arn" {
  value = aws_secretsmanager_secret.reverse_replication.arn
}
