provider "aws" {
  region = var.region

  allowed_account_ids = [var.account_id]

  default_tags {
    tags = {
      project    = "k8s-platform"
      env        = "prod"
      stack      = "envs/prod/services"
      owner      = var.owner
      managed-by = "terraform"
      repository = "github.com/mnm135/k8s-platform"
    }
  }
}
