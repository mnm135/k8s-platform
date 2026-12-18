resource "aws_iam_openid_connect_provider" "github" {
  url            = "https://${local.github_oidc_host}"
  client_id_list = ["sts.amazonaws.com"]
}

data "aws_iam_policy_document" "plan_trust" {
  statement {
    actions = ["sts:AssumeRoleWithWebIdentity"]

    principals {
      type        = "Federated"
      identifiers = [aws_iam_openid_connect_provider.github.arn]
    }

    condition {
      test     = "StringEquals"
      variable = "${local.github_oidc_host}:aud"
      values   = ["sts.amazonaws.com"]
    }

    condition {
      test     = "StringEquals"
      variable = "${local.github_oidc_host}:sub"
      values = [
        "${var.github_oidc_subject_prefix}:pull_request",
        "${var.github_oidc_subject_prefix}:ref:refs/heads/main",
      ]
    }
  }
}

resource "aws_iam_role" "terraform_plan" {
  name                 = "github-terraform-plan"
  description          = "GitHub Actions: terraform plan (read-only)"
  assume_role_policy   = data.aws_iam_policy_document.plan_trust.json
  max_session_duration = 3600
}

resource "aws_iam_role_policy_attachment" "terraform_plan_readonly" {
  role       = aws_iam_role.terraform_plan.name
  policy_arn = "arn:${data.aws_partition.current.partition}:iam::aws:policy/ReadOnlyAccess"
}

data "aws_iam_policy_document" "plan_state" {
  statement {
    sid       = "ListFoundationPrefix"
    actions   = ["s3:ListBucket"]
    resources = [aws_s3_bucket.state.arn]

    condition {
      test     = "StringLike"
      variable = "s3:prefix"
      values   = ["${local.foundation_state_prefix}*"]
    }
  }

  statement {
    sid    = "DenyListingOutsideFoundation"
    effect = "Deny"
    actions = [
      "s3:ListBucket",
      "s3:ListBucketMultipartUploads",
      "s3:ListBucketVersions",
    ]
    resources = [aws_s3_bucket.state.arn]

    condition {
      test     = "StringNotLike"
      variable = "s3:prefix"
      values   = ["${local.foundation_state_prefix}*"]
    }
  }

  statement {
    sid       = "ReadFoundationState"
    actions   = ["s3:GetObject"]
    resources = ["${aws_s3_bucket.state.arn}/${local.foundation_state_prefix}*"]
  }

  statement {
    sid       = "WriteFoundationLockFilesOnly"
    actions   = ["s3:PutObject", "s3:DeleteObject"]
    resources = ["${aws_s3_bucket.state.arn}/${local.foundation_state_prefix}*.tflock"]
  }

  statement {
    sid       = "UseStateKey"
    actions   = ["kms:Decrypt", "kms:Encrypt", "kms:GenerateDataKey"]
    resources = [aws_kms_alias.state.target_key_arn]
  }
}

resource "aws_iam_role_policy" "terraform_plan_state" {
  name   = "terraform-state"
  role   = aws_iam_role.terraform_plan.id
  policy = data.aws_iam_policy_document.plan_state.json
}

module "plan_data_guard" {
  source = "../modules/plan-data-guard"

  readable_object_arns = ["${aws_s3_bucket.state.arn}/${local.foundation_state_prefix}*"]
}

resource "aws_iam_role_policy" "terraform_plan_data_guard" {
  name   = "deny-data-reads"
  role   = aws_iam_role.terraform_plan.id
  policy = module.plan_data_guard.json
}

data "aws_iam_policy_document" "plan_workloads_read" {
  statement {
    sid       = "AssumeFoundationReadRoles"
    actions   = ["sts:AssumeRole"]
    resources = [for id in values(local.workloads_accounts) : "arn:${local.partition}:iam::${id}:role/terraform-foundation-read"]
  }
}

resource "aws_iam_role_policy" "terraform_plan_workloads_read" {
  count = length(local.workloads_accounts) > 0 ? 1 : 0

  name   = "assume-foundation-read"
  role   = aws_iam_role.terraform_plan.id
  policy = data.aws_iam_policy_document.plan_workloads_read.json
}

data "aws_iam_policy_document" "apply_trust" {
  statement {
    actions = ["sts:AssumeRoleWithWebIdentity"]

    principals {
      type        = "Federated"
      identifiers = [aws_iam_openid_connect_provider.github.arn]
    }

    condition {
      test     = "StringEquals"
      variable = "${local.github_oidc_host}:aud"
      values   = ["sts.amazonaws.com"]
    }

    condition {
      test     = "StringEquals"
      variable = "${local.github_oidc_host}:sub"
      values   = ["${var.github_oidc_subject_prefix}:environment:${var.github_apply_environment}"]
    }
  }
}

resource "aws_iam_role" "terraform_apply" {
  name                 = "github-terraform-apply"
  description          = "GitHub Actions: terraform apply (environment ${var.github_apply_environment})"
  assume_role_policy   = data.aws_iam_policy_document.apply_trust.json
  max_session_duration = 3600
}

resource "aws_iam_role_policy_attachment" "terraform_apply_admin" {
  #checkov:skip=CKV_AWS_274:Foundation manages org-wide services in the management account; guarded by the environment reviewer (see comment above).

  role       = aws_iam_role.terraform_apply.name
  policy_arn = "arn:${data.aws_partition.current.partition}:iam::aws:policy/AdministratorAccess"
}
