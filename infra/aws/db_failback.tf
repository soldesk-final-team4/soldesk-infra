# Created during a normal infrastructure deployment, attached only during failback.
# Do not attach this group to the normal RDS primary in modules/rds/main.tf.
resource "aws_db_parameter_group" "rds_recovery" {
  count       = var.enable_mysql_replica ? 1 : 0
  name        = "sol-rds-mysql84-failback"
  family      = "mysql8.4"
  description = "Isolated RDS recovery and reverse CDC"

  parameter {
    name         = "replicate-wild-do-table"
    value        = "soldining.%"
    apply_method = "immediate"
  }

  parameter {
    name         = "read_only"
    value        = "1"
    apply_method = "immediate"
  }

  tags = {
    Name    = "sol-rds-mysql84-failback"
    Project = "SOL-Dining"
  }
}

output "rds_recovery_parameter_group_name" {
  value = one(aws_db_parameter_group.rds_recovery[*].name)
}
