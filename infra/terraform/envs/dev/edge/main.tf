locals {
  name     = "k8s-platform-dev"
  hostname = "orders.dev.emazik.dev"
}

data "aws_lb" "gateway" {
  name = local.name

  lifecycle {
    postcondition {
      condition     = self.internal
      error_message = "The load balancer ${local.name} is public. CloudFront must be the only entry (ADR 0029)."
    }
  }
}

data "aws_security_group" "load_balancer" {
  name   = "${local.name}-alb"
  vpc_id = data.aws_lb.gateway.vpc_id

  lifecycle {
    postcondition {
      condition     = contains(data.aws_lb.gateway.security_groups, self.id)
      error_message = "The load balancer ${local.name} does not use the security group ${local.name}-alb."
    }
  }
}

data "aws_route53_zone" "this" {
  name = "dev.emazik.dev"
}

data "aws_acm_certificate" "cloudfront" {
  region = "us-east-1"

  domain      = local.hostname
  statuses    = ["ISSUED"]
  most_recent = true
}

data "aws_sns_topic" "alerts" {
  name = "${local.name}-alerts"
}

module "edge" {
  source = "../../../modules/edge"

  name            = local.name
  hostname        = local.hostname
  zone_id         = data.aws_route53_zone.this.zone_id
  certificate_arn = data.aws_acm_certificate.cloudfront.arn

  load_balancer = {
    arn               = data.aws_lb.gateway.arn
    arn_suffix        = data.aws_lb.gateway.arn_suffix
    dns_name          = data.aws_lb.gateway.dns_name
    vpc_id            = data.aws_lb.gateway.vpc_id
    security_group_id = data.aws_security_group.load_balancer.id
  }

  frontend_bucket_name = "${local.name}-frontend-${var.account_id}"

  alarm_topic_arn = data.aws_sns_topic.alerts.arn
}
