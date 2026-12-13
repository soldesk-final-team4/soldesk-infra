###############################################################################
# SOL Dining - Reservation Notification CI/CD Permissions
# Existing resource import and tagging
###############################################################################

data "aws_caller_identity" "reservation_ci" {}

locals {
  reservation_ci_account = data.aws_caller_identity.reservation_ci.account_id
  reservation_ci_region  = "ap-northeast-2"

  reservation_ci_bus = "arn:aws:events:${local.reservation_ci_region}:${local.reservation_ci_account}:event-bus/SOL-LAB-ReservationBus"

  reservation_ci_rule = "arn:aws:events:${local.reservation_ci_region}:${local.reservation_ci_account}:rule/SOL-LAB-ReservationBus/SOL-LAB-ReservationApproved"

  reservation_ci_lambda_role = "arn:aws:iam::${local.reservation_ci_account}:role/SOL-LAB-NotificationRole"

  reservation_ci_event_role = "arn:aws:iam::${local.reservation_ci_account}:role/service-role/Amazon_EventBridge_Invoke_Lambda_1449499542"

  reservation_ci_event_policy = "arn:aws:iam::${local.reservation_ci_account}:policy/service-role/Amazon_EventBridge_Invoke_Lambda_1449499542"

  reservation_ci_ses = "arn:aws:ses:${local.reservation_ci_region}:${local.reservation_ci_account}:identity/soldeskdj.store"
}

resource "aws_iam_policy" "reservation_notification" {
  name        = "GitHubActions-Reservation-Notification-Policy"
  description = "Terraform import and tagging permissions for SOL Dining reservation notifications"

  policy = jsonencode({
    Version = "2012-10-17"

    Statement = [
      {
        Sid    = "ReservationEventBus"
        Effect = "Allow"

        Action = [
          "events:DescribeEventBus",
          "events:ListTagsForResource",
          "events:TagResource"
        ]

        Resource = local.reservation_ci_bus
      },
      {
        Sid    = "ReservationEventRule"
        Effect = "Allow"

        Action = [
          "events:DescribeRule",
          "events:ListTargetsByRule",
          "events:ListTagsForResource",
          "events:TagResource"
        ]

        Resource = local.reservation_ci_rule
      },
      {
        Sid    = "ReservationRoleTags"
        Effect = "Allow"

        Action = [
          "iam:TagRole"
        ]

        Resource = [
          local.reservation_ci_lambda_role,
          local.reservation_ci_event_role
        ]
      },
      {
        Sid    = "ReservationInlinePolicyRead"
        Effect = "Allow"

        Action = [
          "iam:GetRolePolicy"
        ]

        Resource = local.reservation_ci_lambda_role
      },
      {
        Sid    = "ReservationEventPolicyTags"
        Effect = "Allow"

        Action = [
          "iam:TagPolicy"
        ]

        Resource = local.reservation_ci_event_policy
      },
      {
        Sid    = "ReservationSESIdentity"
        Effect = "Allow"

        Action = [
          "ses:GetEmailIdentity",
          "ses:ListTagsForResource",
          "ses:TagResource"
        ]

        Resource = local.reservation_ci_ses
      }
    ]
  })
}

resource "aws_iam_role_policy_attachment" "reservation_notification" {
  role       = local.deploy_role
  policy_arn = aws_iam_policy.reservation_notification.arn
}
