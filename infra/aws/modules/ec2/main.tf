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
  ami                  = data.aws_ssm_parameter.al2023.value
  instance_type        = var.bastion_instance_type
  key_name             = var.bastion_key_name
  iam_instance_profile = var.bastion_instance_profile_name

  # 네트워크 설정
  subnet_id                   = var.bastion_subnet_id
  vpc_security_group_ids      = var.bastion_security_group_ids
  associate_public_ip_address = var.bastion_associate_public_ip_address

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
  tags = merge(var.bastion_tags, {
    Name = var.bastion_instance_name
  })

  volume_tags = merge(var.bastion_tags, {
    Name = "${var.bastion_instance_name}-RootVolume"
  })

  user_data = <<-EOF
  #!/bin/bash
  set -e

  export DEBIAN_FRONTEND=noninteractive

  apt-get update

  apt-get install -y \
    mysql-client \
    jq \
    curl \
    unzip \
    ca-certificates

  if ! command -v aws >/dev/null 2>&1; then
    case "$(uname -m)" in
      x86_64) ARCH=x86_64 ;;
      aarch64) ARCH=aarch64 ;;
      *) exit 1 ;;
    esac

    curl -fsSL \
      "https://awscli.amazonaws.com/awscli-exe-linux-$ARCH.zip" \
      -o /tmp/awscliv2.zip

    unzip -q /tmp/awscliv2.zip -d /tmp
    /tmp/aws/install
  fi

  if ! snap list amazon-ssm-agent >/dev/null 2>&1; then
    snap install amazon-ssm-agent --classic
  fi

  snap start amazon-ssm-agent
EOF

}
