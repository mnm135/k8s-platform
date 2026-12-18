data "aws_kms_alias" "state" {
  name = "alias/k8s-platform-tfstate"
}

locals {
  state_bucket_arn = "arn:aws:s3:::k8s-platform-tfstate-${var.account_id}"
}

module "baseline_dev" {
  source = "../modules/github-terraform-roles"

  providers = {
    aws = aws.dev
  }

  env                        = "dev"
  github_oidc_subject_prefix = var.github_oidc_subject_prefix
  apply_environment          = "aws-dev"
  state_bucket_arn           = local.state_bucket_arn
  state_kms_key_arn          = data.aws_kms_alias.state.target_key_arn
}

module "baseline_prod" {
  source = "../modules/github-terraform-roles"

  providers = {
    aws = aws.prod
  }

  env                        = "prod"
  github_oidc_subject_prefix = var.github_oidc_subject_prefix
  apply_environment          = "aws-prod"
  state_bucket_arn           = local.state_bucket_arn
  state_kms_key_arn          = data.aws_kms_alias.state.target_key_arn
}
