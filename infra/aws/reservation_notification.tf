###############################################################################
# SOL Dining - Reservation Approval Notification
# EventBridge + Lambda + IAM
###############################################################################

locals {
  reservation_was_config = yamldecode(
    file("${path.root}/../../k8s/manifests/was-configmap.yaml")
  )
}

module "reservation_notification" {
  source = "./modules/reservation_notification"

  aws_region = var.aws_region

  cognito_user_pool_id = local.reservation_was_config.data.COGNITO_USER_POOL_ID

  homepage_url = "https://soldeskdj.store/"

  ses_from_email  = "soldeksteam4@soldeskdj.store"
  ses_reply_to    = "soldeksteam4@gmail.com"
  ses_return_path = "soldeksteam4@gmail.com"
}
