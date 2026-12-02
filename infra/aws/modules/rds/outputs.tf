#------------------------------------------------------------------------------
# RDS 인스턴스 정보
#------------------------------------------------------------------------------
output "db_instance_id" {
  description = "RDS 인스턴스 식별자"
  value       = aws_db_instance.this.identifier
}

output "db_instance_arn" {
  description = "RDS 인스턴스 ARN"
  value       = aws_db_instance.this.arn
}

output "db_endpoint" {
  description = "RDS 접속 Endpoint (Host:Port)"
  value       = aws_db_instance.this.endpoint
}

output "db_address" {
  description = "RDS 접속 Host 주소"
  value       = aws_db_instance.this.address
}

output "db_port" {
  description = "RDS 접속 포트"
  value       = aws_db_instance.this.port
}

output "db_name" {
  description = "MySQL 데이터베이스명"
  value       = aws_db_instance.this.db_name
}

output "db_username" {
  description = "MySQL 관리자 계정명"
  value       = aws_db_instance.this.username
}

output "db_availability_zone" {
  description = "RDS 인스턴스가 생성된 가용 영역"
  value       = aws_db_instance.this.availability_zone
}


#------------------------------------------------------------------------------
# RDS Subnet Group 정보
#------------------------------------------------------------------------------
output "db_subnet_group_name" {
  description = "RDS DB Subnet Group 이름"
  value       = aws_db_subnet_group.this.name
}


#------------------------------------------------------------------------------
# Secrets Manager 정보
#------------------------------------------------------------------------------
output "db_secret_arn" {
  description = "RDS 관리자 접속정보가 저장된 Secret ARN"
  value       = aws_db_instance.this.master_user_secret[0].secret_arn
}
