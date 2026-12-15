###############################################################################
# S3 Module
# - 솔다이닝 음식 이미지 저장소
# - 관리자 승인 완료된 이미지 저장
# - Public Access 차단
# - WAS IAM Role을 통한 접근
###############################################################################

#------------------------------------------------------------------------------
# 1. S3 Bucket 생성
#------------------------------------------------------------------------------

resource "aws_s3_bucket" "food_images" {
  bucket        = var.bucket_name
  force_destroy = var.force_destroy

  tags = merge(var.tags, {
    Name    = var.bucket_name
    Purpose = "FoodImages"
  })
}


#------------------------------------------------------------------------------
# 2. S3 Public Access 차단
#------------------------------------------------------------------------------

resource "aws_s3_bucket_public_access_block" "food_images" {
  bucket = aws_s3_bucket.food_images.id

  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}


#------------------------------------------------------------------------------
# 3. Object Ownership 설정
#------------------------------------------------------------------------------

resource "aws_s3_bucket_ownership_controls" "food_images" {
  bucket = aws_s3_bucket.food_images.id

  rule {
    object_ownership = "BucketOwnerEnforced"
  }
}


#------------------------------------------------------------------------------
# 4. S3 기본 암호화 설정
#------------------------------------------------------------------------------

resource "aws_s3_bucket_server_side_encryption_configuration" "food_images" {
  bucket = aws_s3_bucket.food_images.id

  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}


#------------------------------------------------------------------------------
# 5. S3 Versioning 설정
#------------------------------------------------------------------------------

resource "aws_s3_bucket_versioning" "food_images" {
  bucket = aws_s3_bucket.food_images.id

  versioning_configuration {
    status = var.enable_versioning ? "Enabled" : "Suspended"
  }
}
