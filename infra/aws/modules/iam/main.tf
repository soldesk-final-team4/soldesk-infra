#------------------------------------------------------------------------------
# Bastion IAM Role
#------------------------------------------------------------------------------

resource "aws_iam_role" "bastion" {
  name = "SOL-bastion-Role"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"

    Statement = [
      {
        Effect = "Allow"

        Principal = {
          Service = "ec2.amazonaws.com"
        }

        Action = "sts:AssumeRole"
      }
    ]
  })

  tags = {
    Name    = "SOL-bastion-Role"
    Project = "Soldesk"
  }
}


#------------------------------------------------------------------------------
# Bastion SSM Managed Policy 연결
#------------------------------------------------------------------------------

resource "aws_iam_role_policy_attachment" "bastion_ssm" {
  role = aws_iam_role.bastion.name

  policy_arn = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
}


#------------------------------------------------------------------------------
# Bastion Secrets Manager 조회 권한
#------------------------------------------------------------------------------

resource "aws_iam_role_policy" "bastion_rds_secret" {
  name = "SOL-bastion-rds-secret-policy"
  role = aws_iam_role.bastion.name

  policy = jsonencode({
    Version = "2012-10-17"

    Statement = [
      {
        Sid    = "AllowRDSSecretRead"
        Effect = "Allow"

        Action = [
          "secretsmanager:GetSecretValue"
        ]

        Resource = var.bastion_rds_secret_arn
      }
    ]
  })
}


#------------------------------------------------------------------------------
# Bastion Instance Profile
#------------------------------------------------------------------------------

resource "aws_iam_instance_profile" "bastion" {
  name = "SOL-bastion-instance-profile"
  role = aws_iam_role.bastion.name

  tags = {
    Name    = "SOL-bastion-instance-profile"
    Project = "Soldesk"
  }
}

#------------------------------------------------------------------------------
# Bastion RDS WAS Application Secret 권한
#------------------------------------------------------------------------------

resource "aws_iam_role_policy" "bastion_rds_app_secret" {
  name = "SOL-bastion-rds-app-secret-policy"
  role = aws_iam_role.bastion.name

  policy = jsonencode({
    Version = "2012-10-17"

    Statement = [
      {
        Sid    = "ManagePrimaryAppCredential"
        Effect = "Allow"

        Action = [
          "secretsmanager:GetSecretValue",
          "secretsmanager:ListSecretVersionIds",
          "secretsmanager:PutSecretValue"
        ]

        Resource = var.bastion_rds_app_secret_arn
      }
    ]
  })
}
