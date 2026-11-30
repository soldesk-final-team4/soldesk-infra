output "vpc_id" {
  value = aws_vpc.this.id
}

output "vpc_cidr" {
  value = aws_vpc.this.cidr_block
}

output "public_subnet_ids" {
  value = { for k, s in aws_subnet.public : k => s.id }
}

output "private_app_subnet_ids" {
  value = { for k, s in aws_subnet.private_app : k => s.id }
}

output "private_db_subnet_ids" {
  value = { for k, s in aws_subnet.private_db : k => s.id }
}

output "nat_gateway_ids" {
  value = { for k, n in aws_nat_gateway.this : k => n.id }
}

output "nat_public_ips" {
  value = { for k, e in aws_eip.nat : k => e.public_ip }
}

output "security_group_ids" {
  value = {
    alb      = aws_security_group.alb.id
    bastion  = aws_security_group.bastion.id
    eks_node = aws_security_group.eks_node.id
    rds      = aws_security_group.rds.id
  }
}
