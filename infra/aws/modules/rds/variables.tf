#------------------------------------------------------------------------------
# RDS 기본 설정
#------------------------------------------------------------------------------
variable "identifier" {
  description = "RDS 인스턴스 식별자"
  type        = string
  default     = "SOL-mysql-DB"
}

variable "engine_version" {
  description = "루트 모듈에서 EC2와 공유하는 MySQL 패치 버전"
  type        = string
  nullable    = false

  validation {
    condition     = can(regex("^8\\.4\\.[0-9]+$", var.engine_version))
    error_message = "Specify the exact MySQL 8.4 patch version."
  }
}

variable "instance_class" {
  description = "RDS 인스턴스 유형"
  type        = string
  default     = "db.t4g.micro"
}

variable "db_name" {
  description = "최초 생성할 MySQL 데이터베이스명"
  type        = string
  default     = "soldining"
}

variable "db_username" {
  description = "MySQL 관리자 계정명"
  type        = string
  default     = "admin"
}


#------------------------------------------------------------------------------
# 네트워크 설정
#------------------------------------------------------------------------------
variable "db_subnet_ids" {
  description = "RDS DB Subnet Group에 사용할 Private DB Subnet ID 목록"
  type        = list(string)

  validation {
    condition     = length(distinct(var.db_subnet_ids)) >= 2
    error_message = "DB Subnet Group에는 최소 2개의 Subnet이 필요합니다."
  }
}

variable "availability_zone" {
  description = "Single-AZ RDS 인스턴스 배치 가용 영역"
  type        = string
  default     = "ap-northeast-2a"
}

variable "rds_security_group_id" {
  description = "RDS 인스턴스에 적용할 Security Group ID"
  type        = string
}

variable "multi_az" {
  description = "RDS MySQL Multi-AZ 배포 활성화 여부"
  type        = bool
  default     = false
}

#------------------------------------------------------------------------------
# 스토리지 설정
#------------------------------------------------------------------------------
variable "allocated_storage" {
  description = "RDS 스토리지 용량 (GiB)"
  type        = number
  default     = 20
}


#------------------------------------------------------------------------------
# 백업 및 삭제 설정
#------------------------------------------------------------------------------
variable "backup_retention_period" {
  description = "자동 백업 보존 기간 (일)"
  type        = number
  default     = 1
}

variable "deletion_protection" {
  description = "RDS 삭제 방지 활성화 여부"
  type        = bool
  default     = false
}

variable "skip_final_snapshot" {
  description = "RDS 삭제 시 최종 스냅샷 생성 생략 여부"
  type        = bool
  default     = true
}
