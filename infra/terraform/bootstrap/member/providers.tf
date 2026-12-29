provider "aws" {
  region = "eu-north-1"

  allowed_account_ids = [var.account_id]

  default_tags {
    tags = {
      project    = "k8s-platform"
      env        = var.env
      stack      = "bootstrap/member"
      owner      = "platform"
      managed-by = "terraform"
      repository = "github.com/mnm135/k8s-platform"
    }
  }
}
