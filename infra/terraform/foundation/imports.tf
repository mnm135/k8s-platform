import {
  to = aws_organizations_organization.this
  id = data.aws_organizations_organization.current.id
}

import {
  to = aws_iam_organizations_features.this
  id = data.aws_organizations_organization.current.id
}

import {
  to = aws_organizations_account.workloads["prod"]
  id = var.workloads_prod_account_id
}

import {
  for_each = local.aws_made_policies
  to       = aws_organizations_policy.aws_made[each.key]
  id       = each.value.id
}

import {
  for_each = local.aws_made_policies
  to       = aws_organizations_policy_attachment.aws_made_root[each.key]
  id       = "${data.aws_organizations_organization.current.roots[0].id}:${each.value.id}"
}
