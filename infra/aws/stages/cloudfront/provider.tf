###############################################################################
# CloudFront Stage - Provider
# - 서울 및 버지니아 북부 리전 사용
###############################################################################

terraform {
  required_version = ">= 1.10.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "6.75.0"
    }

    random = {
      source  = "hashicorp/random"
      version = "~> 3.7"
    }
  }
}


#------------------------------------------------------------------------------
# 1. 서울 리전 - ALB / S3
#------------------------------------------------------------------------------

provider "aws" {
  region              = var.aws_region
  allowed_account_ids = [var.aws_account_id]
}


#------------------------------------------------------------------------------
# 2. 버지니아 북부 리전 - CloudFront WAF / ACM
#------------------------------------------------------------------------------

provider "aws" {
  alias               = "virginia"
  region              = "us-east-1"
  allowed_account_ids = [var.aws_account_id]
}
