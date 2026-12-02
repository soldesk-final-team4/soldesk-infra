variable "name_prefix" {
  description = "AWS Resource Name Prefix"
  type        = string
}

variable "aws_region" {
  description = "AWS Region"
  type        = string
}

variable "aws_account_id" {
  description = "AWS Account ID"
  type        = string
}

variable "callback_urls" {
  description = "Cognito 로그인 완료 후 이동할 URL"
  type        = list(string)
}

variable "lambda_role_arn" {
  description = "Post Confirmation Lambda IAM Role ARN"
  type        = string
}
