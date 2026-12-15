###############################################################################
# CloudFront Module - Provider Configuration
# - AWS CloudFront CDN
# - AWS WAF 보안 규칙 및 Rate Limiting
# - S3 OAC 기반 이미지 접근 제어
# - ALB Origin Header 검증
# - Destroy / Apply 기반 반복 재구축 지원
###############################################################################

terraform {

  #----------------------------------------------------------------------------
  # 1. Terraform 버전 요구사항
  #----------------------------------------------------------------------------

  required_version = ">= 1.10.0"

  #----------------------------------------------------------------------------
  # 2. Provider 요구사항
  #----------------------------------------------------------------------------

  required_providers {

    # AWS 리소스 생성 및 관리
    aws = {
      source  = "hashicorp/aws"
      version = ">= 6.75.0"

      # 버지니아 북부 리전 Provider 참조
      configuration_aliases = [aws.virginia]
    }

    # ALB Origin 검증용 비밀 헤더 값 자동 생성
    random = {
      source  = "hashicorp/random"
      version = "~> 3.7"
    }
  }
}
