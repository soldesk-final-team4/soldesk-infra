# =====================================
# Network
# =====================================

terraform {
  required_version = ">= 1.5.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.0"
    }
  }
}

provider "aws" {
  region = var.aws_region

  default_tags {
    tags = {
      Project   = var.name_prefix
      ManagedBy = "Terraform"
    }
  }
}

module "network" {
  source = "./modules/network"

  name_prefix = var.name_prefix
  vpc_cidr    = var.vpc_cidr

  nat_gateway_mode      = var.nat_gateway_mode
  bastion_allowed_cidrs = var.bastion_allowed_cidrs
}

module "ecr" {
  source = "./modules/ecr"
}
