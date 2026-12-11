###############################################################################
# CloudFront Stage - Backend
# - 기존 S3 Terraform State 저장소 사용
# - CloudFront 전용 State 분리
###############################################################################

terraform {
  backend "s3" {
    key          = "aws/stages/cloudfront.tfstate"
    region       = "ap-northeast-2"
    encrypt      = true
    use_lockfile = true
  }
}
