###############################################################################
# Bastion Module Variables
###############################################################################

#------------------------------------------------------------------------------
# 기본
#------------------------------------------------------------------------------
variable "instance_name" {
  description = "Bastion EC2 인스턴스 이름"
  type        = string
  default     = "SOL-bastion-EC2"
}

variable "tags" {
  description = "Bastion 리소스에 적용할 공통 태그"
  type        = map(string)
  default     = {}
}

#------------------------------------------------------------------------------
# EC2
#------------------------------------------------------------------------------
variable "ami_ssm_parameter" {
  description = "Amazon Linux 2023 AMI 조회용 SSM Parameter"
  type        = string
  default     = "/aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-x86_64"
}

variable "instance_type" {
  description = "Bastion EC2 인스턴스 유형"
  type        = string
  default     = "t3.micro"
}

variable "key_name" {
  description = "기존 EC2 Key Pair 이름"
  type        = string
}

#------------------------------------------------------------------------------
# 네트워크
#------------------------------------------------------------------------------
variable "subnet_id" {
  description = "Bastion EC2가 위치할 Public Subnet ID"
  type        = string
}

variable "security_group_ids" {
  description = "Bastion EC2에 적용할 Security Group ID 목록"
  type        = list(string)
}

variable "associate_public_ip_address" {
  description = "Public IPv4 자동 할당 여부"
  type        = bool
  default     = true
}

#------------------------------------------------------------------------------
# 스토리지
#------------------------------------------------------------------------------
variable "root_volume_type" {
  description = "Root EBS Volume 유형"
  type        = string
  default     = "gp3"
}

variable "root_volume_size" {
  description = "Root EBS Volume 크기 (GiB)"
  type        = number
  default     = 8
}
