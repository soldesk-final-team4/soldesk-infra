
# ==========================================
# 01. DR APP VM 공통 설정
# ==========================================
locals {
  dr_vm_name       = "SOL-DR-app-vm"
  dr_vm_private_ip = "10.20.11.4"
}

# ==========================================
# 02. DR APP VM 네트워크 인터페이스 생성
# ==========================================
# 기존 APP Subnet과 VM을 연결하기 위한 NIC
# ==========================================
resource "azurerm_network_interface" "dr_app" {
  name                = "sol-dr-app-vm95"
  location            = var.location
  resource_group_name = var.resource_group_name

  # IP 전달 기능 비활성화
  ip_forwarding_enabled = true
  # 가속 네트워킹 활성화
  accelerated_networking_enabled = true
  ip_configuration {
    name = "ipconfig1"

    # 기존 APP Subnet 참조
    subnet_id = azurerm_subnet.this["app"].id

    # 사설 IPv4 주소 동적 할당
    private_ip_address_allocation = "Static"
    private_ip_address            = local.dr_vm_private_ip
    private_ip_address_version    = "IPv4"
  }

  tags = local.tags
}

# ==========================================
# 03. DR APP 가상머신 생성
# ==========================================
# WEB/WAS Docker Container 운영용 Linux VM
resource "azurerm_linux_virtual_machine" "dr_app" {
  name                = local.dr_vm_name
  location            = var.location
  resource_group_name = var.resource_group_name

  # VM 가용성 영역
  zone = "1"

  # VM 사양 및 관리자 계정
  size           = "Standard_B2ls_v2"
  admin_username = "azureuser"

  # 비밀번호 인증 비활성화
  # TODO: 기존 인증 설정과 일치 여부 확인
  disable_password_authentication = true

  # 위에서 정의한 NIC 연결
  network_interface_ids = [
    azurerm_network_interface.dr_app.id
  ]

  # SSH 공개키 인증
  admin_ssh_key {
    username   = "azureuser"
    public_key = "ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAABgQCz2VoECREVUDNidFoO6ft60ZYYr5ovWTY9CYqOOT6kr/kbOUtsrV20io+uM+qyeEchztlTp0o9GTWnxuSJFKKvsQQUCP2MCAnExfn/9e4BYpRawgVc3IocbMxGfb5TdfoUl0iKSjzHf25mZhEu+p3Vrm7GGFAJLwhFHXf7lNpQde7RWYl1j142z0AB239NdXMsFA+j2oyeuXrzo+X5bPsFsGkr+CXB3Dt0igvbDGOovIUokryZcPrkNfGI6oTy7d2QHjfQ6+1Ociee82f5yLePqUbv92lmTwh5ocsrvUQnqzHyh2/5EpBPP+bl7mk702bTGAwadKp49MOba/VLkiZ0u/5OBZzMSXK45uYKVor8kECCnTC2Yh5QjXBx3944VMiQRUVAHQ+0u7SJM2T7+KX0cKhSCkWU2MdEiVFmGwTmoxcZia/VeFyq55Fhr5kW6Uc92mwi9pVTdJdrcLAWhqc0bcH1uw3lYQ2iB7wQTRRNDOLt8b1K8Iy0z76roylYAy0= generated-by-azure"
  }

  # OS 디스크 설정
  os_disk {
    name                 = "SOL-DR-app-vm_OsDisk_1_205a1fe147c140b49d37f47a37c7296c"
    caching              = "ReadWrite"
    storage_account_type = "Premium_LRS"

    # OS 디스크 용량 
    disk_size_gb = 10
  }
  # Rocky Linux 이미지 설정
  source_image_reference {
    publisher = "resf"
    offer     = "rockylinux-x86_64"
    sku       = "10-base"
    version   = "latest"
  }

  # Marketplace 이미지 구매 플랜
  plan {
    name      = "10-base"
    product   = "rockylinux-x86_64"
    publisher = "resf"
  }

  # VM 보안 설정
  secure_boot_enabled = true
  vtpm_enabled        = true

  # Key Vault 접근용 Managed Identity 
  identity {
    type = "UserAssigned"
    identity_ids = [
      var.dr_identity_id
    ]
  }

  # Azure 관리형 부팅 진단 설정
  boot_diagnostics {}

  # 일일 Apply / Destroy 대상: 삭제 승인은 Azure Infrastructure CI/CD에서 확인

  tags = local.tags
}
