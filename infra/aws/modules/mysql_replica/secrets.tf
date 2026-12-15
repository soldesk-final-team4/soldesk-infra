# Terraform manages only secret metadata; EC2 initializes the value at runtime.
resource "aws_secretsmanager_secret" "admin" {
  name_prefix             = "SOL/mysql/replica-"
  description             = "EC2 MySQL replica root credential (not the RDS master secret)"
  recovery_window_in_days = 7

  tags = {
    Name = "${var.name_prefix}-MySQL-Replica-Admin-Secret"
  }
}

resource "aws_iam_role" "secrets" {
  name = "${var.name_prefix}-MySQL-Replica-Role"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "ec2.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })
}

resource "aws_iam_role_policy" "secrets" {
  name = "${var.name_prefix}-MySQL-Replica-Secret-Policy"
  role = aws_iam_role.secrets.name

  policy = jsonencode({
    Version = "2012-10-17"

    Statement = [
      {
        Sid    = "ReplicaAndReplicationSecrets"
        Effect = "Allow"

        Action = [
          "secretsmanager:GetSecretValue",
          "secretsmanager:ListSecretVersionIds",
          "secretsmanager:PutSecretValue"
        ]

        Resource = [
          aws_secretsmanager_secret.admin.arn,
          aws_secretsmanager_secret.replication.arn,
          aws_secretsmanager_secret.replica_app.arn,
          aws_secretsmanager_secret.reverse_replication.arn
        ]
      },
      {
        Sid    = "ReadRDSAdminSecret"
        Effect = "Allow"

        Action = [
          "secretsmanager:GetSecretValue"
        ]

        Resource = var.rds_admin_secret_arn
      },
      {
        Sid      = "VerifyRDSAppSecretForFailback"
        Effect   = "Allow"
        Action   = ["secretsmanager:GetSecretValue"]
        Resource = var.rds_app_secret_arn
      }
    ]
  })
}

resource "aws_iam_instance_profile" "secrets" {
  name = "${var.name_prefix}-MySQL-Replica-InstanceProfile"
  role = aws_iam_role.secrets.name
}

#------------------------------------------------------------------------------
# MySQL Replica EC2 SSM 접근 권한
#------------------------------------------------------------------------------

resource "aws_iam_role_policy_attachment" "replica_ssm" {
  role       = aws_iam_role.secrets.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
}



#------------------------------------------------------------------------------
# RDS → EC2 MySQL 복제 전용 Secret
#------------------------------------------------------------------------------

resource "aws_secretsmanager_secret" "replication" {
  name_prefix             = "SOL/mysql/repl-link-"
  description             = "MySQL replication account credential"
  recovery_window_in_days = 7

  tags = {
    Name = "${var.name_prefix}-MySQL-Replication-Secret"
  }
}



#------------------------------------------------------------------------------
# EC2 MySQL WAS Application Secret
# EC2 MySQL WAS 전용 Secret 생성
#------------------------------------------------------------------------------

resource "aws_secretsmanager_secret" "replica_app" {
  name_prefix             = "SOL/mysql/replica-app-"
  description             = "WAS application credential for EC2 MySQL"
  recovery_window_in_days = 7

  tags = {
    Name    = "${var.name_prefix}-MySQL-Replica-App-Secret"
    Project = "SOL-Dining"
  }
}

#------------------------------------------------------------------------------
# EC2 → RDS Reverse Replication Secret
# 역방향(EC2 → RDS) CDC를 위한 Secret 생성
#------------------------------------------------------------------------------

resource "aws_secretsmanager_secret" "reverse_replication" {
  name_prefix = "SOL/mysql/reverse-repl-"

  description = "EC2 to RDS reverse replication credential"

  recovery_window_in_days = 7

  tags = {
    Name = "${var.name_prefix}-MySQL-Reverse-Replication-Secret"
  }
}
