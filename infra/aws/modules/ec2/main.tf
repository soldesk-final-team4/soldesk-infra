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
  source_dest_check = var.source_dest_check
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

  #----------------------------------------------------------------------------
  # Bastion 초기 환경 구성 (Amazon Linux 2023)
  #----------------------------------------------------------------------------

  user_data_replace_on_change = true

  user_data = <<-EOF
    #!/bin/bash
    set -euo pipefail

    echo "===== Bastion Initialization Start ====="

    # MySQL Client 및 필수 패키지 설치
    dnf install -y mariadb105 jq unzip ca-certificates

    # SSM Agent 활성화
    systemctl enable --now amazon-ssm-agent

    # 설치 결과 확인
    aws --version
    mysql --version
    jq --version
    curl --version

    # Install the router bootstrap without putting an auth key in user_data.
    printf '%s' '${filebase64("${path.module}/configure-tailscale.sh")}' | base64 -d > /usr/local/sbin/sol-aws-configure-tailscale
    chmod 0700 /usr/local/sbin/sol-aws-configure-tailscale
    printf '%s' '${filebase64("${path.module}/sol-aws-tailscale.service")}' | base64 -d > /etc/systemd/system/sol-aws-tailscale.service
    chmod 0644 /etc/systemd/system/sol-aws-tailscale.service
    systemctl daemon-reload
    systemctl enable --now --no-block sol-aws-tailscale.service

    echo "===== Bastion Initialization Complete ====="
  EOF

}
