data "aws_ssoadmin_instances" "this" {
  provider = aws.us_east_1
}

locals {
  sso_instance_arn  = one(data.aws_ssoadmin_instances.this.arns)
  identity_store_id = one(data.aws_ssoadmin_instances.this.identity_store_ids)

  permission_sets = {
    ManagementAdministrator = {
      scope            = "management"
      description      = "Full access to the management account, for changes outside the pipeline."
      session_duration = "PT1H"
      managed_policy   = "arn:aws:iam::aws:policy/AdministratorAccess"
    }
    ManagementReadOnly = {
      scope            = "management"
      description      = "Read-only access to the management account."
      session_duration = "PT4H"
      managed_policy   = "arn:aws:iam::aws:policy/ReadOnlyAccess"
    }
    PlatformAdministrator = {
      scope            = "workloads"
      description      = "Full access to the workloads accounts, for changes outside the pipeline."
      session_duration = "PT4H"
      managed_policy   = "arn:aws:iam::aws:policy/AdministratorAccess"
    }
    PlatformReadOnly = {
      scope            = "workloads"
      description      = "Read-only access to the workloads accounts for day-to-day checks."
      session_duration = "PT8H"
      managed_policy   = "arn:aws:iam::aws:policy/ReadOnlyAccess"
    }
  }

  management_permission_sets = [for name, set in local.permission_sets : name if set.scope == "management"]
  workload_permission_sets   = [for name, set in local.permission_sets : name if set.scope == "workloads"]

  workload_accounts = {
    workloads-dev  = aws_organizations_account.workloads["dev"].id
    workloads-prod = aws_organizations_account.workloads["prod"].id
  }

  group_assignments = {
    for pair in setproduct(keys(local.workload_accounts), local.workload_permission_sets) :
    "${pair[0]}/${pair[1]}" => { account = pair[0], permission_set = pair[1] }
  }

  management_assignments = {
    for pair in setproduct(keys(var.management_admin_users), local.management_permission_sets) :
    "${pair[0]}/${pair[1]}" => {
      user_id        = var.management_admin_users[pair[0]]
      permission_set = pair[1]
    }
  }
}

resource "aws_ssoadmin_permission_set" "this" {
  provider = aws.us_east_1
  for_each = local.permission_sets

  name             = each.key
  description      = each.value.description
  instance_arn     = local.sso_instance_arn
  session_duration = each.value.session_duration
}

resource "aws_ssoadmin_managed_policy_attachment" "this" {
  #checkov:skip=CKV_AWS_274:Admin sets are separate from the read-only ones and have short sessions (1 h management, 4 h workloads); day-to-day work uses the read-only sets and changes go through the pipeline.
  provider = aws.us_east_1
  for_each = local.permission_sets

  instance_arn       = local.sso_instance_arn
  permission_set_arn = aws_ssoadmin_permission_set.this[each.key].arn
  managed_policy_arn = each.value.managed_policy

  depends_on = [
    aws_ssoadmin_account_assignment.platform_admins,
    aws_ssoadmin_account_assignment.management_admins,
  ]
}

resource "aws_identitystore_group" "platform_admins" {
  provider = aws.us_east_1

  identity_store_id = local.identity_store_id
  display_name      = "platform-admins"
  description       = "Platform team: admin and read-only access to the k8s-platform workloads accounts."
}

resource "aws_identitystore_group_membership" "platform_admins" {
  provider = aws.us_east_1
  for_each = var.platform_admin_users

  identity_store_id = local.identity_store_id
  group_id          = aws_identitystore_group.platform_admins.group_id
  member_id         = each.value
}

resource "aws_ssoadmin_account_assignment" "platform_admins" {
  provider = aws.us_east_1
  for_each = local.group_assignments

  instance_arn       = local.sso_instance_arn
  permission_set_arn = aws_ssoadmin_permission_set.this[each.value.permission_set].arn

  principal_type = "GROUP"
  principal_id   = aws_identitystore_group.platform_admins.group_id

  target_type = "AWS_ACCOUNT"
  target_id   = local.workload_accounts[each.value.account]
}

resource "aws_ssoadmin_account_assignment" "management_admins" {
  provider = aws.us_east_1
  for_each = local.management_assignments

  instance_arn       = local.sso_instance_arn
  permission_set_arn = aws_ssoadmin_permission_set.this[each.value.permission_set].arn

  principal_type = "USER"
  principal_id   = each.value.user_id

  target_type = "AWS_ACCOUNT"
  target_id   = data.aws_organizations_organization.current.master_account_id
}
