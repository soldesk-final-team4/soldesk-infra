#------------------------------------------------------------------------------
# S3 Outputs
#------------------------------------------------------------------------------

output "bucket_name" {
  description = "음식 이미지 저장용 S3 Bucket 이름"
  value       = aws_s3_bucket.food_images.id
}

output "bucket_arn" {
  description = "음식 이미지 저장용 S3 Bucket ARN"
  value       = aws_s3_bucket.food_images.arn
}

output "bucket_regional_domain_name" {
  description = "S3 Bucket Regional Domain Name"
  value       = aws_s3_bucket.food_images.bucket_regional_domain_name
}

output "approved_images_arn" {
  description = "관리자 승인 완료 이미지 Object ARN"
  value       = "${aws_s3_bucket.food_images.arn}/approved/*"
}
