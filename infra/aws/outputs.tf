#------------------------------------------------------------------------------
# network Outputs
#------------------------------------------------------------------------------
output "vpc_id" {
  value = module.network.vpc_id
}

output "public_subnet_ids" {
  value = module.network.public_subnet_ids
}

output "private_app_subnet_ids" {
  value = module.network.private_app_subnet_ids
}

output "private_db_subnet_ids" {
  value = module.network.private_db_subnet_ids
}

output "security_group_ids" {
  value = module.network.security_group_ids
}

output "nat_public_ips" {
  value = module.network.nat_public_ips
}



#------------------------------------------------------------------------------
# RDS MySQL Outputs
#------------------------------------------------------------------------------
output "rds_instance_id" {
  value = module.rds.db_instance_id
}

output "rds_endpoint" {
  value = module.rds.db_endpoint
}

output "rds_address" {
  value = module.rds.db_address
}

output "rds_port" {
  value = module.rds.db_port
}

output "rds_db_name" {
  value = module.rds.db_name
}

output "rds_username" {
  value = module.rds.db_username
}

output "rds_availability_zone" {
  value = module.rds.db_availability_zone
}

output "rds_secret_arn" {
  value = module.rds.db_secret_arn
}

output "rds_subnet_group_name" {
  value = module.rds.db_subnet_group_name
}


#------------------------------------------------------------------------------
# Bastion Outputs
#------------------------------------------------------------------------------
output "bastion_instance_id" {
  value = module.ec2.bastion_instance_id
}

output "bastion_role_name" {
  value = module.iam.bastion_role_name
}

output "bastion_role_arn" {
  value = module.iam.bastion_role_arn
}

output "bastion_instance_profile_name" {
  value = module.iam.bastion_instance_profile_name
}



#------------------------------------------------------------------------------
# Cognito Outputs
#------------------------------------------------------------------------------

output "cognito_user_pool_id" {
  value = module.cognito.user_pool_id
}

output "cognito_user_pool_arn" {
  value = module.cognito.user_pool_arn
}

output "cognito_client_id" {
  value = module.cognito.client_id
}

output "cognito_domain" {
  value = module.cognito.domain_url
}

output "cognito_lambda_function_name" {
  value = module.cognito.lambda_function_name
}

output "cognito_lambda_role_arn" {
  value = module.iam.cognito_lambda_role_arn
}



#------------------------------------------------------------------------------
# S3 Outputs
#------------------------------------------------------------------------------

output "s3_food_images_bucket_name" {
  description = "음식 이미지 저장용 S3 Bucket 이름"
  value       = module.s3.bucket_name
}

output "s3_food_images_bucket_arn" {
  description = "음식 이미지 저장용 S3 Bucket ARN"
  value       = module.s3.bucket_arn
}

output "s3_food_images_regional_domain_name" {
  description = "음식 이미지 S3 Regional Domain Name"
  value       = module.s3.bucket_regional_domain_name
}



#------------------------------------------------------------------------------
# AZ-c EC2 MySQL replica (training / manual failover)
#  무료플랜 계정에서 RDS DB Multi-AZ를 지원하지 않으므로, 
#  AZ-c에 EC2 MySQL standby를 만들어서 수동 장애조치(failover)용으로 사용한다.
#------------------------------------------------------------------------------

output "mysql_replica_instance_id" {
  value = one(module.mysql_replica[*].instance_id)
}

output "mysql_replica_private_ip" {
  value = one(module.mysql_replica[*].private_ip)
}

output "mysql_replica_security_group_id" {
  value = one(module.mysql_replica[*].security_group_id)
}

output "mysql_replica_admin_secret_arn" {
  description = "ARN only; administrator password is never a Terraform output"
  value       = one(module.mysql_replica[*].admin_secret_arn)
}

output "mysql_replication_secret_arn" {
  description = "RDS to EC2 replication Secret ARN"
  value       = one(module.mysql_replica[*].replication_secret_arn)
}

#------------------------------------------------------------------------------
# WAS Application Secrets
#------------------------------------------------------------------------------

output "rds_app_secret_arn" {
  description = "RDS MySQL WAS application Secret ARN"
  value       = aws_secretsmanager_secret.primary_app.arn
}

output "mysql_replica_app_secret_arn" {
  description = "EC2 MySQL WAS application Secret ARN"
  value       = one(module.mysql_replica[*].app_secret_arn)
}
