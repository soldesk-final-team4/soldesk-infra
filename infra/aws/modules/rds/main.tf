#------------------------------------------------------------------------------
# RDS DB Subnet Group
#------------------------------------------------------------------------------
resource "aws_db_subnet_group" "this" {
  name        = "sol-rds-subnet-group"
  description = "SOL RDS Private DB Subnet Group"

  subnet_ids = var.db_subnet_ids

  tags = {
    Name = "SOL-RDS-SubnetGroup"
  }
}


#------------------------------------------------------------------------------
# RDS MySQL Instance
#------------------------------------------------------------------------------
resource "aws_db_instance" "this" {

  #----------------------------------------------------------------------------
  # 기본 설정
  #----------------------------------------------------------------------------
  identifier     = var.identifier
  engine         = "mysql"
  engine_version = var.engine_version
  instance_class = var.instance_class

  db_name = var.db_name
  port    = 3306


  #----------------------------------------------------------------------------
  # 스토리지 설정
  #----------------------------------------------------------------------------
  allocated_storage     = var.allocated_storage
  storage_type          = "gp3"
  storage_encrypted     = true
  max_allocated_storage = 0


  #----------------------------------------------------------------------------
  # 가용성 및 네트워크 설정
  #----------------------------------------------------------------------------
  multi_az               = var.multi_az
  availability_zone      = var.multi_az ? null : var.availability_zone
  db_subnet_group_name   = aws_db_subnet_group.this.name
  vpc_security_group_ids = [var.rds_security_group_id]
  publicly_accessible    = false


  #----------------------------------------------------------------------------
  # DB 접속정보 - AWS Secrets Manager
  #----------------------------------------------------------------------------
  username                    = var.db_username
  manage_master_user_password = true


  #----------------------------------------------------------------------------
  # 백업 및 복구 설정
  #----------------------------------------------------------------------------
  backup_retention_period = var.backup_retention_period
  backup_window           = "18:00-18:30"

  copy_tags_to_snapshot = true


  #----------------------------------------------------------------------------
  # 유지보수 설정
  #----------------------------------------------------------------------------
  maintenance_window         = "sun:19:00-sun:19:30"
  auto_minor_version_upgrade = false
  apply_immediately          = false


  #----------------------------------------------------------------------------
  # 삭제 및 최종 스냅샷 설정
  #----------------------------------------------------------------------------
  deletion_protection = var.deletion_protection
  skip_final_snapshot = var.skip_final_snapshot

  final_snapshot_identifier = (
    var.skip_final_snapshot ? null : "${var.identifier}-final"
  )

  delete_automated_backups = true


  #----------------------------------------------------------------------------
  # 태그 설정
  #----------------------------------------------------------------------------
  tags = {
    Name    = "SOL-RDS-MySQL"
    Project = "SOL-Dining"
    Role    = "Primary-DB"
  }
}
