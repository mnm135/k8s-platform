locals {
  hostname = "orders.dev.emazik.dev"

  github_oidc_subject_prefix = "repo:mnm135@14141117/k8s-platform@1488690542"
}

module "dns" {
  source = "../../../modules/environment-dns"

  zone_name    = "dev.emazik.dev"
  app_hostname = local.hostname
}

module "email" {
  source = "../../../modules/email"

  domain    = module.dns.zone_name
  zone_id   = module.dns.zone_id
  recipient = var.notification_email
}

module "alerts" {
  source = "../../../modules/alerts"

  name  = "k8s-platform-dev"
  email = var.alert_email
}

module "ecr" {
  source = "../../../modules/ecr"

  repositories = {
    orders   = {}
    notifier = { lambda = true }
  }
  github_oidc_subject_prefix = local.github_oidc_subject_prefix
}

resource "aws_iam_service_linked_role" "spot" {
  aws_service_name = "spot.amazonaws.com"
}
