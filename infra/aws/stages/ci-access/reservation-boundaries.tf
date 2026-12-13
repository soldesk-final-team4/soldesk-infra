###############################################################################
# SOL Dining - Reservation Notification Permissions Boundaries
# Administrator-managed maximum permissions for runtime roles
###############################################################################

locals {
  reservation_boundary_lambda_arn = "arn:aws:lambda:${local.reservation_ci_region}:${local.reservation_ci_account}:function:SOL-LAB-ReservationNotification"

  reservation_boundary_log_group = "arn:aws:logs:${local.reservation_ci_region}:${local.reservation_ci_account}:log-group:/aws/lambda/SOL-LAB-ReservationNotification"

  reservation_boundary_cognito = "arn:aws:cognito-idp:${local.reservation_ci_region}:${local.reservation_ci_account}:userpool/ap-northeast-2_8se0pCUBp"
}

###############################################################################
# 1. Lambda execution permissions boundary
###############################################################################

resource "aws_iam_policy" "reservation_lambda_boundary" {
  name        = "SOL-Reservation-Lambda-Boundary"
  description = "Maximum permissions for SOL Dining reservation notification Lambda"

  policy = jsonencode({
    Version = "2012-10-17"

    Statement = [
      {
        Sid    = "ReservationCognitoLookup"
        Effect = "Allow"

        Action   = "cognito-idp:ListUsers"
        Resource = local.reservation_boundary_cognito
      },
      {
        Sid    = "ReservationEmailSending"
        Effect = "Allow"

        Action = "ses:SendEmail"
        Resource = [
          local.reservation_ci_ses,
          "arn:aws:ses:${local.reservation_ci_region}:${local.reservation_ci_account}:identity/soldeksteam4@gmail.com"
        ]

        Condition = {
          StringEquals = {
            "ses:FromAddress"     = "soldeksteam4@soldeskdj.store"
            "ses:FeedbackAddress" = "soldeksteam4@gmail.com"
          }
        }
      },
      {
        Sid    = "ReservationLogGroup"
        Effect = "Allow"

        Action = "logs:CreateLogGroup"

        Resource = [
          local.reservation_boundary_log_group,
          "${local.reservation_boundary_log_group}:*"
        ]
      },
      {
        Sid    = "ReservationLogWriting"
        Effect = "Allow"

        Action = [
          "logs:CreateLogStream",
          "logs:PutLogEvents"
        ]

        Resource = "${local.reservation_boundary_log_group}:*"
      }
    ]
  })

  lifecycle {
    prevent_destroy = true
  }
}

###############################################################################
# 2. EventBridge invocation permissions boundary
###############################################################################

resource "aws_iam_policy" "reservation_eventbridge_boundary" {
  name        = "SOL-Reservation-EventBridge-Boundary"
  description = "Maximum permissions for SOL Dining EventBridge invocation role"

  policy = jsonencode({
    Version = "2012-10-17"

    Statement = [
      {
        Sid    = "InvokeReservationLambda"
        Effect = "Allow"

        Action   = "lambda:InvokeFunction"
        Resource = local.reservation_boundary_lambda_arn
      }
    ]
  })

  lifecycle {
    prevent_destroy = true
  }
}
