#------------------------------------------------------------------------------
# Azure DR - TLS Certificate Variables
#------------------------------------------------------------------------------

variable "dr_tls_pfx_path" {
  description = "PFX 인증서 파일 경로"
  type        = string
}

variable "dr_tls_pfx_password" {
  description = "PFX 인증서 암호"
  type        = string
  sensitive   = true
}

variable "dr_https_frontend_port_name" {
  description = "HTTPS 프런트엔드 포트 이름"
  type        = string
}

variable "dr_https_require_sni" {
  description = "SNI 사용 여부"
  type        = bool
}