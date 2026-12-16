# NAT Gateway 리소스 ID
output "nat_gateway_id" {
  description = "Azure NAT Gateway ID"
  value       = azurerm_nat_gateway.this.id
}

# NAT Public IP 주소
output "nat_public_ip" {
  description = "Azure NAT Gateway Public IP"
  value       = azurerm_public_ip.nat.ip_address
}

# DR APP VM 리소스 ID
output "dr_app_vm_id" {
  description = "Azure DR APP VM Resource ID"
  value       = azurerm_linux_virtual_machine.dr_app.id
}

# DR APP VM 이름
output "dr_app_vm_name" {
  description = "Azure DR APP VM Name"
  value       = azurerm_linux_virtual_machine.dr_app.name
}

# DR APP VM 네트워크 인터페이스 ID
output "dr_app_nic_id" {
  description = "Azure DR APP VM Network Interface ID"
  value       = azurerm_network_interface.dr_app.id
}

# DR APP VM 사설 IP
output "dr_app_private_ip" {
  description = "Azure DR APP VM Private IP"
  value       = azurerm_network_interface.dr_app.private_ip_address
}


# ==========================================
# 04. DR Application Gateway 정보 출력
# ==========================================

# Application Gateway 리소스 ID
output "dr_application_gateway_id" {
  description = "Azure DR Application Gateway Resource ID"
  value       = azurerm_application_gateway.dr.id
}

# Application Gateway 이름
output "dr_application_gateway_name" {
  description = "Azure DR Application Gateway Name"
  value       = azurerm_application_gateway.dr.name
}

# Application Gateway 공인 IP 리소스 ID
output "dr_gateway_public_ip_id" {
  description = "Azure DR Gateway Public IP Resource ID"
  value       = azurerm_public_ip.dr_gateway.id
}

# Application Gateway 공인 IP 주소
output "dr_application_gateway_public_ip" {
  description = "Azure DR Application Gateway Public IP"
  value       = azurerm_public_ip.dr_gateway.ip_address
}

# Azure DR 웹사이트 접속 주소
output "dr_web_url" {
  description = "Azure DR Web Service URL"
  value       = "http://${azurerm_public_ip.dr_gateway.ip_address}"
}
