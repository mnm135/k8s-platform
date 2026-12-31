data "aws_partition" "current" {}

data "aws_organizations_organization" "current" {}

locals {
  state_bucket_name = "k8s-platform-tfstate-${var.account_id}"
  github_oidc_host  = "token.actions.githubusercontent.com"
  partition         = data.aws_partition.current.partition

  # Immutable GitHub OIDC subject prefix, including owner and repository IDs.
  github_oidc_subject_prefix = "repo:mnm135@14141117/k8s-platform@1488690542"
  github_apply_environment   = "aws-foundation"

  foundation_state_prefix = "foundation/"

  workloads_names = [for env in var.workloads_envs : "workloads-${env}"]

  workloads_accounts = {
    for account in data.aws_organizations_organization.current.accounts :
    trimprefix(account.name, "workloads-") => account.id
    if account.state == "ACTIVE" && contains(local.workloads_names, account.name)
  }

  state_writers = {
    for env, id in local.workloads_accounts : env => concat(
      ["arn:${local.partition}:iam::${id}:role/github-terraform-apply"],
      env == "dev" ? ["arn:${local.partition}:iam::${id}:role/aws-reserved/sso.amazonaws.com/*AWSReservedSSO_PlatformAdministrator_*"] : []
    )
  }

  workloads_ci = {
    for env, id in local.workloads_accounts : env => {
      account_root  = "arn:${local.partition}:iam::${id}:root"
      prefix        = "envs/${env}/"
      state_writers = local.state_writers[env]
      state_readers = concat(["arn:${local.partition}:iam::${id}:role/github-terraform-plan"], local.state_writers[env])
    }
  }
}
