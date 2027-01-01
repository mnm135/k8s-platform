locals {
  management_role = "arn:aws:iam::${var.management_account_id}:role"

  # CreateAccount made this role in workloads-dev; workloads-prod was adopted without it.
  adopt_role = var.env == "dev"
}

import {
  for_each = local.adopt_role ? toset(["OrganizationAccountAccessRole"]) : toset([])

  to = aws_iam_role.organization_access
  id = each.key
}

import {
  for_each = local.adopt_role ? toset(["OrganizationAccountAccessRole/arn:aws:iam::aws:policy/AdministratorAccess"]) : toset([])

  to = aws_iam_role_policy_attachment.organization_access_admin
  id = each.key
}

data "aws_iam_policy_document" "organization_access_trust" {
  statement {
    actions = ["sts:AssumeRole"]

    principals {
      type        = "AWS"
      identifiers = ["${local.management_role}/github-terraform-apply"]
    }
  }
}

resource "aws_iam_role" "organization_access" {
  name                 = "OrganizationAccountAccessRole"
  description          = "Foundation apply (management account) manages the account baseline"
  assume_role_policy   = data.aws_iam_policy_document.organization_access_trust.json
  max_session_duration = 3600

  lifecycle {
    prevent_destroy = true
  }
}

resource "aws_iam_role_policy_attachment" "organization_access_admin" {
  #checkov:skip=CKV_AWS_274:Same rights as the role CreateAccount makes; only the foundation apply role can assume it.

  role       = aws_iam_role.organization_access.name
  policy_arn = "arn:aws:iam::aws:policy/AdministratorAccess"
}

data "aws_iam_policy_document" "foundation_read_trust" {
  statement {
    actions = ["sts:AssumeRole"]

    principals {
      type = "AWS"
      identifiers = [
        "${local.management_role}/github-terraform-plan",
        "${local.management_role}/managed/AccountFullAccessRole",
      ]
    }
  }
}

resource "aws_iam_role" "foundation_read" {
  name                 = "terraform-foundation-read"
  description          = "Foundation plan reads the account baseline (IAM only)"
  assume_role_policy   = data.aws_iam_policy_document.foundation_read_trust.json
  max_session_duration = 3600
}

data "aws_iam_policy_document" "foundation_read" {
  #checkov:skip=CKV_AWS_356:Read-only IAM actions; the baseline names roles, so a resource list would have to follow every new role.

  statement {
    sid = "ReadIam"
    actions = [
      "iam:GetOpenIDConnectProvider",
      "iam:GetPolicy",
      "iam:GetPolicyVersion",
      "iam:GetRole",
      "iam:GetRolePolicy",
      "iam:ListAttachedRolePolicies",
      "iam:ListOpenIDConnectProviders",
      "iam:ListRolePolicies",
      "iam:ListRoleTags",
    ]
    resources = ["*"]
  }
}

resource "aws_iam_role_policy" "foundation_read" {
  name   = "read-iam"
  role   = aws_iam_role.foundation_read.id
  policy = data.aws_iam_policy_document.foundation_read.json
}
