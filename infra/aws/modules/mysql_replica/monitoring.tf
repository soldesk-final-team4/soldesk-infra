resource "aws_iam_role_policy" "monitoring" {
  name = "${var.name_prefix}-MySQL-Replica-Monitoring-Policy"
  role = aws_iam_role.secrets.name

  policy = jsonencode({
    Version = "2012-10-17"

    Statement = [
      {
        Sid      = "PublishDatabaseMetrics"
        Effect   = "Allow"
        Action   = ["cloudwatch:PutMetricData"]
        Resource = "*"

        Condition = {
          StringEquals = {
            "cloudwatch:namespace" = "SOL-Dining/Database"
          }
        }
      },
      {
        Sid      = "ReadRDSInstanceStatus"
        Effect   = "Allow"
        Action   = ["rds:DescribeDBInstances"]
        Resource = var.rds_instance_arn
      },
      {
        Sid      = "ReadDatabaseFailoverState"
        Effect   = "Allow"
        Action   = ["ssm:GetParameter"]
        Resource = var.db_failover_parameter_arn
      }
    ]
  })
}
