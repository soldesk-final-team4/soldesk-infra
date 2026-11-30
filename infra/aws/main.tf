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
  nat_gateway_mode   = var.nat_gateway_mode
  nat_primary_az_key = var.nat_primary_az_key
  default_route_cidr = var.default_route_cidr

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

module "ecr" {
  source = "./modules/ecr"
}
