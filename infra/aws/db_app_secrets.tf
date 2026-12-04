#------------------------------------------------------------------------------
# RDS MySQL WAS Application Secret
# RDS WAS 전용 Secret 생성
#------------------------------------------------------------------------------

resource "aws_secretsmanager_secret" "primary_app" {
  name_prefix             = "soldesk/mysql/primary-app-"
  description             = "WAS application credential for RDS MySQL"
  recovery_window_in_days = 7

  tags = {
    Name    = "${var.name_prefix}-MySQL-Primary-App-Secret"
    Project = "SOL-Dining"
  }
}
