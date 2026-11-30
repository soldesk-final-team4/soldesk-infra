# =====================================
# Network
# =====================================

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
