locals {
  region = "eu-north-1"

  default_tags = {
    project    = "k8s-platform"
    stack      = "foundation"
    owner      = "platform"
    managed-by = "terraform"
    repository = "github.com/mnm135/k8s-platform"
  }
}

provider "aws" {
  region = local.region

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

locals {
  workloads_account_ids = {
    dev  = aws_organizations_account.workloads["dev"].id
    prod = var.workloads_prod_account_id
  }
  workloads_role_name = terraform.applying ? "OrganizationAccountAccessRole" : "terraform-foundation-read"
}

provider "aws" {
  alias  = "dev"
  region = local.region

  allowed_account_ids = [local.workloads_account_ids.dev]

  assume_role {
    role_arn     = "arn:aws:iam::${local.workloads_account_ids.dev}:role/${local.workloads_role_name}"
    session_name = "foundation-${terraform.applying ? "apply" : "plan"}"
  }

  default_tags {
    tags = merge(local.default_tags, { env = "dev" })
  }
}

provider "aws" {
  alias  = "prod"
  region = local.region

  allowed_account_ids = [local.workloads_account_ids.prod]

  assume_role {
    role_arn     = "arn:aws:iam::${local.workloads_account_ids.prod}:role/${local.workloads_role_name}"
    session_name = "foundation-${terraform.applying ? "apply" : "plan"}"
  }

  default_tags {
    tags = merge(local.default_tags, { env = "prod" })
  }
}
