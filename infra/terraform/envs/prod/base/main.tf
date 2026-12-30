locals {
  github_oidc_subject_prefix = "repo:mnm135@14141117/k8s-platform@1488690542"
}

module "ecr" {
  source = "../../../modules/ecr"

  repositories = {
    orders   = {}
    notifier = { lambda = true }
  }
  github_oidc_subject_prefix = local.github_oidc_subject_prefix
}
