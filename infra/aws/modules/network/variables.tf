variable "name_prefix" {
  description = "리소스 명명규칙 접두사"
  type        = string
  default     = "SOL"
}

variable "vpc_cidr" {
  type    = string
  default = "10.10.0.0/16"
}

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

variable "nat_gateway_mode" {
  description = "single: AZ-a Public Subnet에만 NAT / per_az: AZ-a, AZ-c 각각 NAT"
  type        = string
  default     = "single"

  validation {
    condition     = contains(["single", "per_az"], var.nat_gateway_mode)
    error_message = "nat_gateway_mode는 'single' 또는 'per_az'만 가능합니다."
  }
}

variable "bastion_allowed_cidrs" {
  description = "Bastion SSH(22) 허용 공인 IP 목록 (예: 학원, 집). 반드시 /32 형태 권장"
  type        = list(string)

  validation {
    condition     = !contains(var.bastion_allowed_cidrs, "0.0.0.0/0")
    error_message = "Bastion SSH를 0.0.0.0/0으로 열 수 없습니다."
  }
}
