module "network" {
  source = "../../../modules/network"

  name         = "k8s-platform-dev"
  cluster_name = "k8s-platform-dev"

  vpc_cidr = "10.10.0.0/16"
  azs      = ["eu-north-1a", "eu-north-1b"]

  nat_gateway_per_az = false

  flow_logs_bucket_name = "k8s-platform-dev-flow-logs-${var.account_id}"
}
