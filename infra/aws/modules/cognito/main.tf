#------------------------------------------------------------------------------
# Lambda ZIP Package
#------------------------------------------------------------------------------

data "archive_file" "post_confirmation" {
  type = "zip"

  source_file = "${path.module}/lambda/post_confirmation.py"

  output_path = "${path.module}/post_confirmation.zip"
}


#------------------------------------------------------------------------------
# Lambda Function
#------------------------------------------------------------------------------

resource "aws_lambda_function" "post_confirmation" {
  function_name = "${var.name_prefix}-cognito-post-confirmation"

  role    = var.lambda_role_arn
  runtime = "python3.12"
  handler = "post_confirmation.lambda_handler"

  filename         = data.archive_file.post_confirmation.output_path
  source_code_hash = data.archive_file.post_confirmation.output_base64sha256

  timeout     = 5
  memory_size = 128
}


#------------------------------------------------------------------------------
# Cognito User Pool
#------------------------------------------------------------------------------

resource "aws_cognito_user_pool" "this" {
  name = "${var.name_prefix}-Cognito-UserPool"

  user_pool_tier = "LITE"

  # 이메일 로그인 및 인증
  username_attributes      = ["email"]
  auto_verified_attributes = ["email"]

  username_configuration {
    case_sensitive = false
  }

  # 일반 사용자 회원가입 허용
  admin_create_user_config {
    allow_admin_create_user_only = false
  }

  # 비밀번호 정책
  password_policy {
    minimum_length    = 8
    require_lowercase = true
    require_uppercase = true
    require_numbers   = true
    require_symbols   = true
  }

  # 프로젝트 초기 단계에서는 MFA 비활성화
  mfa_configuration = "OFF"

  # 이메일 인증을 통한 비밀번호 복구
  account_recovery_setting {
    recovery_mechanism {
      name     = "verified_email"
      priority = 1
    }
  }

  # 회원가입 인증 완료 시 Lambda 실행
  lambda_config {
    post_confirmation = aws_lambda_function.post_confirmation.arn
  }

  # 회원 계정 삭제 방지
  deletion_protection = "INACTIVE"

  lifecycle {
    prevent_destroy = false
  }
}


#------------------------------------------------------------------------------
# Cognito User Groups
#------------------------------------------------------------------------------

resource "aws_cognito_user_group" "this" {
  for_each = {
    MEMBER = "일반 회원"
    OWNER  = "식당 사업자"
    ADMIN  = "서비스 관리자"
  }

  name         = each.key
  description  = each.value
  user_pool_id = aws_cognito_user_pool.this.id
}


#------------------------------------------------------------------------------
# Cognito에서 Lambda 호출 허용
#------------------------------------------------------------------------------

resource "aws_lambda_permission" "cognito" {
  statement_id  = "AllowCognitoPostConfirmation"
  action        = "lambda:InvokeFunction"
  function_name = aws_lambda_function.post_confirmation.function_name

  principal      = "cognito-idp.amazonaws.com"
  source_arn     = aws_cognito_user_pool.this.arn
  source_account = var.aws_account_id
}


#------------------------------------------------------------------------------
# Cognito App Client
#------------------------------------------------------------------------------

resource "aws_cognito_user_pool_client" "web" {
  name         = "${var.name_prefix}-Cognito-WebClient"
  user_pool_id = aws_cognito_user_pool.this.id

  # 브라우저 기반 Public Client
  generate_secret = false

  # OAuth 2.0 Authorization Code + PKCE
  allowed_oauth_flows_user_pool_client = true
  allowed_oauth_flows                  = ["code"]
  allowed_oauth_scopes                 = ["openid", "email", "profile"]

  supported_identity_providers = ["COGNITO"]

  callback_urls = var.callback_urls
  logout_urls   = var.callback_urls

  prevent_user_existence_errors = "ENABLED"
  enable_token_revocation       = true

  depends_on = [
    aws_cognito_user_group.this,
    aws_lambda_permission.cognito
  ]
}


#------------------------------------------------------------------------------
# Cognito Hosted UI Domain
#------------------------------------------------------------------------------

resource "aws_cognito_user_pool_domain" "this" {
  domain       = "soldesk-dining-${var.aws_account_id}"
  user_pool_id = aws_cognito_user_pool.this.id

  # Classic Hosted UI
  managed_login_version = 1
}
