###############################################################################
# SOL Dining - Reservation Notification IAM
###############################################################################

# 현재 AWS 계정 정보
data "aws_caller_identity" "current" {}

###############################################################################
# 1. Lambda 실행 역할
###############################################################################

resource "aws_iam_role" "notification" {
  permissions_boundary = "arn:aws:iam::${data.aws_caller_identity.current.account_id}:policy/SOL-Reservation-Lambda-Boundary"

  description = "Allows Lambda functions to call AWS services on your behalf."
  name        = "SOL-LAB-NotificationRole"
  path        = "/"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect = "Allow"
        Principal = {
          Service = "lambda.amazonaws.com"
        }
        Action = "sts:AssumeRole"
      }
    ]
  })
}

# CloudWatch 로그 기록 권한
resource "aws_iam_role_policy_attachment" "lambda_basic" {
  role       = aws_iam_role.notification.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AWSLambdaBasicExecutionRole"
}

# Cognito 회원 조회 및 SES 이메일 발송 권한
resource "aws_iam_role_policy" "notification_access" {
  name = "SOL-LAB-NotificationAccess"
  role = aws_iam_role.notification.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid      = "CognitoMemberLookup"
        Effect   = "Allow"
        Action   = "cognito-idp:ListUsers"
        Resource = "arn:aws:cognito-idp:${var.aws_region}:${data.aws_caller_identity.current.account_id}:userpool/${var.cognito_user_pool_id}"
      },
      {
        Sid      = "SendReservationConfirmationEmail"
        Effect   = "Allow"
        Action   = "ses:SendEmail"
        Resource = "arn:aws:ses:${var.aws_region}:${data.aws_caller_identity.current.account_id}:identity/*"

        Condition = {
          StringEquals = {
            "ses:FromAddress" = var.ses_from_email
          }
        }
      }
    ]
  })
}

###############################################################################
# 2. EventBridge Lambda 호출 역할
###############################################################################

resource "aws_iam_role" "eventbridge_invoke" {
  permissions_boundary = "arn:aws:iam::${data.aws_caller_identity.current.account_id}:policy/SOL-Reservation-EventBridge-Boundary"

  name = "Amazon_EventBridge_Invoke_Lambda_1449499542"
  path = "/service-role/"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid    = "TrustEventBridgeService"
        Effect = "Allow"

        Principal = {
          Service = "events.amazonaws.com"
        }

        Action = "sts:AssumeRole"

        Condition = {
          StringEquals = {
            "aws:SourceArn"     = aws_cloudwatch_event_rule.reservation_approved.arn
            "aws:SourceAccount" = data.aws_caller_identity.current.account_id
          }
        }
      }
    ]
  })
}

# 예약 알림 Lambda만 호출할 수 있도록 권한 제한
resource "aws_iam_policy" "eventbridge_invoke" {
  name = "Amazon_EventBridge_Invoke_Lambda_1449499542"
  path = "/service-role/"

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect = "Allow"
        Action = [
          "lambda:InvokeFunction"
        ]
        Resource = [
          aws_lambda_function.reservation_notification.arn
        ]
      }
    ]
  })
}

# EventBridge 역할에 Lambda 호출 정책 연결
resource "aws_iam_role_policy_attachment" "eventbridge_invoke" {
  role       = aws_iam_role.eventbridge_invoke.name
  policy_arn = aws_iam_policy.eventbridge_invoke.arn
}
