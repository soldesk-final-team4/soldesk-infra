# 기존 AWS 인프라와 별도로 인수한 리소스의 상태를 보관한다.
terraform {
  required_version = ">= 1.10.0"

  backend "s3" {
    key          = "aws/lbc-release.tfstate"
    region       = "ap-northeast-2"
    encrypt      = true
    use_lockfile = true
  }

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "= 6.75.0"
    }
    helm = {
      source  = "hashicorp/helm"
      version = "~> 3.0"
    }
  }
}

provider "aws" {
  region              = "ap-northeast-2"
  allowed_account_ids = ["350353785437"]
}
