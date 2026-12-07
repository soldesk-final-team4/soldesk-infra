#------------------------------------------------------------------------------
# Cognito Outputs
#------------------------------------------------------------------------------

output "cognito_user_pool_id" {
  value = module.cognito.user_pool_id
}

output "cognito_user_pool_arn" {
  value = module.cognito.user_pool_arn
}

output "cognito_client_id" {
  value = module.cognito.client_id
}

output "cognito_domain" {
  value = module.cognito.domain_url
}

output "cognito_lambda_function_name" {
  value = module.cognito.lambda_function_name
}

output "cognito_lambda_role_arn" {
  description = "Cognito Lambda IAM Role ARN"
  value       = aws_iam_role.cognito_lambda.arn

  depends_on = [
    aws_iam_role_policy_attachment.cognito_lambda_logs
  ]
}



#------------------------------------------------------------------------------
# S3 Outputs
#------------------------------------------------------------------------------

output "s3_food_images_bucket_name" {
  description = "음식 이미지 저장용 S3 Bucket 이름"
  value       = module.s3.bucket_name
}

output "s3_food_images_bucket_arn" {
  description = "음식 이미지 저장용 S3 Bucket ARN"
  value       = module.s3.bucket_arn
}

output "s3_food_images_regional_domain_name" {
  description = "음식 이미지 S3 Regional Domain Name"
  value       = module.s3.bucket_regional_domain_name
}


#------------------------------------------------------------------------------
# ECR Outputs
#------------------------------------------------------------------------------
output "ecr_web_repository_url" {
  value = module.ecr.web_repository_url
}

output "ecr_was_repository_url" {
  value = module.ecr.was_repository_url
}
