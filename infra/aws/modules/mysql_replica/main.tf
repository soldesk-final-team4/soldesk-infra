# Amazon Linux 2023 x86_64 (same AMI family as Bastion)
data "aws_ssm_parameter" "al2023" {
  name = "/aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-x86_64"
}

resource "aws_security_group" "this" {
  name        = "${var.name_prefix}-MySQL-Replica-SG"
  description = "Private MySQL standby"
  vpc_id      = var.vpc_id

  tags = {
    Name = "${var.name_prefix}-MySQL-Replica-SG"
  }
}

resource "aws_vpc_security_group_ingress_rule" "ssh_from_bastion" {
  security_group_id            = aws_security_group.this.id
  referenced_security_group_id = var.bastion_sg_id
  ip_protocol                  = "tcp"
  from_port                    = var.ssh_port
  to_port                      = var.ssh_port
}

resource "aws_vpc_security_group_ingress_rule" "mysql_from_private" {
  for_each = {
    bastion = var.bastion_sg_id
    eks     = var.eks_node_sg_id
  }

  security_group_id            = aws_security_group.this.id
  referenced_security_group_id = each.value
  ip_protocol                  = "tcp"
  from_port                    = var.db_port
  to_port                      = var.db_port
}

# Replica initiates the replication connection to RDS (not vice versa).
resource "aws_vpc_security_group_ingress_rule" "rds_from_replica" {
  security_group_id            = var.rds_sg_id
  referenced_security_group_id = aws_security_group.this.id
  ip_protocol                  = "tcp"
  from_port                    = var.db_port
  to_port                      = var.db_port
}

resource "aws_vpc_security_group_egress_rule" "to_rds" {
  security_group_id            = aws_security_group.this.id
  referenced_security_group_id = var.rds_sg_id
  ip_protocol                  = "tcp"
  from_port                    = var.db_port
  to_port                      = var.db_port
}

# Download packages, Docker image and RDS trust bundle via existing NAT.
resource "aws_vpc_security_group_egress_rule" "package_download" {
  for_each = toset(["80", "443"])

  security_group_id = aws_security_group.this.id
  ip_protocol       = "tcp"
  from_port         = tonumber(each.value)
  to_port           = tonumber(each.value)
  cidr_ipv4         = "0.0.0.0/0"
}

resource "aws_instance" "this" {
  ami                         = data.aws_ssm_parameter.al2023.value
  instance_type               = var.instance_type
  subnet_id                   = var.subnet_id
  vpc_security_group_ids      = [aws_security_group.this.id]
  key_name                    = var.key_name
  associate_public_ip_address = false
  iam_instance_profile        = aws_iam_instance_profile.secrets.name

  root_block_device {
    volume_type           = "gp3"
    volume_size           = var.root_volume_size
    encrypted             = true
    delete_on_termination = true
  }

  credit_specification {
    cpu_credits = "standard"
  }

  metadata_options {
    http_endpoint               = "enabled"
    http_tokens                 = "required"
    http_put_response_hop_limit = 1
  }

  # No passwords in Terraform state or user_data.
  user_data = templatefile("${path.module}/user_data.sh.tftpl", {
    mysql_image         = var.mysql_image
    admin_secret_arn    = aws_secretsmanager_secret.admin.arn
    admin_secret_script = file("${path.module}/manage_admin_secret.py")
  })
  user_data_replace_on_change = false

  # Do not replace a live database solely because the latest AMI changes.
  lifecycle {
    ignore_changes = [ami]
  }

  tags = {
    Name    = "${var.name_prefix}-MySQL-Replica-EC2"
    Project = "SOL-Dining"
    Role    = "Standby-DB"
  }

  volume_tags = {
    Name = "${var.name_prefix}-MySQL-Replica-RootVolume"
  }

  depends_on = [
    aws_iam_role_policy.secrets,
    aws_iam_role_policy_attachment.replica_ssm,
    aws_vpc_security_group_egress_rule.package_download,
    aws_vpc_security_group_egress_rule.to_rds,
    aws_vpc_security_group_ingress_rule.rds_from_replica
  ]
}
