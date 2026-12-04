###############################################################################
# Network Module
# - VPC 1, Subnet 6, IGW 1, NAT 1(single) 또는 2(per_az), Route Table 4, SG 4
# - 이름, CIDR, 포트, 태그 등은 모두 variables.tf에서 조정한다.
###############################################################################

#------------------------------------------------------------------------------
# Locals
#------------------------------------------------------------------------------
locals {
  # 리소스 이름 중간 부분 (var.resource_names로 일부만 재정의 가능)
  names = merge({
    vpc                = "Main-VPC"
    public_subnet      = "PublicSN"
    private_app_subnet = "PrivateSN-APP"
    private_db_subnet  = "PrivateSN-DB"
    igw                = "IGW"
    nat                = "NAT"
    nat_eip            = "NAT-EIP"
    public_rt          = "PublicRT"
    private_app_rt     = "PrivateRT-APP"
    private_db_rt      = "PrivateRT-DB"
    alb_sg             = "alb-SG"
    bastion_sg         = "bastion-SG"
    eks_node_sg        = "EKS-node-SG"
    rds_sg             = "RDS-SG"
  }, var.resource_names)

  # single: nat_primary_az_key만 / per_az: 모든 Public Subnet
  nat_keys = var.nat_gateway_mode == "per_az" ? [var.nat_primary_az_key] : keys(var.public_subnets)
}

#------------------------------------------------------------------------------
# 1. VPC, Subnet
#------------------------------------------------------------------------------
resource "aws_vpc" "this" {
  cidr_block           = var.vpc_cidr
  enable_dns_support   = var.enable_dns_support
  enable_dns_hostnames = var.enable_dns_hostnames

  tags = merge(var.tags, { Name = "${var.name_prefix}-${local.names.vpc}" })
}

resource "aws_subnet" "public" {
  for_each = var.public_subnets

  vpc_id                  = aws_vpc.this.id
  cidr_block              = each.value.cidr
  availability_zone       = each.value.az
  map_public_ip_on_launch = var.map_public_ip_on_launch

  tags = merge(var.tags, var.public_subnet_tags, {
    Name = "${var.name_prefix}-${local.names.public_subnet}-${each.key}"
  })
}

resource "aws_subnet" "private_app" {
  for_each = var.private_app_subnets

  vpc_id            = aws_vpc.this.id
  cidr_block        = each.value.cidr
  availability_zone = each.value.az

  tags = merge(var.tags, var.private_app_subnet_tags, {
    Name = "${var.name_prefix}-${local.names.private_app_subnet}-${each.key}"
  })
}

resource "aws_subnet" "private_db" {
  for_each = var.private_db_subnets

  vpc_id            = aws_vpc.this.id
  cidr_block        = each.value.cidr
  availability_zone = each.value.az

  tags = merge(var.tags, var.private_db_subnet_tags, {
    Name = "${var.name_prefix}-${local.names.private_db_subnet}-${each.key}"
  })
}

#------------------------------------------------------------------------------
# 2. Internet Gateway
#------------------------------------------------------------------------------
resource "aws_internet_gateway" "this" {
  vpc_id = aws_vpc.this.id

  tags = merge(var.tags, { Name = "${var.name_prefix}-${local.names.igw}" })
}

#------------------------------------------------------------------------------
# 3. NAT Gateway, EIP (single: 1개 / per_az: Public Subnet 수만큼)
#------------------------------------------------------------------------------
resource "aws_eip" "nat" {
  for_each = toset(local.nat_keys)

  domain = "vpc"

  tags = merge(var.tags, { Name = "${var.name_prefix}-${local.names.nat_eip}-${each.key}" })

  depends_on = [aws_internet_gateway.this]
}

resource "aws_nat_gateway" "this" {
  for_each = toset(local.nat_keys)

  allocation_id = aws_eip.nat[each.key].id
  subnet_id     = aws_subnet.public[each.key].id

  tags = merge(var.tags, { Name = "${var.name_prefix}-${local.names.nat}-${each.key}" })

  depends_on = [aws_internet_gateway.this]

  lifecycle {
    precondition {
      condition     = contains(keys(var.public_subnets), each.key)
      error_message = "NAT를 둘 AZ key(${each.key})가 public_subnets에 없습니다. nat_primary_az_key를 확인하세요."
    }
  }
}

