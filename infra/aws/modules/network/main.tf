###############################################################################
# Network Module
# - VPC 1, Subnet 6, IGW 1, NAT 1(single) 또는 2(per_az), Route Table 4, SG 4
###############################################################################

#------------------------------------------------------------------------------
# Locals
#------------------------------------------------------------------------------
locals {
  # single: a만 / per_az: a, c 모두
  nat_keys = var.nat_gateway_mode == "per_az" ? ["a"] : keys(var.public_subnets)
}

#------------------------------------------------------------------------------
# 1. VPC, Subnet
#------------------------------------------------------------------------------
resource "aws_vpc" "this" {
  cidr_block           = var.vpc_cidr
  enable_dns_support   = true # DNS 확인 활성화 (EKS, RDS)
  enable_dns_hostnames = true # DNS 호스트 이름 활성화

  tags = { Name = "${var.name_prefix}-Main-VPC" }
}

resource "aws_subnet" "public" {
  for_each = var.public_subnets

  vpc_id                  = aws_vpc.this.id
  cidr_block              = each.value.cidr
  availability_zone       = each.value.az
  map_public_ip_on_launch = true

  tags = {
    Name                     = "${var.name_prefix}-PublicSN-${each.key}"
    "kubernetes.io/role/elb" = "1" # AWS LB Controller가 public ALB 배치 시 탐색
  }
}

resource "aws_subnet" "private_app" {
  for_each = var.private_app_subnets

  vpc_id            = aws_vpc.this.id
  cidr_block        = each.value.cidr
  availability_zone = each.value.az

  tags = {
    Name                              = "${var.name_prefix}-PrivateSN-APP-${each.key}"
    "kubernetes.io/role/internal-elb" = "1" # internal LB 배치 시 탐색
  }
}

resource "aws_subnet" "private_db" {
  for_each = var.private_db_subnets

  vpc_id            = aws_vpc.this.id
  cidr_block        = each.value.cidr
  availability_zone = each.value.az

  tags = { Name = "${var.name_prefix}-PrivateSN-DB-${each.key}" } # K8s 태그 불필요
}

#------------------------------------------------------------------------------
# 2. Internet Gateway
#------------------------------------------------------------------------------
resource "aws_internet_gateway" "this" {
  vpc_id = aws_vpc.this.id

  tags = { Name = "${var.name_prefix}-IGW" }
}

#------------------------------------------------------------------------------
# 3. NAT Gateway, EIP (single: 1개 / per_az: 2개)
#------------------------------------------------------------------------------
resource "aws_eip" "nat" {
  for_each = toset(local.nat_keys)

  domain = "vpc"

  tags = { Name = "${var.name_prefix}-NAT-EIP-${each.key}" }

  depends_on = [aws_internet_gateway.this]
}

resource "aws_nat_gateway" "this" {
  for_each = toset(local.nat_keys)

  allocation_id = aws_eip.nat[each.key].id
  subnet_id     = aws_subnet.public[each.key].id

  tags = { Name = "${var.name_prefix}-NAT-${each.key}" }

  depends_on = [aws_internet_gateway.this]
}

#------------------------------------------------------------------------------
# 4. Route Table (4개: Public 1, Private APP 2, Private DB 1)
#    VPC CIDR -> local 경로는 AWS가 자동 생성
#------------------------------------------------------------------------------
# Public (두 Public Subnet 공유)
resource "aws_route_table" "public" {
  vpc_id = aws_vpc.this.id

  tags = { Name = "${var.name_prefix}-PublicRT" }
}

resource "aws_route" "public_default" {
  route_table_id         = aws_route_table.public.id
  destination_cidr_block = "0.0.0.0/0"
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

  tags = { Name = "${var.name_prefix}-PrivateRT-APP-${each.key}" }
}

resource "aws_route" "private_app_default" {
  for_each = var.private_app_subnets

  route_table_id         = aws_route_table.private_app[each.key].id
  destination_cidr_block = "0.0.0.0/0"
  # single이면 모든 AZ가 NAT a 사용 / per_az이면 같은 AZ의 NAT 사용
  nat_gateway_id = aws_nat_gateway.this[contains(local.nat_keys, each.key) ? each.key : "a"].id
}

resource "aws_route_table_association" "private_app" {
  for_each = aws_subnet.private_app

  subnet_id      = each.value.id
  route_table_id = aws_route_table.private_app[each.key].id
}

# Private DB (두 DB Subnet 공유, 외부 경로 없음)
resource "aws_route_table" "private_db" {
  vpc_id = aws_vpc.this.id

  tags = { Name = "${var.name_prefix}-PrivateRT-DB" }
}

resource "aws_route_table_association" "private_db" {
  for_each = aws_subnet.private_db

  subnet_id      = each.value.id
  route_table_id = aws_route_table.private_db.id
}

