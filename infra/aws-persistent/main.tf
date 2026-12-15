#------------------------------------------------------------------------------
# Cognito
#------------------------------------------------------------------------------

module "cognito" {
  source = "../aws/modules/cognito"

  name_prefix    = var.name_prefix
  aws_region     = var.aws_region
  aws_account_id = var.aws_account_id

  callback_urls = var.cognito_callback_urls

  lambda_role_arn = aws_iam_role.cognito_lambda.arn

  depends_on = [
    aws_iam_role_policy_attachment.cognito_lambda_logs
  ]
}


#------------------------------------------------------------------------------
# ECR
#------------------------------------------------------------------------------

module "ecr" {
  source = "../aws/modules/ecr"
}


#------------------------------------------------------------------------------
# S3
#------------------------------------------------------------------------------

module "s3" {
  source = "../aws/modules/s3"

  bucket_name = "sol-food-images-${var.aws_account_id}"

  force_destroy     = false
  enable_versioning = true

  tags = {
    Project = "SOL-Dining"
    Role    = "FoodImageStorage"
  }
}
