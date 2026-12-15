
# ==========================================
# 01. DR Application Gateway 공통 설정
# ==========================================
locals {
  dr_gateway_name = "SOL-DR-app-gw"

  # Gateway 내부 구성 요소 이름
  # TODO: Azure Portal의 실제 이름과 비교
  dr_gateway_ip_config = "appGatewayIpConfig"
  dr_frontend_ip       = "appGwPublicFrontendIpIPv4"
  dr_frontend_port     = "port_80"
  dr_listener          = "dr-http-listener"
  dr_backend_pool      = "dr-web-pool"
  dr_backend_settings  = "dr-http"
  dr_routing_rule      = "dr-web-rule"
  dr_health_probe      = "dr-health-probe"
}

# ==========================================
# 02. Application Gateway용 Public IP
# ==========================================
# 외부 사용자가 Azure DR 환경에 접속하기 위한
# 고정 공인 IP 리소스
resource "azurerm_public_ip" "dr_gateway" {
  name                = "SOL-DR-gw-pip"
  location            = var.location
  resource_group_name = var.resource_group_name

  # 고정 공인 IPv4 주소 사용
  allocation_method = "Static"
  sku               = "Standard"
  ip_version        = "IPv4"

  # TODO: Public IP의 실제 가용성 영역 확인
  zones = ["1", "2", "3"]

  # 일일 Apply / Destroy 대상: 삭제 승인은 Azure Infrastructure CI/CD에서 확인

  tags = local.tags
}

