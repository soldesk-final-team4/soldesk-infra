###############################################################################
# CloudFront Module - Variables
# - ALB 및 S3 Origin 정보 전달
# - ACM 인증서 연동
# - WAF Rate Limiting 설정
# - 리소스 ID 및 ARN 하드코딩 최소화
###############################################################################

#------------------------------------------------------------------------------
# 1. 기본 설정
#------------------------------------------------------------------------------

variable "name_prefix" {
  description = "CloudFront 및 보안 리소스 이름 접두사"
  type        = string
  default     = "sol-food"
}

variable "domain_name" {
  description = "웹 서비스 도메인"
  type        = string
  default     = "soldeskdj.store"
}


#------------------------------------------------------------------------------
# 2. ALB Origin 설정
#------------------------------------------------------------------------------

variable "alb_dns_name" {
  description = "현재 생성된 ALB의 DNS 주소"
  type        = string
}


#------------------------------------------------------------------------------
# 3. S3 Origin 설정
#------------------------------------------------------------------------------

variable "bucket_name" {
  description = "음식 이미지 저장용 S3 Bucket 이름"
  type        = string
}

variable "bucket_arn" {
  description = "S3 Bucket ARN"
  type        = string
}

variable "bucket_regional_domain_name" {
  description = "S3 Bucket Regional Domain Name"
  type        = string
}


#------------------------------------------------------------------------------
# 4. ACM 인증서 설정
#------------------------------------------------------------------------------

variable "certificate_arn" {
  description = "버지니아 북부 CloudFront용 ACM 인증서 ARN"
  type        = string
}


#------------------------------------------------------------------------------
# 5. WAF Rate Limiting 설정
#------------------------------------------------------------------------------

variable "rate_limit" {
  description = "IP별 5분 동안의 요청 제한 횟수"
  type        = number
  default     = 500
}


#------------------------------------------------------------------------------
# 6. 공통 태그
#------------------------------------------------------------------------------

variable "tags" {
  description = "AWS 리소스 공통 태그"
  type        = map(string)
  default     = {}
}

#------------------------------------------------------------------------------
# 7. CloudFront 추가 Alias 설정
#------------------------------------------------------------------------------

variable "additional_aliases" {
  description = "Additional CloudFront aliases"
  type        = list(string)
  default     = []
}