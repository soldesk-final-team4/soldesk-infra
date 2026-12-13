# 기존 4개 리소스의 최초 Import가 State에 완료된 후에만 이 변경을 적용한다.
# 반복 Apply / Destroy에서는 과거 Resource ID로 다시 Import하지 않는다.
# 아래 내용은 최초 등록 이력으로 보존한다.

# ==========================================
# 01. 기존 Azure 리소스 Import
# ==========================================
# Azure Portal에서 직접 구축한 리소스를
# Terraform 관리 대상으로 등록한다.
#
# to : Terraform 코드에 정의된 리소스 주소
# id : Azure에 존재하는 실제 Resource ID
#
# 기존 리소스의 중복 생성 및 이름 충돌을 방지하고
# Terraform State를 기반으로 인프라를 관리한다.
# ==========================================


# ==========================================
# 02. DR APP VM 네트워크 인터페이스 등록
# ==========================================
# 리소스 이름 : sol-dr-app-vm95
# 연결 파일   : vm.tf
# 역할        : APP Subnet과 VM 연결

# import {
#   to = azurerm_network_interface.dr_app
#   id = "/subscriptions/06163644-fc25-4087-9e04-29dcb55e1d92/resourceGroups/soldesk-rg/providers/Microsoft.Network/networkInterfaces/sol-dr-app-vm95"
# }

# ==========================================
# 03. DR APP 가상머신 등록
# ==========================================
# 리소스 이름 : SOL-DR-app-vm
# 연결 파일   : vm.tf
# 역할        : WEB/WAS Docker Container 운영

# import {
#   to = azurerm_linux_virtual_machine.dr_app
#   id = "/subscriptions/06163644-fc25-4087-9e04-29dcb55e1d92/resourceGroups/soldesk-rg/providers/Microsoft.Compute/virtualMachines/SOL-DR-app-vm"
# }


# ==========================================
# 04. Application Gateway용 Public IP 등록
# ==========================================
# 리소스 이름 : SOL-DR-gw-pip
# 연결 파일   : application_gateway.tf
# 역할        : 외부 사용자 접속용 고정 공인 IP

# import {
#   to = azurerm_public_ip.dr_gateway
#   id = "/subscriptions/06163644-fc25-4087-9e04-29dcb55e1d92/resourceGroups/soldesk-rg/providers/Microsoft.Network/publicIPAddresses/SOL-DR-gw-pip"
# }


# ==========================================
# 05. DR Application Gateway 등록
# ==========================================
# 리소스 이름 : SOL-DR-app-gw
# 연결 파일   : application_gateway.tf
# 역할        : 외부 HTTP 요청을 APP VM으로 전달
#
# Frontend IP, Listener, Backend Pool,
# Backend Settings, Routing Rule, Health Probe는
# Application Gateway의 내부 설정에 포함되므로
# 별도로 Import하지 않는다.

# import {
#   to = azurerm_application_gateway.dr
#   id = "/subscriptions/06163644-fc25-4087-9e04-29dcb55e1d92/resourceGroups/soldesk-rg/providers/Microsoft.Network/applicationGateways/SOL-DR-app-gw"
# }
