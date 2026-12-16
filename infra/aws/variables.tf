#------------------------------------------------------------------------------
# 프로젝트 / Provider
#------------------------------------------------------------------------------
variable "project_name" {
  description = "Project name"
  type        = string
  default     = "soldesk"
}

variable "environment" {
  description = "Deployment environment"
  type        = string
  default     = "dev"
}

variable "team" {
  description = "팀 이름 (공통 태그)"
  type        = string
  default     = "Team4"
}

variable "extra_tags" {
  description = "provider default_tags에 추가할 공통 태그"
  type        = map(string)
  default     = {}
}

variable "aws_region" {
  description = "AWS Region"
  type        = string
  default     = "ap-northeast-2"
}

variable "aws_account_id" {
  description = "AWS Account ID (12자리). terraform.tfvars로 입력"
  type        = string

  validation {
    condition     = can(regex("^[0-9]{12}$", var.aws_account_id))
    error_message = "aws_account_id는 12자리 숫자여야 합니다."
  }
}

#------------------------------------------------------------------------------
# Network: 기본
#------------------------------------------------------------------------------
variable "name_prefix" {
  description = "리소스 명명규칙 접두사"
  type        = string
  default     = "SOL"
}

variable "resource_names" {
  description = "리소스 이름 중간 부분 재정의 (허용 키는 모듈 variables.tf 참고). 비워 두면 기본값 사용"
  type        = map(string)
  default     = {}
}

#------------------------------------------------------------------------------
# Network: VPC
#------------------------------------------------------------------------------
variable "vpc_cidr" {
  description = "VPC CIDR"
  type        = string
  default     = "10.10.0.0/16"
}

variable "enable_dns_support" {
  description = "VPC DNS 확인 활성화"
  type        = bool
  default     = true
}

variable "enable_dns_hostnames" {
  description = "VPC DNS 호스트 이름 활성화"
  type        = bool
  default     = true
}

#------------------------------------------------------------------------------
# Network: Subnet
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
  description = "Public Subnet 인스턴스 공인 IP 자동 할당"
  type        = bool
  default     = true
}

variable "public_subnet_tags" {
  description = "Public Subnet 추가 태그 (AWS LB Controller용)"
  type        = map(string)
  default     = { "kubernetes.io/role/elb" = "1" }
}

variable "private_app_subnet_tags" {
  description = "Private APP Subnet 추가 태그 (internal LB용)"
  type        = map(string)
  default     = { "kubernetes.io/role/internal-elb" = "1" }
}

variable "private_db_subnet_tags" {
  description = "Private DB Subnet 추가 태그"
  type        = map(string)
  default     = {}
}

#------------------------------------------------------------------------------
# Network: NAT / 라우팅
#------------------------------------------------------------------------------
variable "nat_gateway_mode" {
  description = "single: nat_primary_az_key에만 NAT / per_az: Public Subnet마다 NAT"
  type        = string
  default     = "per_az" # 개발: single, 가용성 필요 시 per_az

  validation {
    condition     = contains(["single", "per_az"], var.nat_gateway_mode)
    error_message = "nat_gateway_mode는 'single' 또는 'per_az'만 가능합니다."
  }
}

variable "nat_primary_az_key" {
  description = "single 모드에서 NAT를 둘 AZ key"
  type        = string
  default     = "a"
}

variable "default_route_cidr" {
  description = "기본 경로 대상 CIDR"
  type        = string
  default     = "0.0.0.0/0"
}

#------------------------------------------------------------------------------
# Network: Security Group
#------------------------------------------------------------------------------
variable "alb_allowed_cidrs" {
  description = "ALB 접근 허용 CIDR"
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
  description = "ALB -> EKS Node 대상 포트"
  type        = number
  default     = 80
}

variable "bastion_ssh_port" {
  description = "Bastion SSH 포트"
  type        = number
  default     = 22
}

variable "bastion_allowed_cidrs" {
  description = "Bastion SSH(22) 허용 공인 IP 목록 (/32 권장)"
  type        = list(string)

  # TODO: 실제 공인 IP로 교체. 아래는 문서용 예시 주소라 그대로 쓰면 접속되지 않습니다.
  # 커밋하기 싫다면 default를 지우고 terraform.tfvars(.gitignore 처리)로 분리하세요.
  default = [
    "203.0.113.10/32", # 학원 공인 IP
    "203.0.113.20/32", # 집 공인 IP
  ]

  validation {
    condition     = !contains(var.bastion_allowed_cidrs, "0.0.0.0/0")
    error_message = "Bastion SSH를 0.0.0.0/0으로 열 수 없습니다."
  }
}

#variable "db_port" {
#  description = "RDS(PostgreSQL) 포트"
#  type        = number
#  default     = 5432
#}

variable "db_port" {
  description = "RDS(MySQL) 포트"
  type        = number
  default     = 3306
}

variable "rds_additional_allowed_cidrs" {
  description = "RDS 접근 추가 허용 CIDR (Tailscale 출발지 등)"
  type        = list(string)
  default     = []
}

variable "egress_all_cidr" {
  description = "Bastion, EKS Node, RDS Outbound 대상 CIDR"
  type        = string
  default     = "0.0.0.0/0"
}




#------------------------------------------------------------------------------
# Bastion
#------------------------------------------------------------------------------
variable "bastion_instance_type" {
  description = "Bastion EC2 인스턴스 유형"
  type        = string
  default     = "t3.micro"
}

variable "bastion_key_name" {
  description = "Bastion EC2에 적용할 기존 Key Pair 이름"
  type        = string
  default     = "new_key"
}



#------------------------------------------------------------------------------
# Cognito Callback URL
#  * 향후 Route 53과 ACM을 구축하면 다음처럼 실제 서비스 URL을 추가
#------------------------------------------------------------------------------

variable "cognito_callback_urls" {
  description = "Cognito Callback and Logout URLs"
  type        = list(string)

  default = [
    "http://localhost:8080/"
    #    "https://YOUR_SERVICE_DOMAIN/"
  ]
}


#------------------------------------------------------------------------------
# AZ-c EC2 MySQL replica (training / manual failover)
#  무료플랜 계정에서 RDS DB Multi-AZ를 지원하지 않으므로, 
#  AZ-c에 EC2 MySQL standby를 만들어서 수동 장애조치(failover)용으로 사용한다.
#------------------------------------------------------------------------------

variable "mysql_engine_version" {
  description = "Exact MySQL 8.4 patch for both RDS and the EC2 replica image"
  type        = string
  default     = "8.4.13"
  nullable    = false

  validation {
    condition     = can(regex("^8\\.4\\.[0-9]+$", var.mysql_engine_version))
    error_message = "Pin a full MySQL 8.4 patch supported by RDS and the official Docker image."
  }
}

variable "enable_mysql_replica" {
  description = "Create EC2 MySQL standby and its DB-c NAT route"
  type        = bool
  default     = true
}

variable "mysql_replica_instance_type" {
  description = "Amazon Linux 2023 x86_64 instance type"
  type        = string
  default     = "t3.micro"
}
# -----------------------------------------------------------------------------
# EKS
# -----------------------------------------------------------------------------

variable "cluster_name" {
  description = "Name of the EKS cluster"
  type        = string
}

variable "kubernetes_version" {
  description = "Kubernetes version for the EKS cluster"
  type        = string
}

variable "api_access_cidrs" {
  description = "IPv4 CIDR blocks allowed to access the public EKS API endpoint"
  type        = list(string)
}

variable "eks_admin_role_arn" {
  description = "IAM Role ARN for EKS cluster administration"
  type        = string
}
