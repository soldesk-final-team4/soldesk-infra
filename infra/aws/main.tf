# =====================================
# Network
# =====================================

module "network" {
  source = "./modules/network"

  # 기본
  name_prefix    = var.name_prefix
  resource_names = var.resource_names

  # VPC
  vpc_cidr             = var.vpc_cidr
  enable_dns_support   = var.enable_dns_support
  enable_dns_hostnames = var.enable_dns_hostnames

  # Subnet
  public_subnets          = var.public_subnets
  private_app_subnets     = var.private_app_subnets
  private_db_subnets      = var.private_db_subnets
  map_public_ip_on_launch = var.map_public_ip_on_launch
  public_subnet_tags      = var.public_subnet_tags
  private_app_subnet_tags = var.private_app_subnet_tags
  private_db_subnet_tags  = var.private_db_subnet_tags

  # NAT / 라우팅
  nat_gateway_mode     = var.nat_gateway_mode
  nat_primary_az_key   = var.nat_primary_az_key
  default_route_cidr   = var.default_route_cidr
  enable_mysql_replica = var.enable_mysql_replica

  # Security Group
  alb_allowed_cidrs            = var.alb_allowed_cidrs
  alb_https_port               = var.alb_https_port
  alb_http_port                = var.alb_http_port
  eks_node_target_port         = var.eks_node_target_port
  bastion_ssh_port             = var.bastion_ssh_port
  bastion_allowed_cidrs        = var.bastion_allowed_cidrs
  db_port                      = var.db_port
  rds_additional_allowed_cidrs = var.rds_additional_allowed_cidrs
  egress_all_cidr              = var.egress_all_cidr
}



# =====================================
# ECR(Elastic Container Registry)
# =====================================
module "ecr" {
  source = "./modules/ecr"
}



# =====================================
# EC2 (Bastion)
# =====================================
module "ec2" {
  source = "./modules/ec2"

  # EC2 기본 설정
  bastion_instance_name         = "SOL-bastion-EC2"
  bastion_instance_type         = var.bastion_instance_type
  bastion_key_name              = var.bastion_key_name
  bastion_instance_profile_name = module.iam.bastion_instance_profile_name

  # Network Module 연동
  bastion_subnet_id = module.network.public_subnet_ids["a"]

  bastion_security_group_ids = [
    module.network.security_group_ids["bastion"]
  ]

  # Public IPv4
  bastion_associate_public_ip_address = true

  # EBS
  root_volume_type = "gp3"
  root_volume_size = 8

  # 공통 태그
  bastion_tags = {
    Project = "SOL-Dining"
    Role    = "Bastion"
  }
}




#------------------------------------------------------------------------------
# RDS MySQL Module
#------------------------------------------------------------------------------
module "rds" {
  source = "./modules/rds"

  # 기본 설정
  identifier     = "sol-rds-mysql"
  engine_version = "8.4"
  instance_class = "db.t4g.micro"

  db_name     = "soldining"
  db_username = "admin"

  # 네트워크 설정
  db_subnet_ids = values(
    module.network.private_db_subnet_ids
  )

  availability_zone     = "ap-northeast-2a"
  rds_security_group_id = module.network.security_group_ids["rds"]

  # 스토리지 설정
  allocated_storage = 20

  # 백업 및 삭제 설정
  backup_retention_period = 1
  deletion_protection     = false
  skip_final_snapshot     = true
}



#------------------------------------------------------------------------------
# IAM Module
#------------------------------------------------------------------------------

module "iam" {
  source = "./modules/iam"

  # Bastion 관련 설정
  bastion_rds_secret_arn = module.rds.db_secret_arn

  # 신규 추가
  bastion_rds_app_secret_arn = aws_secretsmanager_secret.primary_app.arn

  # Cognito Lambda 관련 설정
  cognito_user_pool_arn = module.cognito.user_pool_arn
}


#------------------------------------------------------------------------------
# Cognito Module
#------------------------------------------------------------------------------

module "cognito" {
  source = "./modules/cognito"

  name_prefix    = var.name_prefix
  aws_region     = var.aws_region
  aws_account_id = var.aws_account_id

  callback_urls = var.cognito_callback_urls

  lambda_role_arn = module.iam.cognito_lambda_role_arn
}



#------------------------------------------------------------------------------
# S3 Module
#------------------------------------------------------------------------------

module "s3" {
  source = "./modules/s3"

  # S3 Bucket 기본 설정
  bucket_name = "sol-food-images-${var.aws_account_id}"

  # false : 파일이 남아 있으면 삭제 실패, true : 파일 및 객체 버전까지 삭제
  force_destroy = true
  # S3 버전관리
  enable_versioning = true

  # 추가 태그
  tags = {
    Project = "SOL-Dining"
    Role    = "FoodImageStorage"
  }
}



#------------------------------------------------------------------------------
# AZ-c EC2 MySQL replica (training / manual failover)
#  무료플랜 계정에서 RDS DB Multi-AZ를 지원하지 않으므로, 
#  AZ-c에 EC2 MySQL standby를 만들어서 수동 장애조치(failover)용으로 사용한다.
#------------------------------------------------------------------------------

module "mysql_replica" {
  count  = var.enable_mysql_replica ? 1 : 0
  source = "./modules/mysql_replica"

  name_prefix      = var.name_prefix
  vpc_id           = module.network.vpc_id
  subnet_id        = module.network.private_db_subnet_ids["c"]
  bastion_sg_id    = module.network.security_group_ids["bastion"]
  eks_node_sg_id   = module.network.security_group_ids["eks_node"]
  rds_sg_id        = module.network.security_group_ids["rds"]
  key_name         = var.bastion_key_name
  instance_type    = var.mysql_replica_instance_type
  root_volume_size = 20
  db_port          = var.db_port
  ssh_port         = var.bastion_ssh_port
  mysql_image      = "mysql:8.4"

  # RDS Mysql 데이터 복제를 위해 Root Module에서 변수 전달
  rds_admin_secret_arn = module.rds.db_secret_arn

  # user_data requires completed NAT routing before instance launch.
  depends_on = [module.network]
}
module "eks" {
  source = "./modules/eks"

  cluster_name       = var.cluster_name
  kubernetes_version = var.kubernetes_version
  api_access_cidrs   = var.api_access_cidrs

  vpc_id             = module.network.vpc_id
  private_subnet_ids = values(module.network.private_app_subnet_ids)

  eks_node_security_group_id = module.network.security_group_ids["eks_node"]
}
