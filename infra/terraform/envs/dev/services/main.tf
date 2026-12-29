locals {
  name      = "k8s-platform-dev"
  namespace = "orders-dev"
  sender    = "orders@dev.emazik.dev"

  notifier_image_tag = trimspace(file("${path.module}/notifier.tag"))
}

data "aws_vpc" "this" {
  tags = { Name = local.name }
}

data "aws_subnets" "isolated" {
  filter {
    name   = "vpc-id"
    values = [data.aws_vpc.this.id]
  }

  tags = { tier = "isolated" }
}

data "aws_security_group" "nodes" {
  vpc_id = data.aws_vpc.this.id
  tags   = { "karpenter.sh/discovery" = local.name }
}

data "aws_sns_topic" "alerts" {
  name = "${local.name}-alerts"
}

module "orders_services" {
  source = "../../../modules/orders-services"

  name         = local.name
  cluster_name = local.name
  namespace    = local.namespace

  vpc_id                   = data.aws_vpc.this.id
  database_subnet_ids      = sort(data.aws_subnets.isolated.ids)
  client_security_group_id = data.aws_security_group.nodes.id

  engine_version        = "18.7"
  multi_az              = false
  backup_retention_days = 1
  deletion_protection   = false
  retain_backups        = false
  apply_immediately     = true

  password_versions = { migrator = 1, app = 1 }

  ready_event_target_ids = [module.notifier.ready_event_target_id]

  alarm_topic_arn = data.aws_sns_topic.alerts.arn
}

module "notifier" {
  source = "../../../modules/notifier"

  name           = local.name
  event_bus_name = module.orders_services.event_bus_name
  image_uri      = "${var.account_id}.dkr.ecr.${local.region}.amazonaws.com/notifier:${local.notifier_image_tag}"

  sender    = local.sender
  recipient = var.notification_email

  send_emails = var.send_emails

  alarm_topic_arn = data.aws_sns_topic.alerts.arn
}
