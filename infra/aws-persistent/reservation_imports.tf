###############################################################################
# SOL Dining - Existing SES & DKIM Resource Imports
###############################################################################

# SES 발신 도메인
import {
  to = module.reservation_ses.aws_sesv2_email_identity.domain
  id = "soldeskdj.store"
}

# DKIM CNAME 1
import {
  to = module.reservation_ses.aws_route53_record.dkim[0]
  id = "Z021108911LKYR6GOH71L_cxu7j4jf32ydfsqng6qxjhifhewha7mp._domainkey.soldeskdj.store_CNAME"
}

# DKIM CNAME 2
import {
  to = module.reservation_ses.aws_route53_record.dkim[1]
  id = "Z021108911LKYR6GOH71L_sk2fsymv5x4zrx7v3e5bwvfk5c2mrbam._domainkey.soldeskdj.store_CNAME"
}

# DKIM CNAME 3
import {
  to = module.reservation_ses.aws_route53_record.dkim[2]
  id = "Z021108911LKYR6GOH71L_w5ofabiaihyces4mgzvwuxsimld6j7a4._domainkey.soldeskdj.store_CNAME"
}