#------------------------------------------------------------------------------
# 4. Route Table (Public 1, Private APP AZ별, Private DB 1)
#    VPC CIDR -> local 경로는 AWS가 자동 생성
#------------------------------------------------------------------------------
# Public (모든 Public Subnet 공유)
resource "aws_route_table" "public" {
  vpc_id = aws_vpc.this.id

  tags = merge(var.tags, { Name = "${var.name_prefix}-${local.names.public_rt}" })
}

resource "aws_route" "public_default" {
  route_table_id         = aws_route_table.public.id
  destination_cidr_block = var.default_route_cidr
  gateway_id             = aws_internet_gateway.this.id
}

resource "aws_route_table_association" "public" {
  for_each = aws_subnet.public

  subnet_id      = each.value.id
  route_table_id = aws_route_table.public.id
}

# Private APP (AZ별 1개)
resource "aws_route_table" "private_app" {
  for_each = var.private_app_subnets

  vpc_id = aws_vpc.this.id

  tags = merge(var.tags, { Name = "${var.name_prefix}-${local.names.private_app_rt}-${each.key}" })
}

resource "aws_route" "private_app_default" {
  for_each = var.private_app_subnets

  route_table_id         = aws_route_table.private_app[each.key].id
  destination_cidr_block = var.default_route_cidr
  # 같은 key의 NAT가 있으면 그것을, 없으면(single) nat_primary_az_key의 NAT 사용
  nat_gateway_id = aws_nat_gateway.this[contains(local.nat_keys, each.key) ? each.key : var.nat_primary_az_key].id
}

resource "aws_route_table_association" "private_app" {
  for_each = aws_subnet.private_app

  subnet_id      = each.value.id
  route_table_id = aws_route_table.private_app[each.key].id
}

# Private DB (기본 격리, replica 활성 시 c만 전용 NAT 경로 사용)
resource "aws_route_table" "private_db" {
  vpc_id = aws_vpc.this.id

  tags = merge(var.tags, { Name = "${var.name_prefix}-${local.names.private_db_rt}" })
}

resource "aws_route_table_association" "private_db" {
  for_each = aws_subnet.private_db

  subnet_id      = each.value.id
  route_table_id = var.enable_mysql_replica && each.key == "c" ? aws_route_table.private_db_replica[0].id : aws_route_table.private_db.id

  depends_on = [aws_route.private_db_replica_default]
}

# AZ-c EC2 MySQL replica (training / manual failover)
resource "aws_route_table" "private_db_replica" {
  count  = var.enable_mysql_replica ? 1 : 0
  vpc_id = aws_vpc.this.id

  tags = merge(var.tags, {
    Name = "${var.name_prefix}-${local.names.private_db_rt}-c"
  })
}

resource "aws_route" "private_db_replica_default" {
  count                  = var.enable_mysql_replica ? 1 : 0
  route_table_id         = aws_route_table.private_db_replica[0].id
  destination_cidr_block = var.default_route_cidr
  nat_gateway_id         = aws_nat_gateway.this[contains(local.nat_keys, "c") ? "c" : var.nat_primary_az_key].id
}

#------------------------------------------------------------------------------
# 5. Security Group (4개)
#    규칙은 별도 리소스로 분리해 SG 간 순환 참조를 피한다.
#------------------------------------------------------------------------------
resource "aws_security_group" "alb" {
  name        = "${var.name_prefix}-${local.names.alb_sg}"
  description = "ALB"
  vpc_id      = aws_vpc.this.id

  tags = merge(var.tags, { Name = "${var.name_prefix}-${local.names.alb_sg}" })
}

resource "aws_security_group" "bastion" {
  name        = "${var.name_prefix}-${local.names.bastion_sg}"
  description = "Bastion"
  vpc_id      = aws_vpc.this.id

  tags = merge(var.tags, { Name = "${var.name_prefix}-${local.names.bastion_sg}" })
}

resource "aws_security_group" "eks_node" {
  name        = "${var.name_prefix}-${local.names.eks_node_sg}"
  description = "EKS Node"
  vpc_id      = aws_vpc.this.id

  tags = merge(var.tags, { Name = "${var.name_prefix}-${local.names.eks_node_sg}" })
}

resource "aws_security_group" "rds" {
  name        = "${var.name_prefix}-${local.names.rds_sg}"
  description = "RDS"
  vpc_id      = aws_vpc.this.id

  tags = merge(var.tags, { Name = "${var.name_prefix}-${local.names.rds_sg}" })
}

