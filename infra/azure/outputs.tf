output "nat_gateway_id" {
  description = "Azure NAT Gateway ID"
  value       = azurerm_nat_gateway.this.id
}

output "nat_public_ip" {
  description = "Azure NAT Gateway Public IP"
  value       = azurerm_public_ip.nat.ip_address
}
