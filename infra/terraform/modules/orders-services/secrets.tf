locals {
  database_users = {
    migrator = "orders_migrator"
    app      = "orders_app"
  }
}

ephemeral "aws_secretsmanager_random_password" "database" {
  for_each = local.database_users

  password_length     = 32
  exclude_punctuation = true
}

resource "aws_secretsmanager_secret" "database" {
  #checkov:skip=CKV2_AWS_57:Rotated by hand with password_versions; automatic rotation would need a Lambda function in the VPC.
  for_each = local.database_users

  name        = "${var.name}/orders/${each.key}"
  description = "Database user ${each.value} of ${local.name}"
  kms_key_id  = local.kms_key_arn

  # A secret waiting for deletion keeps its name, and the next environment could not be created.
  recovery_window_in_days = 0
}

resource "aws_secretsmanager_secret_version" "database" {
  for_each = local.database_users

  secret_id = aws_secretsmanager_secret.database[each.key].id
  secret_string_wo = jsonencode({
    username = each.value
    password = ephemeral.aws_secretsmanager_random_password.database[each.key].random_password
  })
  secret_string_wo_version = var.password_versions[each.key]
}
