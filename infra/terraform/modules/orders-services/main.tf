data "aws_caller_identity" "current" {}

data "aws_region" "current" {}

locals {
  name        = "${var.name}-orders"
  kms_key_arn = var.kms_key_arn == null ? aws_kms_key.this[0].arn : var.kms_key_arn
}

resource "aws_kms_key" "this" {
  #checkov:skip=CKV2_AWS_64:The default key policy is the one we want: the account manages the key and IAM policies decide the rest.
  count = var.kms_key_arn == null ? 1 : 0

  description             = "Database and secrets of ${local.name}"
  enable_key_rotation     = true
  deletion_window_in_days = 7
}

resource "aws_kms_alias" "this" {
  count = var.kms_key_arn == null ? 1 : 0

  name          = "alias/${local.name}"
  target_key_id = aws_kms_key.this[0].key_id
}