# --- 5-1. Inbound ------------------------------------------------------------
# ALB: HTTPS 서비스 / HTTP는 HTTPS Redirect용
resource "aws_vpc_security_group_ingress_rule" "alb_https" {
  for_each = toset(var.alb_allowed_cidrs)

  security_group_id = aws_security_group.alb.id
  description       = "HTTPS service"
  ip_protocol       = "tcp"
  from_port         = var.alb_https_port
  to_port           = var.alb_https_port
  cidr_ipv4         = each.value
}

resource "aws_vpc_security_group_ingress_rule" "alb_http" {
  for_each = toset(var.alb_allowed_cidrs)

  security_group_id = aws_security_group.alb.id
  description       = "HTTPS redirect"
  ip_protocol       = "tcp"
  from_port         = var.alb_http_port
  to_port           = var.alb_http_port
  cidr_ipv4         = each.value
}

# Bastion: 지정한 공인 IP에서만 SSH (사용 시에만 허용 권장)
resource "aws_vpc_security_group_ingress_rule" "bastion_ssh" {
  for_each = toset(var.bastion_allowed_cidrs)

  security_group_id = aws_security_group.bastion.id
  description       = "SSH from ${each.value}"
  ip_protocol       = "tcp"
  from_port         = var.bastion_ssh_port
  to_port           = var.bastion_ssh_port
  cidr_ipv4         = each.value
}

# EKS Node: ALB에서 WEB 트래픽
resource "aws_vpc_security_group_ingress_rule" "eks_node_from_alb" {
  security_group_id            = aws_security_group.eks_node.id
  description                  = "WEB traffic from ALB"
  ip_protocol                  = "tcp"
  from_port                    = var.eks_node_target_port
  to_port                      = var.eks_node_target_port
  referenced_security_group_id = aws_security_group.alb.id
}

# RDS: EKS Node(DB 접속), Bastion(DB 관리), 추가 CIDR(Tailscale 등)
resource "aws_vpc_security_group_ingress_rule" "rds_from_eks_node" {
  security_group_id            = aws_security_group.rds.id
  description                  = "DB access from EKS node"
  ip_protocol                  = "tcp"
  from_port                    = var.db_port
  to_port                      = var.db_port
  referenced_security_group_id = aws_security_group.eks_node.id
}

resource "aws_vpc_security_group_ingress_rule" "rds_from_bastion" {
  security_group_id            = aws_security_group.rds.id
  description                  = "DB admin from bastion"
  ip_protocol                  = "tcp"
  from_port                    = var.db_port
  to_port                      = var.db_port
  referenced_security_group_id = aws_security_group.bastion.id
}

resource "aws_vpc_security_group_ingress_rule" "rds_additional" {
  for_each = toset(var.rds_additional_allowed_cidrs)

  security_group_id = aws_security_group.rds.id
  description       = "DB access from ${each.value}"
  ip_protocol       = "tcp"
  from_port         = var.db_port
  to_port           = var.db_port
  cidr_ipv4         = each.value
}

# --- 5-2. Outbound -----------------------------------------------------------
# ALB -> EKS Node (Target Port 기준)
resource "aws_vpc_security_group_egress_rule" "alb_to_eks_node" {
  security_group_id            = aws_security_group.alb.id
  description                  = "To EKS node (target port)"
  ip_protocol                  = "tcp"
  from_port                    = var.eks_node_target_port
  to_port                      = var.eks_node_target_port
  referenced_security_group_id = aws_security_group.eks_node.id
}

# Bastion / EKS Node / RDS: 기본 설정(All Traffic), 추후 필요 시 제한
resource "aws_vpc_security_group_egress_rule" "bastion_all" {
  security_group_id = aws_security_group.bastion.id
  ip_protocol       = "-1"
  cidr_ipv4         = var.egress_all_cidr
}

resource "aws_vpc_security_group_egress_rule" "eks_node_all" {
  security_group_id = aws_security_group.eks_node.id
  ip_protocol       = "-1"
  cidr_ipv4         = var.egress_all_cidr
}

resource "aws_vpc_security_group_egress_rule" "rds_all" {
  security_group_id = aws_security_group.rds.id
  ip_protocol       = "-1"
  cidr_ipv4         = var.egress_all_cidr
}
