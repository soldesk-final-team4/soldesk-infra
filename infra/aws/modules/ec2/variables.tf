###############################################################################
# Bastion Module Variables
###############################################################################

#------------------------------------------------------------------------------
# 기본
#------------------------------------------------------------------------------
variable "bastion_instance_name" {
  description = "Bastion EC2 인스턴스 이름"
  type        = string
  default     = "SOL-bastion-EC2"
}

variable "bastion_tags" {
  description = "Bastion 리소스에 적용할 공통 태그"
  type        = map(string)
  default     = {}
}

variable "bastion_instance_profile_name" {
  description = "Bastion EC2 IAM Instance Profile Name"
  type        = string
}

#------------------------------------------------------------------------------
# EC2
#------------------------------------------------------------------------------
variable "ami_ssm_parameter" {
  description = "Amazon Linux 2023 AMI 조회용 SSM Parameter"
  type        = string
  default     = "/aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-x86_64"
}

variable "bastion_instance_type" {
  description = "Bastion EC2 인스턴스 유형"
  type        = string
  default     = "t3.micro"
}

variable "bastion_key_name" {
  description = "기존 EC2 Key Pair 이름"
  type        = string
}

#------------------------------------------------------------------------------
# 네트워크
#------------------------------------------------------------------------------
variable "bastion_subnet_id" {
  description = "Bastion EC2가 위치할 Public Subnet ID"
  type        = string
}

variable "bastion_security_group_ids" {
  description = "Bastion EC2에 적용할 Security Group ID 목록"
  type        = list(string)
}

variable "bastion_associate_public_ip_address" {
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
variable "source_dest_check" {
  description = "Whether to enable source/destination checks on the EC2 instance."
  type        = bool
  default     = true
}
