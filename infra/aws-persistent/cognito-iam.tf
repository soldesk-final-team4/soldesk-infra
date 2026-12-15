#------------------------------------------------------------------------------
# Cognito Post Confirmation Lambda IAM Role
#------------------------------------------------------------------------------

resource "aws_iam_role" "cognito_lambda" {
  name = "SOL-cognito-post-confirmation-role"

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


#------------------------------------------------------------------------------
# Lambda CloudWatch Log 권한
#------------------------------------------------------------------------------

resource "aws_iam_role_policy_attachment" "cognito_lambda_logs" {
  role = aws_iam_role.cognito_lambda.name

  policy_arn = "arn:aws:iam::aws:policy/service-role/AWSLambdaBasicExecutionRole"
}


#------------------------------------------------------------------------------
# Cognito 사용자 그룹 배정 권한
#------------------------------------------------------------------------------

resource "aws_iam_role_policy" "cognito_member" {
  name = "SOL-cognito-member-policy"
  role = aws_iam_role.cognito_lambda.name

  policy = jsonencode({
    Version = "2012-10-17"

    Statement = [
      {
        Sid    = "AllowAddUserToGroup"
        Effect = "Allow"

        Action = [
          "cognito-idp:AdminAddUserToGroup"
        ]

        Resource = module.cognito.user_pool_arn
      }
    ]
  })
}
