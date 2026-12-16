###############################################################################
# SOL Dining - Reservation Notification Lambda
###############################################################################

# Python Lambda 소스 코드 ZIP 패키징
data "archive_file" "reservation_notification" {
  type        = "zip"
  source_file = "${path.module}/lambda/lambda_function.py"
  output_path = "${path.root}/.terraform/reservation-notification.zip"
}

# 예약 승인 알림 Lambda
resource "aws_lambda_function" "reservation_notification" {
  function_name = "SOL-LAB-ReservationNotification"

  role    = aws_iam_role.notification.arn
  runtime = "python3.12"
  handler = "lambda_function.lambda_handler"

  architectures = ["x86_64"]

  filename         = data.archive_file.reservation_notification.output_path
  source_code_hash = data.archive_file.reservation_notification.output_base64sha256

  memory_size = 128
  timeout     = 3

  ephemeral_storage {
    size = 512
  }

  # 예약 알림 환경변수
  environment {
    variables = {
      COGNITO_USER_POOL_ID = var.cognito_user_pool_id
      HOMEPAGE_URL         = var.homepage_url
      SES_FROM_EMAIL       = var.ses_from_email
      SES_REPLY_TO         = var.ses_reply_to
      SES_RETURN_PATH      = var.ses_return_path
    }
  }

  depends_on = [
    aws_iam_role_policy_attachment.lambda_basic,
    aws_iam_role_policy.notification_access
  ]
}
