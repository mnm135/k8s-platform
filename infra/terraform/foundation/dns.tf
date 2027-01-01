locals {
  domain_name = "emazik.dev"

  delegated_zones = {
    dev = [
      "ns-1366.awsdns-42.org",
      "ns-1590.awsdns-06.co.uk",
      "ns-407.awsdns-50.com",
      "ns-880.awsdns-46.net",
    ]
  }
}

resource "aws_route53_zone" "root" {
  #checkov:skip=CKV2_AWS_38:DNSSEC needs a KMS key in us-east-1 and a DS record at the registry; not worth it for a demo domain.
  #checkov:skip=CKV2_AWS_39:Query logging goes to CloudWatch Logs in us-east-1 and is billed per GB; nothing uses it yet.
  name    = local.domain_name
  comment = "HostedZone created by Route53 Registrar"

  lifecycle {
    prevent_destroy = true
  }
}

resource "aws_route53_record" "delegation" {
  for_each = local.delegated_zones

  zone_id = aws_route53_zone.root.zone_id
  name    = "${each.key}.${local.domain_name}"
  type    = "NS"
  ttl     = 300
  records = each.value
}

resource "aws_route53domains_registered_domain" "this" {
  provider = aws.us_east_1

  domain_name   = local.domain_name
  transfer_lock = true
  auto_renew    = false

  dynamic "name_server" {
    for_each = toset(aws_route53_zone.root.name_servers)

    content {
      name = name_server.value
    }
  }
}
