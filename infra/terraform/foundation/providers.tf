locals {
  default_tags = {
    project    = "k8s-platform"
    stack      = "foundation"
    owner      = var.owner
    managed-by = "terraform"
    repository = "github.com/mnm135/k8s-platform"
  }
}

provider "aws" {
  region = var.region

  allowed_account_ids = [var.account_id]

  default_tags {
    tags = local.default_tags
  }
}

provider "aws" {
  alias  = "us_east_1"
  region = "us-east-1"

  allowed_account_ids = [var.account_id]

  default_tags {
    tags = local.default_tags
  }
}
