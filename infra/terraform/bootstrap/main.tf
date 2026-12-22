data "aws_partition" "current" {}

data "aws_organizations_organization" "current" {}

locals {
  state_bucket_name = "k8s-platform-tfstate-${var.account_id}"
  github_oidc_host  = "token.actions.githubusercontent.com"
  partition         = data.aws_partition.current.partition

  foundation_state_prefix = "foundation/"

  workloads_accounts = {
    for account in data.aws_organizations_organization.current.accounts :
    trimprefix(account.name, "workloads-") => account.id
    if contains([for env in var.workloads_envs : "workloads-${env}"], account.name) && account.state == "ACTIVE"
  }

  workloads_ci = {
    for env, id in local.workloads_accounts : env => {
      account_root = "arn:${local.partition}:iam::${id}:root"
      plan_role    = "arn:${local.partition}:iam::${id}:role/github-terraform-plan"
      apply_role   = "arn:${local.partition}:iam::${id}:role/github-terraform-apply"
      prefix       = "envs/${env}/"

      operator_roles = contains(var.local_apply_envs, env) ? [
        "arn:${local.partition}:iam::${id}:role/aws-reserved/sso.amazonaws.com/*AWSReservedSSO_PlatformAdministrator_*"
      ] : []
    }
  }
}
