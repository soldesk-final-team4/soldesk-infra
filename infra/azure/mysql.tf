variable "mysql_server_name" {
  description = "Azure MySQL DR server name"
  type        = string
}

variable "mysql_admin_password" {
  description = "Azure MySQL administrator password"
  type        = string
  sensitive   = true
}

# 1. MySQL 서버 주소를 사설 IP로 조회할 DNS 영역
resource "azurerm_private_dns_zone" "mysql" {
  name                = "sol-dr.mysql.database.azure.com"
  resource_group_name = var.resource_group_name
  tags                = local.tags
}

# 2. SOL-vnet 안에서 이 DNS 영역을 사용할 수 있도록 연결
resource "azurerm_private_dns_zone_virtual_network_link" "mysql" {
  name                  = "sol-mysql-dr-vnet-link"
  resource_group_name   = var.resource_group_name
  private_dns_zone_name = azurerm_private_dns_zone.mysql.name
  virtual_network_id    = azurerm_virtual_network.this.id
  tags                  = local.tags
}

# 3. 기존 DB 전용 서브넷에 MySQL 서버 생성
resource "azurerm_mysql_flexible_server" "dr" {
  name                   = var.mysql_server_name
  resource_group_name    = var.resource_group_name
  location               = var.location
  version                = "8.4"
  administrator_login    = "soldeskadmin"
  administrator_password = var.mysql_admin_password

  sku_name              = "B_Standard_B1ms"
  backup_retention_days = 7

  delegated_subnet_id = azurerm_subnet.this["db"].id
  private_dns_zone_id = azurerm_private_dns_zone.mysql.id

  storage {
    size_gb = 32
  }

  tags       = local.tags
  depends_on = [azurerm_private_dns_zone_virtual_network_link.mysql]
}

# 4. AWS 원본과 이름 및 문자 설정이 같은 빈 데이터베이스 생성
resource "azurerm_mysql_flexible_database" "soldining" {
  name                = "soldining"
  resource_group_name = var.resource_group_name
  server_name         = azurerm_mysql_flexible_server.dr.name
  charset             = "utf8mb4"
  collation           = "utf8mb4_unicode_ci"
}

output "mysql_server_fqdn" {
  description = "Azure MySQL DR server hostname"
  value       = azurerm_mysql_flexible_server.dr.fqdn
}
