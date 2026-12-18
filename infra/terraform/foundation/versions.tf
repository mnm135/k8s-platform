terraform {
  required_version = "~> 1.17.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.75.0"
    }
  }

  backend "s3" {
    key                  = "foundation/terraform.tfstate"
    workspace_key_prefix = "foundation/workspaces"
    region               = "eu-north-1"
    use_lockfile         = true
  }
}
