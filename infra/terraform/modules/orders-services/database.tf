locals {
  postgres_family = "postgres${split(".", var.engine_version)[0]}"
}

resource "aws_db_subnet_group" "this" {
  name        = local.name
  description = "Isolated subnets of ${var.name}"
  subnet_ids  = var.database_subnet_ids
}

resource "aws_security_group" "database" {
  name        = "${local.name}-database"
  description = "PostgreSQL of ${local.name}"
  vpc_id      = var.vpc_id

  tags = { Name = "${local.name}-database" }
}

resource "aws_vpc_security_group_ingress_rule" "database" {
  security_group_id            = aws_security_group.database.id
  description                  = "PostgreSQL from the nodes and pods"
  referenced_security_group_id = var.client_security_group_id
  ip_protocol                  = "tcp"
  from_port                    = 5432
  to_port                      = 5432
}

resource "aws_db_parameter_group" "this" {
  name        = "${local.name}-${local.postgres_family}"
  description = "PostgreSQL of ${local.name}"
  family      = local.postgres_family

  # Already the default of RDS, which always reports it as pending-reboot; "immediate" would show a change in every plan.
  parameter {
    name         = "rds.force_ssl"
    value        = "1"
    apply_method = "pending-reboot"
  }

  # ALTER ROLE has a password in its text. These two keep it out of the log, also when it fails.
  parameter {
    name  = "log_statement"
    value = "none"
  }

  parameter {
    name  = "log_min_error_statement"
    value = "panic"
  }

  lifecycle {
    create_before_destroy = true
  }
}

resource "aws_cloudwatch_log_group" "database" {
  #checkov:skip=CKV_AWS_158:The log has no statements, so no passwords either (parameter group above); CloudWatch encrypts it with its own key.
  #checkov:skip=CKV_AWS_338:A short retention is enough for a demo database.
  name              = "/aws/rds/instance/${local.name}/postgresql"
  retention_in_days = 7
}

# A new suffix for every database, so its final snapshot never meets the one of the previous database.
resource "terraform_data" "final_snapshot" {
  triggers_replace = local.kms_key_arn
}

resource "aws_db_instance" "this" {
  #checkov:skip=CKV_AWS_118:The standard metrics are enough for the alarms; Enhanced Monitoring writes to CloudWatch Logs, billed per GB.
  #checkov:skip=CKV_AWS_353:Performance Insights is not needed for a demo database.
  #checkov:skip=CKV_AWS_157:Set per environment (multi_az).
  #checkov:skip=CKV_AWS_293:Set per environment (deletion_protection).
  #checkov:skip=CKV_AWS_161:The app logs in with passwords from Secrets Manager; IAM tokens would need AWS code in the app.
  #checkov:skip=CKV_AWS_226:The version is pinned and changed in Git, like every other version.
  identifier = local.name

  engine                     = "postgres"
  engine_version             = var.engine_version
  auto_minor_version_upgrade = false
  instance_class             = var.instance_class
  parameter_group_name       = aws_db_parameter_group.this.name

  allocated_storage = var.allocated_storage
  storage_type      = "gp3"
  storage_encrypted = true
  kms_key_id        = local.kms_key_arn

  db_name                       = "orders"
  username                      = "postgres"
  manage_master_user_password   = true
  master_user_secret_kms_key_id = local.kms_key_arn

  multi_az               = var.multi_az
  db_subnet_group_name   = aws_db_subnet_group.this.name
  vpc_security_group_ids = [aws_security_group.database.id]
  publicly_accessible    = false

  backup_retention_period   = var.backup_retention_days
  copy_tags_to_snapshot     = true
  delete_automated_backups  = !var.retain_backups
  deletion_protection       = var.deletion_protection
  skip_final_snapshot       = !var.retain_backups
  final_snapshot_identifier = var.retain_backups ? "${local.name}-final-${substr(terraform_data.final_snapshot.id, 0, 8)}" : null
  apply_immediately         = var.apply_immediately

  enabled_cloudwatch_logs_exports = ["postgresql"]

  depends_on = [aws_cloudwatch_log_group.database]
}
