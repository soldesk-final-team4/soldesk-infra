###############################################################################
# CloudFront Stage - Variables
# - 공통 환경 설정
# - 기존 인프라 조회 기준
###############################################################################

#------------------------------------------------------------------------------
# 1. AWS 환경
#------------------------------------------------------------------------------

variable "aws_account_id" {
  description = "AWS 계정 ID"
  type        = string
}

variable "aws_region" {
  description = "AWS 기본 리전"
  type        = string
  default     = "ap-northeast-2"
}


#------------------------------------------------------------------------------
# 2. 서비스 환경
#------------------------------------------------------------------------------

variable "domain_name" {
  description = "SOL Dining 서비스 도메인"
  type        = string
  default     = "soldeskdj.store"
}

variable "alb_name" {
  description = "WEB Application Load Balancer 이름"
  type        = string
  default     = "SOL-Web-ALB"
}

variable "rate_limit" {
  description = "IP별 5분 동안의 요청 제한 횟수"
  type        = number
  default     = 500
}


#------------------------------------------------------------------------------
# 3. Destroy 실행 모드
#------------------------------------------------------------------------------

variable "destroy_mode" {
  description = "Destroy 시 외부 리소스 조회 생략"
  type        = bool
  default     = false
}

#------------------------------------------------------------------------------
# 4. CloudFront 추가 Alias 설정
#------------------------------------------------------------------------------

variable "additional_aliases" {
  description = "Additional CloudFront aliases"
  type        = list(string)

  default = [
    "aws-health.soldeskdj.store"
  ]
}