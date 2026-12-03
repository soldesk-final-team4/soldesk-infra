# Terraform manages only secret metadata; EC2 initializes the value at runtime.
resource "aws_secretsmanager_secret" "admin" {
  name_prefix             = "soldesk/mysql/replica-"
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
    Statement = [{
      Effect = "Allow"
      Action = [
        "secretsmanager:GetSecretValue",
        "secretsmanager:ListSecretVersionIds",
        "secretsmanager:PutSecretValue"
      ]
      Resource = aws_secretsmanager_secret.admin.arn
    }]
  })
}

resource "aws_iam_instance_profile" "secrets" {
  name = "${var.name_prefix}-MySQL-Replica-InstanceProfile"
  role = aws_iam_role.secrets.name
}
