###############################################################################
# Bastion Module Outputs
###############################################################################

output "instance_id" {
  description = "Bastion EC2 인스턴스 ID"
  value       = aws_instance.this.id
}

output "instance_name" {
  description = "Bastion EC2 인스턴스 이름"
  value       = aws_instance.this.tags["Name"]
}

output "public_ip" {
  description = "Bastion EC2 공인 IPv4 주소"
  value       = aws_instance.this.public_ip
}

output "private_ip" {
  description = "Bastion EC2 사설 IPv4 주소"
  value       = aws_instance.this.private_ip
}

output "public_dns" {
  description = "Bastion EC2 Public DNS"
  value       = aws_instance.this.public_dns
}

output "subnet_id" {
  description = "Bastion EC2가 위치한 Subnet ID"
  value       = aws_instance.this.subnet_id
}

output "security_group_ids" {
  description = "Bastion EC2에 적용된 Security Group ID"
  value       = aws_instance.this.vpc_security_group_ids
}

output "availability_zone" {
  description = "Bastion EC2 가용 영역"
  value       = aws_instance.this.availability_zone
}
