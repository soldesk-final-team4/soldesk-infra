
# ==========================================
# 01. 공통 설정
# ==========================================
locals {
  subnets = {
    router  = "10.20.1.0/24"
    ingress = "10.20.2.0/24"
    app     = "10.20.11.0/24"
    db      = "10.20.21.0/24"
  }

  tags = {
    Project     = "soldesk"
    ManagedBy   = "Terraform"
    Team        = "Team4"
    Environment = "dev"
  }
}

# ==========================================
# 02. Azure Virtual Network 생성
# ==========================================
resource "azurerm_virtual_network" "this" {
  name                = "SOL-vnet"
  location            = var.location
  resource_group_name = var.resource_group_name
  address_space       = [var.vnet_cidr]

  tags = local.tags
}

# ==========================================
# 03. Azure Subnet 생성
# ==========================================
resource "azurerm_subnet" "this" {
  for_each = local.subnets

  name                 = "SOL-${each.key}-snet"
  resource_group_name  = var.resource_group_name
  virtual_network_name = azurerm_virtual_network.this.name
  address_prefixes     = [each.value]

  default_outbound_access_enabled = false

  # APP Subnet의 Key Vault 접근 설정
  service_endpoints = each.key == "app" ? ["Microsoft.KeyVault"] : []

  # DB Subnet에만 MySQL Flexible Server 위임 설정
  dynamic "delegation" {
    for_each = each.key == "db" ? [1] : []

    content {
      name = "mysql-delegation"

      service_delegation {
        name = "Microsoft.DBforMySQL/flexibleServers"

        actions = [
          "Microsoft.Network/virtualNetworks/subnets/join/action"
        ]
      }
    }
  }
}

# ==========================================
# 05. Subnet별 NSG 생성
# ==========================================
resource "azurerm_network_security_group" "this" {
  for_each = local.subnets

  name                = "SOL-${each.key}-nsg"
  location            = var.location
  resource_group_name = var.resource_group_name

  tags = merge(local.tags, {
    Purpose = each.key
  })
}

# ==========================================
# 06. Subnet과 NSG 연결
# ==========================================
resource "azurerm_subnet_network_security_group_association" "this" {
  for_each = local.subnets

  subnet_id = azurerm_subnet.this[each.key].id

  network_security_group_id = (
    azurerm_network_security_group.this[each.key].id
  )

  # Ingress 관리/웹 규칙을 만든 후 NSG 연결.
  # Destroy에서는 연결 해제 후 규칙을 삭제한다.
  # for_each 전체에 공통으로 적용되지만 신규 리소스는 생성하지 않는다.
  depends_on = [
    azurerm_network_security_rule.allow_gateway_manager,
    azurerm_network_security_rule.allow_web_from_internet,
  ]
}

# ==========================================
# 07. NAT Gateway용 Public IP 생성
# ==========================================
# NAT Gateway용 고정 공인 IP
resource "azurerm_public_ip" "nat" {
  name                = "SOL-nat-pip"
  location            = var.location
  resource_group_name = var.resource_group_name

  allocation_method = "Static"
  sku               = "Standard"

  tags = local.tags
}

# ==========================================
# 08. NAT Gateway 생성 및 Public IP 연결
# ==========================================
# Azure NAT Gateway 생성
resource "azurerm_nat_gateway" "this" {
  name                = "SOL-nat-gw"
  location            = var.location
  resource_group_name = var.resource_group_name

  sku_name                = "Standard"
  idle_timeout_in_minutes = 10

  tags = local.tags
}

# NAT Gateway와 Public IP 연결
resource "azurerm_nat_gateway_public_ip_association" "this" {
  nat_gateway_id       = azurerm_nat_gateway.this.id
  public_ip_address_id = azurerm_public_ip.nat.id
}

# ==========================================
# 09. NAT Gateway와 Subnet 연결
# ==========================================
resource "azurerm_subnet_nat_gateway_association" "this" {
  for_each = toset(["router", "app"])

  subnet_id      = azurerm_subnet.this[each.key].id
  nat_gateway_id = azurerm_nat_gateway.this.id
}

# ==========================================
# 10. DB 접근 허용 규칙
# ==========================================
resource "azurerm_network_security_rule" "allow_mysql_from_app" {
  name                        = "Allow-MySQL-From-App"
  priority                    = 100
  direction                   = "Inbound"
  access                      = "Allow"
  protocol                    = "Tcp"
  source_port_range           = "*"
  destination_port_range      = "3306"
  source_address_prefix       = local.subnets.app
  destination_address_prefix  = local.subnets.db
  resource_group_name         = var.resource_group_name
  network_security_group_name = azurerm_network_security_group.this["db"].name
}

# ==========================================
# 11. 다른 Subnet의 불필요한 DB 접근 차단
# ==========================================
resource "azurerm_network_security_rule" "deny_other_mysql" {
  name                        = "Deny-Other-MySQL"
  priority                    = 200
  direction                   = "Inbound"
  access                      = "Deny"
  protocol                    = "Tcp"
  source_port_range           = "*"
  destination_port_range      = "3306"
  source_address_prefix       = "*"
  destination_address_prefix  = local.subnets.db
  resource_group_name         = var.resource_group_name
  network_security_group_name = azurerm_network_security_group.this["db"].name
}

# ==========================================
# 12. Ingress HTTP/HTTPS 접근 허용
# ==========================================
resource "azurerm_network_security_rule" "allow_web_from_internet" {
  name                        = "Allow-Web-From-Internet"
  priority                    = 100
  direction                   = "Inbound"
  access                      = "Allow"
  protocol                    = "Tcp"
  source_port_range           = "*"
  destination_port_ranges     = ["80", "443"]
  source_address_prefix       = "Internet"
  destination_address_prefix  = "*"
  resource_group_name         = var.resource_group_name
  network_security_group_name = azurerm_network_security_group.this["ingress"].name
}

# ==========================================
# 13. Application Gateway 관리 트래픽 허용
# ==========================================
resource "azurerm_network_security_rule" "allow_gateway_manager" {
  name                        = "Allow-GatewayManager"
  priority                    = 120
  direction                   = "Inbound"
  access                      = "Allow"
  protocol                    = "Tcp"
  source_port_range           = "*"
  destination_port_range      = "65200-65535"
  source_address_prefix       = "GatewayManager"
  destination_address_prefix  = "*"
  resource_group_name         = var.resource_group_name
  network_security_group_name = azurerm_network_security_group.this["ingress"].name
}

# ==========================================
# 14. Ingress에서 APP 접근 허용
# ==========================================
resource "azurerm_network_security_rule" "allow_app_from_ingress" {
  name                        = "Allow-App-From-Ingress"
  priority                    = 100
  direction                   = "Inbound"
  access                      = "Allow"
  protocol                    = "Tcp"
  source_port_range           = "*"
  destination_port_range      = "80"
  source_address_prefix       = local.subnets.ingress
  destination_address_prefix  = local.subnets.app
  resource_group_name         = var.resource_group_name
  network_security_group_name = azurerm_network_security_group.this["app"].name
}
