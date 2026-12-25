mock_provider "aws" {
  mock_resource "aws_acm_certificate" {
    defaults = {
      domain_validation_options = [{
        domain_name           = "orders.dev.example.com"
        resource_record_name  = "_a1.orders.dev.example.com."
        resource_record_type  = "CNAME"
        resource_record_value = "_b2.acm-validations.aws."
      }]
    }
  }

  mock_resource "aws_route53_zone" {
    defaults = { zone_id = "Z0000000000000000000" }
  }
}

variables {
  zone_name    = "dev.example.com"
  app_hostname = "orders.dev.example.com"
}

run "certificates" {
  assert {
    condition     = aws_acm_certificate.cloudfront.region == "us-east-1"
    error_message = "CloudFront accepts certificates from us-east-1 only."
  }

  assert {
    condition = alltrue([
      for c in [aws_acm_certificate.cloudfront, aws_acm_certificate.load_balancer] :
      c.domain_name == "orders.dev.example.com" && c.validation_method == "DNS"
    ])
    error_message = "Both certificates must cover the application name and renew through DNS."
  }
}

run "validation_record_is_in_the_zone" {
  assert {
    condition     = aws_route53_record.certificate_validation.zone_id == "Z0000000000000000000"
    error_message = "The validation record must be in the zone of the environment."
  }

  assert {
    condition     = aws_route53_record.certificate_validation.records == toset(["_b2.acm-validations.aws."])
    error_message = "The record must carry the value ACM asked for."
  }
}

run "stops_when_regions_need_different_records" {
  override_resource {
    target = aws_acm_certificate.cloudfront
    values = {
      domain_validation_options = [{
        domain_name           = "orders.dev.example.com"
        resource_record_name  = "_a1.orders.dev.example.com."
        resource_record_type  = "CNAME"
        resource_record_value = "_other.acm-validations.aws."
      }]
    }
  }

  state_key = "different_records"

  expect_failures = [aws_route53_record.certificate_validation]
}

run "stops_when_only_the_record_name_differs" {
  override_resource {
    target = aws_acm_certificate.cloudfront
    values = {
      domain_validation_options = [{
        domain_name           = "orders.dev.example.com"
        resource_record_name  = "_other.orders.dev.example.com."
        resource_record_type  = "CNAME"
        resource_record_value = "_b2.acm-validations.aws."
      }]
    }
  }

  state_key = "different_record_name"

  expect_failures = [aws_route53_record.certificate_validation]
}

run "rejects_name_without_the_zone" {
  command = plan

  variables {
    app_hostname = "orders"
  }

  expect_failures = [var.app_hostname]
}

run "rejects_name_outside_the_zone" {
  command = plan

  variables {
    app_hostname = "orders.example.com"
  }

  expect_failures = [var.app_hostname]
}

run "rejects_name_two_labels_below" {
  command = plan

  variables {
    app_hostname = "api.orders.dev.example.com"
  }

  expect_failures = [var.app_hostname]
}

run "rejects_trailing_dot" {
  command = plan

  variables {
    zone_name    = "dev.example.com."
    app_hostname = "orders.dev.example.com."
  }

  expect_failures = [var.zone_name]
}