# ==========================================
# 03. DR Application Gateway
# ==========================================
# 외부 HTTP 요청을 Azure APP VM으로 전달하는
# Layer 7 Load Balancer
resource "azurerm_application_gateway" "dr" {
  name                = local.dr_gateway_name
  location            = var.location
  resource_group_name = var.resource_group_name

  # Gateway 가용성 영역
  zones = ["1", "2", "3"]

  # ----------------------------------------
  # 03-1. Gateway SKU 및 인스턴스 수
  # ----------------------------------------
  sku {
    name = "Standard_v2"
    tier = "Standard_v2"

    # TODO: 실제 인스턴스 수 확인
    capacity = 1
  }

  # ----------------------------------------
  # 03-2. Gateway IP Configuration
  # ----------------------------------------
  # 기존 Ingress Subnet에 Gateway 배치
  gateway_ip_configuration {
    name = local.dr_gateway_ip_config

    subnet_id = azurerm_subnet.this["ingress"].id
  }

  # ----------------------------------------
  # 03-3. Frontend IP Configuration
  # ----------------------------------------
  # Gateway 전용 Public IP 연결
  frontend_ip_configuration {
    name = local.dr_frontend_ip

    public_ip_address_id = azurerm_public_ip.dr_gateway.id
  }

  # ----------------------------------------
  # 03-4. Frontend Port (HTTP)
  # ----------------------------------------
  # 외부 사용자의 HTTP 요청을 수신할 포트
  frontend_port {
    name = local.dr_frontend_port
    port = 80
  }

  # ----------------------------------------
  # 03-4-1. Frontend Port (HTTPS)
  # ----------------------------------------
  # 외부 사용자의 HTTP 요청 수신
  frontend_port {
    name = var.dr_https_frontend_port_name
    port = 443
  }

  # ----------------------------------------
  # 03-5. Backend Pool
  # ----------------------------------------
  # WEB/WAS가 실행 중인 APP VM을 대상으로 지정
  backend_address_pool {
    name = local.dr_backend_pool

    # vm.tf에서 정의한 NIC의 사설 IP 참조
    ip_addresses = [
      azurerm_network_interface.dr_app.private_ip_address
    ]
  }

  # ----------------------------------------
  # 03-6. Backend HTTP Settings
  # ----------------------------------------
  # Gateway에서 APP VM으로 요청을 전달하는 방식
  backend_http_settings {
    name                  = local.dr_backend_settings
    protocol              = "Http"
    port                  = 80
    cookie_based_affinity = "Disabled"

    # TODO: 실제 요청 제한 시간 확인
    request_timeout = 20

    # 사용자 지정 Health Probe 연결
    probe_name = local.dr_health_probe
  }

  # ----------------------------------------
  # 03-6-1. SSL/TLS Certificate - 신규
  # ----------------------------------------
  # Let's Encrypt에서 발급받은 PFX 인증서
  ssl_certificate {
    name     = "SOL-DR-TLS-CERT"
    data     = filebase64(var.dr_tls_pfx_path)
    password = var.dr_tls_pfx_password
  }

  # ----------------------------------------
  # 03-7. HTTP Listener
  # ----------------------------------------
  # 외부 사용자의 HTTP 요청 수신
  http_listener {
    name     = local.dr_listener
    protocol = "Http"

    frontend_ip_configuration_name = local.dr_frontend_ip
    frontend_port_name             = local.dr_frontend_port
  }
  # ----------------------------------------
  # 03-7-1. HTTPS Listener - 신규
  # ----------------------------------------
  # 운영 및 상태 검사 도메인의 HTTPS 요청 수신
  http_listener {
    name     = "dr-https-listener"
    protocol = "Https"

    frontend_ip_configuration_name = local.dr_frontend_ip
    frontend_port_name             = var.dr_https_frontend_port_name

    ssl_certificate_name = "SOL-DR-TLS-CERT"

    host_names = [
      "soldeskdj.store",
      "azure-health.soldeskdj.store"
    ]

    require_sni = var.dr_https_require_sni
  }

  # ----------------------------------------
  # 03-7-1. HTTPS Listener - 
  # ----------------------------------------
  # 운영 및 상태 검사 도메인의 HTTPS 요청 수신
  # http_listener {
  #   name     = "dr-https-listener"
  #   protocol = "Https"

  #   frontend_ip_configuration_name = local.dr_frontend_ip
  #   frontend_port_name             = var.dr_https_frontend_port_name

  #   ssl_certificate_name = "SOL-DR-TLS-CERT"

  #   host_names = [
  #     "soldeskdj.store",
  #     "azure-health.soldeskdj.store"
  #   ]

  #   require_sni = var.dr_https_require_sni
  # }

  # ----------------------------------------
  # 03-8. Request Routing Rule
  # ----------------------------------------
  # Listener로 수신한 요청을 Backend로 전달
  request_routing_rule {
    name      = local.dr_routing_rule
    rule_type = "Basic"
    priority  = 100

    http_listener_name         = local.dr_listener
    backend_address_pool_name  = local.dr_backend_pool
    backend_http_settings_name = local.dr_backend_settings
  }

  # ----------------------------------------
  # 03-8-1. HTTPS Routing Rule - 신규
  # ----------------------------------------
  # HTTPS 요청을 기존 APP VM으로 전달
  request_routing_rule {
    name      = "dr-https-rule"
    rule_type = "Basic"
    priority  = 200

    http_listener_name         = "dr-https-listener"
    backend_address_pool_name  = local.dr_backend_pool
    backend_http_settings_name = local.dr_backend_settings
  }

  # ----------------------------------------
  # 03-9. Health Probe
  # ----------------------------------------
  # APP VM의 WEB/WAS 정상 동작 여부 확인
  probe {
    name     = local.dr_health_probe
    protocol = "Http"

    # 상태 검사 요청의 HTTP Host 헤더
    host = "127.0.0.1"

    # WAS 상태 확인 API
    path = "/api/health"
    port = 80

    # 상태 검사 주기 및 제한 시간
    interval            = 30
    timeout             = 30
    unhealthy_threshold = 3

    # HTTP 200 응답을 정상으로 판단
    match {
      status_code = ["200"]
    }
  }

  # ----------------------------------------
  # 03-10. 기존 리소스 보호
  # ----------------------------------------
  # 일일 Apply / Destroy 대상: 삭제 승인은 Azure Infrastructure CI/CD에서 확인

  # 프로젝트 공통 태그 적용
  tags = local.tags
}
