data "aws_organizations_organization" "current" {}

resource "aws_organizations_organization" "this" {
  feature_set = "ALL"

  aws_service_access_principals = [
    "account-access.amazonaws.com",
    "account.amazonaws.com",
    "cloudtrail.amazonaws.com",
    "compute-optimizer.amazonaws.com",
    "cost-optimization-hub.bcm.amazonaws.com",
    "iam.amazonaws.com",
    "notifications.amazonaws.com",
    "sso.amazonaws.com",
  ]

  enabled_policy_types = [
    "RESOURCE_CONTROL_POLICY",
    "SERVICE_CONTROL_POLICY",
  ]

  lifecycle {
    prevent_destroy = true
  }
}

locals {
  root_id = aws_organizations_organization.this.roots[0].id

  prod_account = one([
    for account in data.aws_organizations_organization.current.accounts :
    account if account.id == var.workloads_prod_account_id
  ])

  prod_account_names = ["aws-k8s-platform", "workloads-prod"]
}

resource "aws_iam_organizations_features" "this" {
  enabled_features = [
    "RootCredentialsManagement",
    "RootSessions",
  ]
}

resource "aws_organizations_organizational_unit" "workloads" {
  name      = "Workloads"
  parent_id = local.root_id
}

resource "aws_organizations_account" "workloads" {
  for_each = toset(["dev", "prod"])

  name      = "workloads-${each.key}"
  email     = var.workloads_account_emails[each.key]
  parent_id = aws_organizations_organizational_unit.workloads.id

  role_name                  = "OrganizationAccountAccessRole"
  iam_user_access_to_billing = "ALLOW"
  close_on_deletion          = false

  lifecycle {
    prevent_destroy = true
    ignore_changes  = [email, role_name, iam_user_access_to_billing]

    precondition {
      condition     = each.key != "prod" || local.prod_account != null
      error_message = "workloads_prod_account_id is not an account of this organisation."
    }
    precondition {
      condition     = each.key != "prod" || var.workloads_prod_account_id != data.aws_organizations_organization.current.master_account_id
      error_message = "workloads_prod_account_id is the management account."
    }
    precondition {
      condition     = each.key != "prod" || contains(local.prod_account_names, try(local.prod_account.name, ""))
      error_message = "workloads_prod_account_id points to an account with an unexpected name (expected aws-k8s-platform or workloads-prod)."
    }
  }
}
