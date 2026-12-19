variable "aws_rds_private_ip" {
  description = "Live AWS RDS private IPv4; null only before AWS RDS exists"
  type        = string
  default     = null

  validation {
    condition = var.aws_rds_private_ip == null ? true : (
      can(cidrnetmask("${var.aws_rds_private_ip}/32")) &&
      can(regex("^10\\.10\\.(21|22)\\.[0-9]{1,3}$", var.aws_rds_private_ip))
    )
    error_message = "aws_rds_private_ip must be a valid IPv4 in the SOL AWS DB subnets."
  }
}

locals {
  aws_rds_destination = var.aws_rds_private_ip == null ? null : "${var.aws_rds_private_ip}/32"
}

resource "azurerm_route_table" "db_dr" {
  name                          = "SOL-db-dr-rt"
  location                      = var.location
  resource_group_name           = var.resource_group_name
  bgp_route_propagation_enabled = true
}

resource "azurerm_route" "aws_rds_live" {
  count                  = var.aws_rds_private_ip == null ? 0 : 1
  name                   = "aws-rds-via-sol-dr-app"
  resource_group_name    = var.resource_group_name
  route_table_name       = azurerm_route_table.db_dr.name
  address_prefix         = local.aws_rds_destination
  next_hop_type          = "VirtualAppliance"
  next_hop_in_ip_address = azurerm_network_interface.dr_app.private_ip_address
}

resource "azurerm_subnet_route_table_association" "db_dr" {
  subnet_id      = azurerm_subnet.this["db"].id
  route_table_id = azurerm_route_table.db_dr.id
}

# The DB subnet needs its own egress grant. Keep the original APP rule in place.
resource "azurerm_network_security_rule" "db_rds_egress" {
  count                       = var.aws_rds_private_ip == null ? 0 : 1
  name                        = "Allow-MySQL-To-AWS-RDS"
  priority                    = 100
  direction                   = "Outbound"
  access                      = "Allow"
  protocol                    = "Tcp"
  source_port_range           = "*"
  destination_port_range      = "3306"
  source_address_prefix       = local.subnets.db
  destination_address_prefix  = local.aws_rds_destination
  resource_group_name         = var.resource_group_name
  network_security_group_name = azurerm_network_security_group.this["db"].name
}

resource "azurerm_network_security_rule" "db_to_aws_rds" {
  count                       = var.aws_rds_private_ip == null ? 0 : 1
  name                        = "Allow-MySQL-To-AWS-RDS"
  priority                    = 100
  direction                   = "Outbound"
  access                      = "Allow"
  protocol                    = "Tcp"
  source_port_range           = "*"
  destination_port_range      = "3306"
  source_address_prefix       = local.subnets.db
  destination_address_prefix  = local.aws_rds_destination
  resource_group_name         = var.resource_group_name
  network_security_group_name = azurerm_network_security_group.this["app"].name
}

resource "azurerm_network_security_rule" "app_rds_transit" {
  count                       = var.aws_rds_private_ip == null ? 0 : 1
  name                        = "Allow-DB-to-RDS-Transit"
  priority                    = 313
  direction                   = "Inbound"
  access                      = "Allow"
  protocol                    = "Tcp"
  source_port_range           = "*"
  destination_port_range      = "3306"
  source_address_prefix       = local.subnets.db
  destination_address_prefix  = local.aws_rds_destination
  resource_group_name         = var.resource_group_name
  network_security_group_name = azurerm_network_security_group.this["app"].name
}

# Preserve the existing managed resource when introducing conditional creation.
moved {
  from = azurerm_route.aws_rds_live
  to   = azurerm_route.aws_rds_live[0]
}

# Preserve the existing managed resource when introducing conditional creation.
moved {
  from = azurerm_network_security_rule.db_to_aws_rds
  to   = azurerm_network_security_rule.db_to_aws_rds[0]
}

# Preserve the existing managed resource when introducing conditional creation.
moved {
  from = azurerm_network_security_rule.app_rds_transit
  to   = azurerm_network_security_rule.app_rds_transit[0]
}
