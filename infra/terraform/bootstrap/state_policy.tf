resource "aws_s3_bucket_policy" "state" {
  bucket = aws_s3_bucket.state.id
  policy = data.aws_iam_policy_document.state_bucket.json

  depends_on = [aws_s3_bucket_public_access_block.state]

  lifecycle {
    precondition {
      condition     = alltrue([for env in var.workloads_envs : contains(keys(local.workloads_accounts), env)])
      error_message = "Not every account in workloads_envs is an ACTIVE workloads-<env> account of the organisation; applying would remove its state access. Fix the account or set workloads_envs (for a run before foundation: TF_VAR_workloads_envs='[]')."
    }
  }
}

data "aws_iam_policy_document" "state_bucket" {
  statement {
    sid     = "DenyInsecureTransport"
    effect  = "Deny"
    actions = ["s3:*"]
    resources = [
      aws_s3_bucket.state.arn,
      "${aws_s3_bucket.state.arn}/*",
    ]

    principals {
      type        = "*"
      identifiers = ["*"]
    }

    condition {
      test     = "Bool"
      variable = "aws:SecureTransport"
      values   = ["false"]
    }
  }

  statement {
    sid       = "DenyNonKmsEncryption"
    effect    = "Deny"
    actions   = ["s3:PutObject"]
    resources = ["${aws_s3_bucket.state.arn}/*"]

    principals {
      type        = "*"
      identifiers = ["*"]
    }

    condition {
      test     = "Null"
      variable = "s3:x-amz-server-side-encryption"
      values   = ["false"]
    }

    condition {
      test     = "StringNotEquals"
      variable = "s3:x-amz-server-side-encryption"
      values   = ["aws:kms"]
    }
  }

  dynamic "statement" {
    for_each = local.workloads_ci

    content {
      sid       = "ListStatePrefix${title(statement.key)}"
      actions   = ["s3:ListBucket"]
      resources = [aws_s3_bucket.state.arn]

      principals {
        type        = "AWS"
        identifiers = [statement.value.account_root]
      }

      condition {
        test     = "ArnLike"
        variable = "aws:PrincipalArn"
        values   = concat([statement.value.plan_role, statement.value.apply_role], statement.value.operator_roles)
      }

      condition {
        test     = "StringLike"
        variable = "s3:prefix"
        values   = ["${statement.value.prefix}*"]
      }
    }
  }

  dynamic "statement" {
    for_each = local.workloads_ci

    content {
      sid       = "ReadState${title(statement.key)}"
      actions   = ["s3:GetObject"]
      resources = ["${aws_s3_bucket.state.arn}/${statement.value.prefix}*"]

      principals {
        type        = "AWS"
        identifiers = [statement.value.account_root]
      }

      condition {
        test     = "ArnLike"
        variable = "aws:PrincipalArn"
        values   = concat([statement.value.plan_role, statement.value.apply_role], statement.value.operator_roles)
      }
    }
  }

  dynamic "statement" {
    for_each = local.workloads_ci

    content {
      sid       = "WriteLockFiles${title(statement.key)}"
      actions   = ["s3:PutObject", "s3:DeleteObject"]
      resources = ["${aws_s3_bucket.state.arn}/${statement.value.prefix}*.tflock"]

      principals {
        type        = "AWS"
        identifiers = [statement.value.account_root]
      }

      condition {
        test     = "ArnLike"
        variable = "aws:PrincipalArn"
        values   = concat([statement.value.plan_role, statement.value.apply_role], statement.value.operator_roles)
      }
    }
  }

  dynamic "statement" {
    for_each = local.workloads_ci

    content {
      sid       = "WriteState${title(statement.key)}"
      actions   = ["s3:PutObject"]
      resources = ["${aws_s3_bucket.state.arn}/${statement.value.prefix}*"]

      principals {
        type        = "AWS"
        identifiers = [statement.value.account_root]
      }

      condition {
        test     = "ArnLike"
        variable = "aws:PrincipalArn"
        values   = concat([statement.value.apply_role], statement.value.operator_roles)
      }
    }
  }
}
