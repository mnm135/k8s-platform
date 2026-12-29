locals {
  region = "eu-north-1"
}

provider "aws" {
  region = local.region

  allowed_account_ids = [var.account_id]

  default_tags {
    tags = {
      project    = "k8s-platform"
      stack      = "bootstrap"
      owner      = "platform"
      managed-by = "terraform"
      repository = "github.com/mnm135/k8s-platform"
    }
  }
}
