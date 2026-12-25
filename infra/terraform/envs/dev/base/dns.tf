module "dns" {
  source = "../../../modules/environment-dns"

  zone_name    = "dev.emazik.dev"
  app_hostname = "orders.dev.emazik.dev"
}
