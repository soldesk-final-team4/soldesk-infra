# Optional automation: only armed by successful CI/CD with explicit risk acceptance.
variable "enable_db_auto_failover" {
  type    = bool
  default = false
}

variable "db_auto_failover_github_repository" {
  type    = string
  default = "soldesk-final-team4/soldesk-infra"

  validation {
    condition     = can(regex("^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$", var.db_auto_failover_github_repository))
    error_message = "Expected owner/repository."
  }
}

locals {
  db_auto_enabled = var.enable_db_auto_failover && var.enable_mysql_replica
  db_auto_name    = "${var.name_prefix}-db-auto-failover"
}

resource "aws_dynamodb_table" "db_auto_failover" {
  count        = local.db_auto_enabled ? 1 : 0
  name         = local.db_auto_name
  billing_mode = "PAY_PER_REQUEST"
  hash_key     = "id"

  attribute {
    name = "id"
    type = "S"
  }
}

# Metadata only: the CI job writes the credential value via AWS CLI, not Terraform.
resource "aws_secretsmanager_secret" "db_auto_github" {
  count                   = local.db_auto_enabled ? 1 : 0
  name_prefix             = "soldesk/db-auto-failover/github-"
  recovery_window_in_days = 0
}

resource "aws_cloudwatch_log_group" "db_auto_failover" {
  count             = local.db_auto_enabled ? 1 : 0
  name              = "/aws/lambda/${local.db_auto_name}"
  retention_in_days = 7
}

resource "aws_iam_role" "db_auto_failover" {
  count = local.db_auto_enabled ? 1 : 0
  name  = "${local.db_auto_name}-role"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Action    = "sts:AssumeRole"
      Principal = { Service = "lambda.amazonaws.com" }
    }]
  })
}

resource "aws_iam_role_policy" "db_auto_failover" {
  count = local.db_auto_enabled ? 1 : 0
  name  = "${local.db_auto_name}-policy"
  role  = aws_iam_role.db_auto_failover[0].name
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect   = "Allow"
        Action   = ["dynamodb:GetItem", "dynamodb:UpdateItem"]
        Resource = aws_dynamodb_table.db_auto_failover[0].arn
      },
      {
        Effect   = "Allow"
        Action   = ["ssm:GetParameter"]
        Resource = aws_ssm_parameter.db_failover_state.arn
      },
      {
        Effect   = "Allow"
        Action   = ["rds:DescribeDBInstances"]
        Resource = module.rds.db_instance_arn
      },
      {
        Effect   = "Allow"
        Action   = ["cloudwatch:GetMetricStatistics"]
        Resource = "*"
      },
      {
        Effect   = "Allow"
        Action   = ["secretsmanager:GetSecretValue"]
        Resource = aws_secretsmanager_secret.db_auto_github[0].arn
      },
      {
        Effect   = "Allow"
        Action   = ["logs:CreateLogStream", "logs:PutLogEvents"]
        Resource = "${aws_cloudwatch_log_group.db_auto_failover[0].arn}:*"
      }
    ]
  })
}

data "archive_file" "db_auto_failover" {
  count       = local.db_auto_enabled ? 1 : 0
  type        = "zip"
  source_file = "${path.module}/../../functions/db_auto_failover/handler.py"
  output_path = "${path.module}/db-auto-failover.zip"
}

resource "aws_lambda_function" "db_auto_failover" {
  count            = local.db_auto_enabled ? 1 : 0
  function_name    = local.db_auto_name
  role             = aws_iam_role.db_auto_failover[0].arn
  runtime          = "python3.12"
  handler          = "handler.lambda_handler"
  filename         = data.archive_file.db_auto_failover[0].output_path
  source_code_hash = data.archive_file.db_auto_failover[0].output_base64sha256
  timeout          = 45
  memory_size      = 128

  environment {
    variables = {
      CONTROL_TABLE     = aws_dynamodb_table.db_auto_failover[0].name
      REPLICA_ID        = module.mysql_replica[0].instance_id
      STATE_PARAMETER   = aws_ssm_parameter.db_failover_state.name
      RDS_ID            = module.rds.db_instance_id
      RDS_APP_ARN       = aws_secretsmanager_secret.primary_app.arn
      TOKEN_SECRET_ARN  = aws_secretsmanager_secret.db_auto_github[0].arn
      GITHUB_REPOSITORY = var.db_auto_failover_github_repository
    }
  }

  depends_on = [aws_iam_role_policy.db_auto_failover, aws_cloudwatch_log_group.db_auto_failover]
}

# A periodic check handles sparse collector samples and does not rely on alarm edges.
resource "aws_cloudwatch_event_rule" "db_auto_failover" {
  count               = local.db_auto_enabled ? 1 : 0
  name                = local.db_auto_name
  schedule_expression = "rate(1 minute)"
}

resource "aws_lambda_permission" "db_auto_failover" {
  count         = local.db_auto_enabled ? 1 : 0
  statement_id  = "AllowEventBridge"
  action        = "lambda:InvokeFunction"
  function_name = aws_lambda_function.db_auto_failover[0].function_name
  principal     = "events.amazonaws.com"
  source_arn    = aws_cloudwatch_event_rule.db_auto_failover[0].arn
}

resource "aws_cloudwatch_event_target" "db_auto_failover" {
  count     = local.db_auto_enabled ? 1 : 0
  rule      = aws_cloudwatch_event_rule.db_auto_failover[0].name
  target_id = "db-auto-failover"
  arn       = aws_lambda_function.db_auto_failover[0].arn

  retry_policy {
    maximum_event_age_in_seconds = 60
    maximum_retry_attempts       = 0
  }

  depends_on = [aws_lambda_permission.db_auto_failover]
}

resource "aws_lambda_function_event_invoke_config" "db_auto_failover" {
  count                        = local.db_auto_enabled ? 1 : 0
  function_name                = aws_lambda_function.db_auto_failover[0].function_name
  maximum_event_age_in_seconds = 60
  maximum_retry_attempts       = 0
}

output "db_auto_failover_table" {
  value = one(aws_dynamodb_table.db_auto_failover[*].name)
}

output "db_auto_failover_token_secret_arn" {
  value = one(aws_secretsmanager_secret.db_auto_github[*].arn)
}
