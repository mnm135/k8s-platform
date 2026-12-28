module "alerts" {
  source = "../../../modules/alerts"

  name  = "k8s-platform-dev"
  email = var.alert_email
}
