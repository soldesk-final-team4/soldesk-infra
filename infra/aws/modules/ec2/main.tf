###############################################################################
# Bastion Module
# - Amazon Linux 2023
# - Public Subnet
# - SSH Tunneling
# - 기존 Network Module의 Subnet 및 Security Group 사용
###############################################################################

#------------------------------------------------------------------------------
# 1. Amazon Linux 2023 AMI 조회
#------------------------------------------------------------------------------
data "aws_ssm_parameter" "al2023" {
  name = var.ami_ssm_parameter
}

#------------------------------------------------------------------------------
# 2. Bastion EC2
#------------------------------------------------------------------------------
resource "aws_instance" "this" {

  # 기본 설정
  ami           = data.aws_ssm_parameter.al2023.value
  instance_type = var.instance_type
  key_name      = var.key_name

  # 네트워크 설정
  subnet_id                   = var.subnet_id
  vpc_security_group_ids      = var.security_group_ids
  associate_public_ip_address = var.associate_public_ip_address

  # Root EBS Volume
  root_block_device {
    volume_type           = var.root_volume_type
    volume_size           = var.root_volume_size
    encrypted             = true
    delete_on_termination = true
  }

  # IMDSv2 보안 설정
  metadata_options {
    http_endpoint               = "enabled"
    http_tokens                 = "required"
    http_put_response_hop_limit = 1
  }

  # 태그
  tags = merge(var.tags, {
    Name = var.instance_name
  })

  volume_tags = merge(var.tags, {
    Name = "${var.instance_name}-RootVolume"
  })
}
