#------------------------------------------------------------------------------
# 기본
#------------------------------------------------------------------------------
variable "name_prefix" {
  description = "리소스 명명규칙 접두사"
  type        = string
  default     = "SOL"
}

variable "tags" {
  description = "모든 리소스에 추가할 공통 태그 (provider default_tags와 별개)"
  type        = map(string)
  default     = {}
}

variable "resource_names" {
  description = <<-EOT
    리소스 이름 중간 부분 재정의. 최종 이름은 "<name_prefix>-<값>[-<AZ key>]" 형태.
    허용 키: vpc, public_subnet, private_app_subnet, private_db_subnet, igw, nat, nat_eip,
             public_rt, private_app_rt, private_db_rt, alb_sg, bastion_sg, eks_node_sg, rds_sg
    지정하지 않은 키는 기본값을 사용한다.
  EOT
  type        = map(string)
  default     = {}

  validation {
    condition = alltrue([for k in keys(var.resource_names) : contains([
      "vpc", "public_subnet", "private_app_subnet", "private_db_subnet", "igw", "nat", "nat_eip",
      "public_rt", "private_app_rt", "private_db_rt", "alb_sg", "bastion_sg", "eks_node_sg", "rds_sg",
    ], k)])
    error_message = "resource_names에 허용되지 않는 키가 있습니다. 변수 설명의 허용 키를 확인하세요."
  }
}

#------------------------------------------------------------------------------
# VPC
#------------------------------------------------------------------------------
variable "vpc_cidr" {
  description = "VPC CIDR"
  type        = string
  default     = "10.10.0.0/16"

  validation {
    condition     = can(cidrnetmask(var.vpc_cidr))
    error_message = "vpc_cidr이 올바른 CIDR 형식이 아닙니다."
  }
}

variable "enable_dns_support" {
  description = "VPC DNS 확인 활성화 (EKS, RDS 사용 시 true)"
  type        = bool
  default     = true
}

variable "enable_dns_hostnames" {
  description = "VPC DNS 호스트 이름 활성화 (EKS, RDS 사용 시 true)"
  type        = bool
  default     = true
}

#------------------------------------------------------------------------------
# Subnet
#------------------------------------------------------------------------------
variable "public_subnets" {
  description = "Public Subnet (key = AZ 접미사)"
  type = map(object({
    cidr = string
    az   = string
  }))
  default = {
    a = { cidr = "10.10.1.0/24", az = "ap-northeast-2a" }
    c = { cidr = "10.10.2.0/24", az = "ap-northeast-2c" }
  }
}

variable "private_app_subnets" {
  description = "Private APP Subnet (EKS Node 및 Pod)"
  type = map(object({
    cidr = string
    az   = string
  }))
  default = {
    a = { cidr = "10.10.11.0/24", az = "ap-northeast-2a" }
    c = { cidr = "10.10.12.0/24", az = "ap-northeast-2c" }
  }
}

variable "private_db_subnets" {
  description = "Private DB Subnet (RDS)"
  type = map(object({
    cidr = string
    az   = string
  }))
  default = {
    a = { cidr = "10.10.21.0/24", az = "ap-northeast-2a" }
    c = { cidr = "10.10.22.0/24", az = "ap-northeast-2c" }
  }
}

variable "map_public_ip_on_launch" {
  description = "Public Subnet에서 시작하는 인스턴스에 공인 IP 자동 할당"
  type        = bool
  default     = true
}

variable "public_subnet_tags" {
  description = "Public Subnet 추가 태그 (기본: AWS LB Controller가 public ALB 배치 Subnet을 찾는 태그)"
  type        = map(string)
  default     = { "kubernetes.io/role/elb" = "1" }
}

variable "private_app_subnet_tags" {
  description = "Private APP Subnet 추가 태그 (기본: internal LB 배치 Subnet 탐색 태그)"
  type        = map(string)
  default     = { "kubernetes.io/role/internal-elb" = "1" }
}

variable "private_db_subnet_tags" {
  description = "Private DB Subnet 추가 태그"
  type        = map(string)
  default     = {}
}

#------------------------------------------------------------------------------
# NAT / 라우팅
#------------------------------------------------------------------------------
variable "nat_gateway_mode" {
  description = "single: nat_primary_az_key의 Public Subnet에만 NAT / per_az: Public Subnet마다 NAT"
  type        = string
  default     = "single"

  validation {
    condition     = contains(["single", "per_az"], var.nat_gateway_mode)
    error_message = "nat_gateway_mode는 'single' 또는 'per_az'만 가능합니다."
  }
}

variable "nat_primary_az_key" {
  description = "single 모드에서 NAT를 둘 AZ key (public_subnets의 key)"
  type        = string
  default     = "a"
}

variable "default_route_cidr" {
  description = "Public(IGW), Private APP(NAT)의 기본 경로 대상 CIDR"
  type        = string
  default     = "0.0.0.0/0"
}

#------------------------------------------------------------------------------
# Security Group
#------------------------------------------------------------------------------
variable "alb_allowed_cidrs" {
  description = "ALB 접근 허용 CIDR (서비스 공개 범위)"
  type        = list(string)
  default     = ["0.0.0.0/0"]
}

variable "alb_https_port" {
  description = "ALB HTTPS 포트"
  type        = number
  default     = 443
}

variable "alb_http_port" {
  description = "ALB HTTP 포트 (HTTPS Redirect용)"
  type        = number
  default     = 80
}

variable "eks_node_target_port" {
  description = "ALB -> EKS Node 대상 포트 (ALB Outbound, Node Inbound)"
  type        = number
  default     = 80
}

variable "bastion_ssh_port" {
  description = "Bastion SSH 포트"
  type        = number
  default     = 22
}

variable "bastion_allowed_cidrs" {
  description = "Bastion SSH 허용 공인 IP 목록 (예: 학원, 집). 반드시 /32 형태 권장"
  type        = list(string)

  validation {
    condition     = !contains(var.bastion_allowed_cidrs, "0.0.0.0/0")
    error_message = "Bastion SSH를 0.0.0.0/0으로 열 수 없습니다."
  }
}

variable "db_port" {
  description = "RDS(MySQL) 포트"
  type        = number
  default     = 3306
}

#variable "db_port" {
#  description = "RDS(PostgreSQL) 포트"
#  type        = number
#  default     = 5432
#}

variable "rds_additional_allowed_cidrs" {
  description = "RDS 접근을 추가로 허용할 CIDR (예: Tailscale 출발지, Azure 논리 복제)"
  type        = list(string)
  default     = []
}

variable "egress_all_cidr" {
  description = "Bastion, EKS Node, RDS Outbound(All Traffic) 대상 CIDR"
  type        = string
  default     = "0.0.0.0/0"
}


#------------------------------------------------------------------------------
# AZ-c EC2 MySQL replica (training / manual failover)
#  무료플랜 계정에서 RDS DB Multi-AZ를 지원하지 않으므로, 
#  AZ-c에 EC2 MySQL standby를 만들어서 수동 장애조치(failover)용으로 사용한다.
#------------------------------------------------------------------------------
variable "enable_mysql_replica" {
  description = "Allow only DB-c to use existing NAT for replica package installation"
  type        = bool
  default     = false
}
