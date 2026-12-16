variable "name_prefix" {
  type = string
}

variable "vpc_id" {
  type = string
}

variable "subnet_id" {
  type = string
}

variable "bastion_sg_id" {
  type = string
}

variable "eks_node_sg_id" {
  type = string
}

variable "rds_sg_id" {
  type = string
}

variable "key_name" {
  type = string
}

variable "instance_type" {
  type = string
}

variable "root_volume_size" {
  type = number
}

variable "db_port" {
  type = number
  validation {
    condition     = var.db_port == 3306
    error_message = "The MySQL bootstrap is configured for port 3306."
  }
}

variable "ssh_port" {
  type = number
  validation {
    condition     = var.ssh_port == 22
    error_message = "The EC2 SSH server uses port 22."
  }
}

variable "mysql_image" {
  type = string
}

variable "rds_admin_secret_arn" {
  description = "RDS administrator Secret ARN for replica initialization"
  type        = string
}

variable "rds_app_secret_arn" {
  description = "RDS application Secret ARN for read-only failback credential verification"
  type        = string
}

variable "rds_instance_arn" {
  description = "RDS instance ARN for database monitoring"
  type        = string
}

variable "db_failover_parameter_arn" {
  description = "SSM failover state parameter ARN"
  type        = string
}
