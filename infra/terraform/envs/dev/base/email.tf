module "email" {
  source = "../../../modules/email"

  domain    = module.dns.zone_name
  zone_id   = module.dns.zone_id
  recipient = var.notification_email
}
