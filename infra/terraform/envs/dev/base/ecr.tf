module "ecr" {
  source = "../../../modules/ecr"

  repositories = {
    orders   = {}
    notifier = { lambda = true }
  }
  github_oidc_subject_prefix = var.github_oidc_subject_prefix
}
