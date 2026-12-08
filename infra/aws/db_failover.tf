# Runtime DB routing state. Terraform creates the initial value only.
resource "aws_ssm_parameter" "db_failover_state" {
  name        = "/soldesk/db/failover-state"
  description = "Active application DB and failover state"
  type        = "String"

  value = jsonencode({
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

#------------------------------------------------------------------------------
# RDS Recovery Security Group
#------------------------------------------------------------------------------

resource "aws_security_group" "rds_recovery" {
  count = var.enable_mysql_replica ? 1 : 0

  name        = "${var.name_prefix}-RDS-Recovery-SG"
  description = "RDS isolated recovery and reverse CDC"
  vpc_id      = module.network.vpc_id

  tags = {
    Name    = "${var.name_prefix}-RDS-Recovery-SG"
    Project = "SOL-Dining"
  }
}


# EC2에서 RDS로 초기 데이터 적재 및 복구 작업
resource "aws_vpc_security_group_ingress_rule" "recovery_from_ec2" {
  count = var.enable_mysql_replica ? 1 : 0

  security_group_id = aws_security_group.rds_recovery[0].id

  referenced_security_group_id = (
    module.mysql_replica[0].security_group_id
  )

  ip_protocol = "tcp"
  from_port   = 3306
  to_port     = 3306
}


# RDS에서 EC2로 역방향 CDC 연결
resource "aws_vpc_security_group_egress_rule" "recovery_to_ec2" {
  count = var.enable_mysql_replica ? 1 : 0

  security_group_id = aws_security_group.rds_recovery[0].id

  referenced_security_group_id = (
    module.mysql_replica[0].security_group_id
  )

  ip_protocol = "tcp"
  from_port   = 3306
  to_port     = 3306
}


# EC2에서 RDS의 복제 요청 허용
resource "aws_vpc_security_group_ingress_rule" "ec2_from_recovery" {
  count = var.enable_mysql_replica ? 1 : 0

  security_group_id = (
    module.mysql_replica[0].security_group_id
  )

  referenced_security_group_id = (
    aws_security_group.rds_recovery[0].id
  )

  ip_protocol = "tcp"
  from_port   = 3306
  to_port     = 3306
}


# EC2에서 RDS 복구 작업 허용
resource "aws_vpc_security_group_egress_rule" "ec2_to_recovery" {
  count = var.enable_mysql_replica ? 1 : 0

  security_group_id = (
    module.mysql_replica[0].security_group_id
  )

  referenced_security_group_id = (
    aws_security_group.rds_recovery[0].id
  )

  ip_protocol = "tcp"
  from_port   = 3306
  to_port     = 3306
}



output "db_failover_state_parameter_name" {
  value = aws_ssm_parameter.db_failover_state.name
}

output "rds_quarantine_security_group_id" {
  value = aws_security_group.rds_quarantine.id
}

output "rds_recovery_security_group_id" {
  value = one(aws_security_group.rds_recovery[*].id)
}
