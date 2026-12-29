locals {
  name = "k8s-platform-dev"
}

module "network" {
  source = "../../../modules/network"

  name         = local.name
  cluster_name = local.name

  vpc_cidr = "10.10.0.0/16"
  azs      = ["eu-north-1a", "eu-north-1b"]

  nat_gateway_per_az = false

  flow_logs_bucket_name = "${local.name}-flow-logs-${var.account_id}"
}
