# Admin-managed deploy permissions. The main CI role cannot grant these to itself.
# This stage has its own backend and is not destroyed by the daily AWS root destroy.
variable "db_auto_failover_name_prefix" {
  type    = string
  default = "SOL"
}

data "aws_caller_identity" "db_auto_failover" {}

locals {
  db_auto_ci_name    = "${var.db_auto_failover_name_prefix}-db-auto-failover"
  db_auto_ci_account = data.aws_caller_identity.db_auto_failover.account_id
  db_auto_ci_region  = "ap-northeast-2" # existing ci-access provider region
  db_auto_ci_lambda  = "arn:aws:lambda:${local.db_auto_ci_region}:${local.db_auto_ci_account}:function:${local.db_auto_ci_name}"
  db_auto_ci_role    = "arn:aws:iam::${local.db_auto_ci_account}:role/${local.db_auto_ci_name}-role"
  db_auto_ci_table   = "arn:aws:dynamodb:${local.db_auto_ci_region}:${local.db_auto_ci_account}:table/${local.db_auto_ci_name}"
  db_auto_ci_rule    = "arn:aws:events:${local.db_auto_ci_region}:${local.db_auto_ci_account}:rule/${local.db_auto_ci_name}"
  db_auto_ci_secret  = "arn:aws:secretsmanager:${local.db_auto_ci_region}:${local.db_auto_ci_account}:secret:soldesk/db-auto-failover/github-*"
  db_auto_ci_log     = "arn:aws:logs:${local.db_auto_ci_region}:${local.db_auto_ci_account}:log-group:/aws/lambda/${local.db_auto_ci_name}"
}

resource "aws_iam_policy" "db_auto_failover" {
  name        = "GitHubActions-DB-AutoFailover-Policy"
  description = "Manage only SOL DB auto failover resources and control item"
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect = "Allow"
        Action = [
          "iam:CreateRole", "iam:GetRole", "iam:DeleteRole", "iam:UpdateAssumeRolePolicy",
          "iam:UpdateRole", "iam:TagRole", "iam:UntagRole", "iam:ListRoleTags",
          "iam:ListRolePolicies", "iam:ListAttachedRolePolicies", "iam:PutRolePolicy",
          "iam:GetRolePolicy", "iam:DeleteRolePolicy", "iam:ListInstanceProfilesForRole"
        ]
        Resource = local.db_auto_ci_role
      },
      {
        Effect   = "Allow"
        Action   = "iam:PassRole"
        Resource = local.db_auto_ci_role
        Condition = {
          StringEquals = { "iam:PassedToService" = "lambda.amazonaws.com" }
        }
      },
      {
        Effect = "Allow"
        Action = [
          "lambda:CreateFunction", "lambda:DeleteFunction", "lambda:GetFunction",
          "lambda:GetFunctionConfiguration", "lambda:UpdateFunctionCode",
          "lambda:UpdateFunctionConfiguration", "lambda:AddPermission", "lambda:RemovePermission",
          "lambda:GetPolicy", "lambda:ListVersionsByFunction", "lambda:ListTags",
          "lambda:TagResource", "lambda:UntagResource", "lambda:GetFunctionConcurrency",
          "lambda:GetFunctionCodeSigningConfig", "lambda:GetRuntimeManagementConfig",
          "lambda:GetFunctionEventInvokeConfig", "lambda:PutFunctionEventInvokeConfig",
          "lambda:UpdateFunctionEventInvokeConfig", "lambda:DeleteFunctionEventInvokeConfig"
        ]
        Resource = [local.db_auto_ci_lambda, "${local.db_auto_ci_lambda}:*"]
      },
      {
        Effect = "Allow"
        Action = [
          "dynamodb:CreateTable", "dynamodb:DeleteTable", "dynamodb:UpdateTable",
          "dynamodb:DescribeTable", "dynamodb:DescribeTimeToLive", "dynamodb:DescribeContinuousBackups",
          "dynamodb:DescribeContributorInsights", "dynamodb:DescribeKinesisStreamingDestination",
          "dynamodb:DescribeTableReplicaAutoScaling", "dynamodb:ListTagsOfResource",
          "dynamodb:TagResource", "dynamodb:UntagResource", "dynamodb:GetItem",
          "dynamodb:PutItem", "dynamodb:UpdateItem", "dynamodb:DeleteItem"
        ]
        Resource = local.db_auto_ci_table
      },
      {
        Effect = "Allow"
        Action = [
          "events:PutRule", "events:DeleteRule", "events:DescribeRule", "events:PutTargets",
          "events:RemoveTargets", "events:ListTargetsByRule", "events:TagResource",
          "events:UntagResource", "events:ListTagsForResource"
        ]
        Resource = local.db_auto_ci_rule
      },
      {
        Effect = "Allow"
        Action = [
          "secretsmanager:CreateSecret", "secretsmanager:DeleteSecret", "secretsmanager:DescribeSecret",
          "secretsmanager:UpdateSecret", "secretsmanager:GetResourcePolicy", "secretsmanager:ListSecretVersionIds",
          "secretsmanager:PutSecretValue", "secretsmanager:TagResource", "secretsmanager:UntagResource"
        ]
        Resource = local.db_auto_ci_secret
      },
      {
        Effect = "Allow"
        Action = [
          "logs:CreateLogGroup", "logs:DeleteLogGroup", "logs:PutRetentionPolicy", "logs:DeleteRetentionPolicy",
          "logs:TagResource", "logs:UntagResource", "logs:ListTagsForResource",
          "logs:TagLogGroup", "logs:UntagLogGroup", "logs:ListTagsLogGroup"
        ]
        Resource = [local.db_auto_ci_log, "${local.db_auto_ci_log}:*"]
      },
      {
        Effect   = "Allow"
        Action   = ["logs:DescribeLogGroups"]
        Resource = "*"
      }
    ]
  })
}

resource "aws_iam_role_policy_attachment" "db_auto_failover" {
  role       = local.deploy_role
  policy_arn = aws_iam_policy.db_auto_failover.arn
}
