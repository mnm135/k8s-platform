locals {
  hostname = "orders.dev.emazik.dev"
}

module "dns" {
  source = "../../../modules/environment-dns"

  zone_name    = "dev.emazik.dev"
  app_hostname = local.hostname
}
