locals {
  app_hostname = "orders.${var.zone_name}"
  validation   = one(aws_acm_certificate.load_balancer.domain_validation_options)
}

resource "aws_route53_zone" "this" {
  #checkov:skip=CKV2_AWS_38:DNSSEC needs a KMS key in us-east-1 and the parent zone is not signed either (ADR 0022).
  #checkov:skip=CKV2_AWS_39:Query logging goes to CloudWatch Logs in us-east-1 and is billed per GB; nothing uses it yet.
  name    = var.zone_name
  comment = "Delegated from the root zone in the management account"

  lifecycle {
    prevent_destroy = true
  }
}

resource "aws_acm_certificate" "cloudfront" {
  region = "us-east-1"

  domain_name       = local.app_hostname
  validation_method = "DNS"

  lifecycle {
    create_before_destroy = true
  }
}

resource "aws_acm_certificate" "load_balancer" {
  domain_name       = local.app_hostname
  validation_method = "DNS"

  lifecycle {
    create_before_destroy = true
  }
}

resource "aws_route53_record" "certificate_validation" {
  zone_id = aws_route53_zone.this.zone_id
  name    = local.validation.resource_record_name
  type    = local.validation.resource_record_type
  ttl     = 300
  records = [local.validation.resource_record_value]

  lifecycle {
    postcondition {
      condition     = one(aws_acm_certificate.cloudfront.domain_validation_options) == local.validation
      error_message = "ACM returned different validation records for the two regions, so the CloudFront certificate needs its own record."
    }
  }
}
