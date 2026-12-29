resource "aws_kms_key" "state" {
  description             = "Terraform state bucket (k8s-platform)"
  enable_key_rotation     = true
  deletion_window_in_days = 30
  policy                  = data.aws_iam_policy_document.state_key.json

  lifecycle {
    prevent_destroy = true
  }
}

data "aws_iam_policy_document" "state_key" {
  #checkov:skip=CKV_AWS_111:In a key policy "*" means this key only; this is the default account statement.
  #checkov:skip=CKV_AWS_356:Same as above: key policies use "*" for the key itself.
  #checkov:skip=CKV_AWS_109:Same as above: only the account root principal is allowed, IAM policies decide the rest.

  statement {
    sid       = "AccountRootManagesKey"
    actions   = ["kms:*"]
    resources = ["*"]

    principals {
      type        = "AWS"
      identifiers = ["arn:${data.aws_partition.current.partition}:iam::${var.account_id}:root"]
    }
  }

  dynamic "statement" {
    for_each = length(local.workloads_ci) > 0 ? ["workloads"] : []

    content {
      sid       = "WorkloadsCiUsesKeyViaS3"
      actions   = ["kms:Decrypt", "kms:Encrypt", "kms:GenerateDataKey"]
      resources = ["*"]

      principals {
        type        = "AWS"
        identifiers = [for ci in values(local.workloads_ci) : ci.account_root]
      }

      condition {
        test     = "ArnLike"
        variable = "aws:PrincipalArn"
        values   = flatten([for ci in values(local.workloads_ci) : [ci.plan_role, ci.apply_role, ci.operator_roles]])
      }

      condition {
        test     = "StringEquals"
        variable = "kms:ViaService"
        values   = ["s3.${local.region}.amazonaws.com"]
      }
    }
  }
}

resource "aws_kms_alias" "state" {
  name          = "alias/k8s-platform-tfstate"
  target_key_id = aws_kms_key.state.key_id
}
