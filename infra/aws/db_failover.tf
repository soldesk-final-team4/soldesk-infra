# Runtime DB routing state. Terraform creates the initial value only.
resource "aws_ssm_parameter" "db_failover_state" {
  name        = "/soldesk/db/failover-state"
  description = "Active application DB and failover state"
  type        = "String"
  value       = jsonencode({
    state      = "NORMAL"
    secret_arn = aws_secretsmanager_secret.primary_app.arn
  })

  lifecycle {
    ignore_changes = [value]
  }
}

# No inbound/outbound rules. Used exclusively to fence the old primary.
resource "aws_security_group" "rds_quarantine" {
  name        = "${var.name_prefix}-RDS-Quarantine-SG"
  description = "Isolate the former RDS primary during failover"
  vpc_id      = module.network.vpc_id
  ingress     = []
  egress      = []

  tags = {
    Name    = "${var.name_prefix}-RDS-Quarantine-SG"
    Project = "SOL-Dining"
  }
}

output "db_failover_state_parameter_name" {
  value = aws_ssm_parameter.db_failover_state.name
}

output "rds_quarantine_security_group_id" {
  value = aws_security_group.rds_quarantine.id
}
