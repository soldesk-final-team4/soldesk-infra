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

variable "aws_region" {
  description = "AWS Region"
  type        = string
  default     = "ap-northeast-2"
}

variable "aws_account_id" {
  description = "AWS Account ID"
  type        = string
}

variable "name_prefix" {
  description = "리소스 명명규칙 접두사"
  type        = string
  default     = "SOL"
}

variable "vpc_cidr" {
  description = "VPC CIDR"
  type        = string
  default     = "10.10.0.0/16"
}

variable "nat_gateway_mode" {
  description = "single: AZ-a에만 NAT / per_az: AZ-a, AZ-c 각각 NAT"
  type        = string
  default     = "single" # 개발: single, 가용성 필요 시 per_az

  validation {
    condition     = contains(["single", "per_az"], var.nat_gateway_mode)
    error_message = "nat_gateway_mode는 'single' 또는 'per_az'만 가능합니다."
  }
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
