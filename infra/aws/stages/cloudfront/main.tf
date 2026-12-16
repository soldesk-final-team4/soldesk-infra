###############################################################################
# CloudFront Stage
# - 기존 ALB / S3 / ACM 동적 조회
# - CloudFront Module 호출
# - 리소스 ID 및 ARN 하드코딩 방지
###############################################################################

#------------------------------------------------------------------------------
# 1. ALB 조회
#------------------------------------------------------------------------------

data "aws_lb" "web" {
  count = var.destroy_mode ? 0 : 1
  name  = var.alb_name
}


#------------------------------------------------------------------------------
# 2. S3 Bucket 조회
#------------------------------------------------------------------------------

data "aws_s3_bucket" "food_images" {
  count  = var.destroy_mode ? 0 : 1
  bucket = "sol-food-images-${var.aws_account_id}"
}


#------------------------------------------------------------------------------
# 3. CloudFront용 ACM 인증서 조회
#------------------------------------------------------------------------------

data "aws_acm_certificate" "cloudfront" {
  count    = var.destroy_mode ? 0 : 1
  provider = aws.virginia

  domain      = var.domain_name
  statuses    = ["ISSUED"]
  most_recent = true
}


#------------------------------------------------------------------------------
# 4. CloudFront Module
#------------------------------------------------------------------------------

module "cloudfront" {
  count  = var.destroy_mode ? 0 : 1
  source = "../../modules/cloudfront"

  #Clountfront 추가 alias 설정
  additional_aliases = var.additional_aliases

  # 리전별 Provider 전달
  providers = {
    aws          = aws
    aws.virginia = aws.virginia
    random       = random
  }

  # 기본 설정
  name_prefix = "sol-food"
  domain_name = var.domain_name

  # 현재 생성된 ALB DNS 주소
  alb_dns_name = data.aws_lb.web[0].dns_name

  # 기존 S3 Bucket 정보
  bucket_name                 = data.aws_s3_bucket.food_images[0].bucket
  bucket_arn                  = data.aws_s3_bucket.food_images[0].arn
  bucket_regional_domain_name = data.aws_s3_bucket.food_images[0].bucket_regional_domain_name

  # ACM 인증서
  certificate_arn = data.aws_acm_certificate.cloudfront[0].arn

  # WAF Rate Limiting
  rate_limit = var.rate_limit

  # 공통 태그
  tags = {
    Project     = "soldesk"
    Environment = "dev"
    ManagedBy   = "Terraform"
    Team        = "Team4"
  }
}


# 기존 Module 주소와의 호환성 유지
moved {
  from = module.cloudfront
  to   = module.cloudfront[0]
}
