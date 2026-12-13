###############################################################################
# SOL Dining - Reservation Email SES
# 일반 인프라 삭제 시에도 발신 도메인 및 DKIM 인증 유지
###############################################################################

module "reservation_ses" {
  source = "../aws/modules/reservation_ses"

  domain_name     = "soldeskdj.store"
  route53_zone_id = "Z021108911LKYR6GOH71L"
}