#------------------------------------------------------------------------------
# 5. Security Group (4개)
#    규칙은 별도 리소스로 분리해 SG 간 순환 참조를 피한다.
#------------------------------------------------------------------------------
resource "aws_security_group" "alb" {
  name        = "${var.name_prefix}-alb-SG"
  description = "ALB"
  vpc_id      = aws_vpc.this.id

  tags = { Name = "${var.name_prefix}-alb-SG" }
}

resource "aws_security_group" "bastion" {
  name        = "${var.name_prefix}-bastion-SG"
  description = "Bastion"
  vpc_id      = aws_vpc.this.id

  tags = { Name = "${var.name_prefix}-bastion-SG" }
}

resource "aws_security_group" "eks_node" {
  name        = "${var.name_prefix}-EKS-node-SG"
  description = "EKS Node"
  vpc_id      = aws_vpc.this.id

  tags = { Name = "${var.name_prefix}-EKS-node-SG" }
}

resource "aws_security_group" "rds" {
  name        = "${var.name_prefix}-RDS-SG"
  description = "RDS"
  vpc_id      = aws_vpc.this.id

  tags = { Name = "${var.name_prefix}-RDS-SG" }
}

# --- 5-1. Inbound ------------------------------------------------------------
# ALB: HTTPS 서비스 / HTTP는 HTTPS Redirect용
resource "aws_vpc_security_group_ingress_rule" "alb_https" {
  security_group_id = aws_security_group.alb.id
  description       = "HTTPS service"
  ip_protocol       = "tcp"
  from_port         = 443
  to_port           = 443
  cidr_ipv4         = "0.0.0.0/0"
}

resource "aws_vpc_security_group_ingress_rule" "alb_http" {
  security_group_id = aws_security_group.alb.id
  description       = "HTTPS redirect"
  ip_protocol       = "tcp"
  from_port         = 80
  to_port           = 80
  cidr_ipv4         = "0.0.0.0/0"
}

# Bastion: 지정한 공인 IP에서만 SSH (사용 시에만 허용 권장)
resource "aws_vpc_security_group_ingress_rule" "bastion_ssh" {
  for_each = toset(var.bastion_allowed_cidrs)

  security_group_id = aws_security_group.bastion.id
  description       = "SSH from ${each.value}"
  ip_protocol       = "tcp"
  from_port         = 22
  to_port           = 22
  cidr_ipv4         = each.value
}

# EKS Node: ALB에서 WEB 트래픽
resource "aws_vpc_security_group_ingress_rule" "eks_node_from_alb" {
  security_group_id            = aws_security_group.eks_node.id
  description                  = "WEB traffic from ALB"
  ip_protocol                  = "tcp"
  from_port                    = 80
  to_port                      = 80
  referenced_security_group_id = aws_security_group.alb.id
}

# RDS: EKS Node(DB 접속), Bastion(DB 관리)
resource "aws_vpc_security_group_ingress_rule" "rds_from_eks_node" {
  security_group_id            = aws_security_group.rds.id
  description                  = "DB access from EKS node"
  ip_protocol                  = "tcp"
  from_port                    = 5432
  to_port                      = 5432
  referenced_security_group_id = aws_security_group.eks_node.id
}

resource "aws_vpc_security_group_ingress_rule" "rds_from_bastion" {
  security_group_id            = aws_security_group.rds.id
  description                  = "DB admin from bastion"
  ip_protocol                  = "tcp"
  from_port                    = 5432
  to_port                      = 5432
  referenced_security_group_id = aws_security_group.bastion.id
}

# TODO: Tailscale 적용 시 RDS 5432 Inbound(Azure 논리 복제) 규칙 추가

# --- 5-2. Outbound -----------------------------------------------------------
# ALB -> EKS Node (TCP 80, Target Port 기준)
resource "aws_vpc_security_group_egress_rule" "alb_to_eks_node" {
  security_group_id            = aws_security_group.alb.id
  description                  = "To EKS node (target port)"
  ip_protocol                  = "tcp"
  from_port                    = 80
  to_port                      = 80
  referenced_security_group_id = aws_security_group.eks_node.id
}

# Bastion / EKS Node / RDS: 기본 설정(All Traffic), 추후 필요 시 제한
resource "aws_vpc_security_group_egress_rule" "bastion_all" {
  security_group_id = aws_security_group.bastion.id
  ip_protocol       = "-1"
  cidr_ipv4         = "0.0.0.0/0"
}

resource "aws_vpc_security_group_egress_rule" "eks_node_all" {
  security_group_id = aws_security_group.eks_node.id
  ip_protocol       = "-1"
  cidr_ipv4         = "0.0.0.0/0"
}

resource "aws_vpc_security_group_egress_rule" "rds_all" {
  security_group_id = aws_security_group.rds.id
  ip_protocol       = "-1"
  cidr_ipv4         = "0.0.0.0/0"
}
