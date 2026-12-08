#------------------------------------------------------------------------------
# 프로젝트 / Provider
#------------------------------------------------------------------------------
variable "project_name" {
  description = "Project name"
  type        = string
  default     = "soldesk"
}

variable "environment" {
  description = "Deployment environment"
  type        = string
  default     = "dev"
}

variable "team" {
  description = "팀 이름 (공통 태그)"
  type        = string
  default     = "Team4"
}

variable "extra_tags" {
  description = "provider default_tags에 추가할 공통 태그"
  type        = map(string)
  default     = {}
}

variable "aws_region" {
  description = "AWS Region"
  type        = string
  default     = "ap-northeast-2"
}

variable "aws_account_id" {
  description = "AWS Account ID (12자리). terraform.tfvars로 입력"
  type        = string

  validation {
    condition     = can(regex("^[0-9]{12}$", var.aws_account_id))
    error_message = "aws_account_id는 12자리 숫자여야 합니다."
  }
}

#------------------------------------------------------------------------------
# Network: 기본
#------------------------------------------------------------------------------
variable "name_prefix" {
  description = "리소스 명명규칙 접두사"
  type        = string
  default     = "SOL"
}

variable "resource_names" {
  description = "리소스 이름 중간 부분 재정의 (허용 키는 모듈 variables.tf 참고). 비워 두면 기본값 사용"
  type        = map(string)
  default     = {}
}

#------------------------------------------------------------------------------
# Cognito Callback URL
#  * 향후 Route 53과 ACM을 구축하면 다음처럼 실제 서비스 URL을 추가
#------------------------------------------------------------------------------

variable "cognito_callback_urls" {
  description = "Cognito Callback and Logout URLs"
  type        = list(string)

  default = [
    "http://localhost:8080/",
    "https://soldeskdj.store/" #    "https://YOUR_SERVICE_DOMAIN/"
  ]
}
