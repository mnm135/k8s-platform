module "ecr" {
  source = "../../../modules/ecr"

  repository_name            = "orders"
  github_oidc_subject_prefix = var.github_oidc_subject_prefix
}
