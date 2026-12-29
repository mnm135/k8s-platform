mock_provider "aws" {
  mock_resource "aws_cloudfront_distribution" {
    defaults = {
      arn            = "arn:aws:cloudfront::111111111111:distribution/E1"
      domain_name    = "d1.cloudfront.net"
      hosted_zone_id = "Z2FDTNDATAQYW2"
    }
  }

  mock_resource "aws_cloudfront_vpc_origin" {
    defaults = { id = "vo_1" }
  }

  mock_resource "aws_cloudfront_origin_access_control" {
    defaults = { id = "oac-1" }
  }

  mock_resource "aws_s3_bucket" {
    defaults = {
      arn                         = "arn:aws:s3:::frontend"
      bucket_regional_domain_name = "frontend.s3.eu-north-1.amazonaws.com"
    }
  }

  mock_resource "aws_wafv2_web_acl" {
    defaults = { arn = "arn:aws:wafv2:us-east-1:111111111111:global/webacl/test/1" }
  }

  mock_data "aws_security_group" {
    defaults = { id = "sg-cloudfront" }
  }

}

variables {
  name            = "test"
  hostname        = "orders.dev.example.com"
  zone_id         = "Z0000000000000000000"
  certificate_arn = "arn:aws:acm:us-east-1:111111111111:certificate/1"

  load_balancer = {
    arn               = "arn:aws:elasticloadbalancing:eu-north-1:111111111111:loadbalancer/app/test/1"
    arn_suffix        = "app/test/1"
    dns_name          = "internal-test.eu-north-1.elb.amazonaws.com"
    vpc_id            = "vpc-1"
    security_group_id = "sg-alb"
  }

  frontend_bucket_name = "frontend"
  alarm_topic_arn      = "arn:aws:sns:eu-north-1:111111111111:test-alerts"
}

run "only_cloudfront_reaches_the_load_balancer" {
  assert {
    condition = (
      aws_vpc_security_group_ingress_rule.cloudfront.security_group_id == "sg-alb" &&
      aws_vpc_security_group_ingress_rule.cloudfront.referenced_security_group_id == "sg-cloudfront" &&
      aws_vpc_security_group_ingress_rule.cloudfront.cidr_ipv4 == null &&
      aws_vpc_security_group_ingress_rule.cloudfront.from_port == 443 &&
      aws_vpc_security_group_ingress_rule.cloudfront.to_port == 443
    )
    error_message = "The ALB must accept port 443 from the CloudFront security group only."
  }

  assert {
    condition     = aws_cloudfront_vpc_origin.api.vpc_origin_endpoint_config[0].origin_protocol_policy == "https-only"
    error_message = "CloudFront must talk to the ALB over HTTPS."
  }
}

run "api_goes_to_the_load_balancer_uncached" {
  assert {
    condition = (
      length(aws_cloudfront_distribution.this.ordered_cache_behavior) == 1 &&
      aws_cloudfront_distribution.this.ordered_cache_behavior[0].path_pattern == "/api/*" &&
      one([
        for o in aws_cloudfront_distribution.this.origin : o.vpc_origin_config[0].vpc_origin_id
        if o.origin_id == aws_cloudfront_distribution.this.ordered_cache_behavior[0].target_origin_id
      ]) == "vo_1"
    )
    error_message = "/api/* must go to the VPC origin."
  }

  assert {
    condition     = aws_cloudfront_distribution.this.ordered_cache_behavior[0].cache_policy_id == "4135ea2d-6df8-44a3-9df3-4b5a84be39ad"
    error_message = "Answers of the API must not be cached."
  }

  assert {
    condition = (
      aws_cloudfront_distribution.this.ordered_cache_behavior[0].origin_request_policy_id == "216adef6-5c7f-47e4-b989-5492eafa07d3"
    )
    error_message = "The Host header must reach the ALB: its certificate and its route match the public name."
  }

  assert {
    condition     = contains(aws_cloudfront_distribution.this.ordered_cache_behavior[0].allowed_methods, "POST")
    error_message = "Orders are created with POST."
  }
}

run "frontend_comes_from_the_private_bucket" {
  assert {
    condition = one([
      for o in aws_cloudfront_distribution.this.origin : o.origin_access_control_id
      if o.origin_id == aws_cloudfront_distribution.this.default_cache_behavior[0].target_origin_id
    ]) == "oac-1"
    error_message = "The default behavior must read the bucket through origin access control."
  }

  assert {
    condition     = aws_cloudfront_distribution.this.default_cache_behavior[0].origin_request_policy_id == null
    error_message = "S3 rejects signed requests that carry the Host header of the viewer."
  }

  assert {
    condition = [
      for s in jsondecode(aws_s3_bucket_policy.frontend.policy).Statement : {
        action       = s.Action
        service      = s.Principal.Service
        distribution = s.Condition.StringEquals["aws:SourceArn"]
        resource     = s.Resource
      } if s.Effect == "Allow"
      ] == [{
        action       = "s3:GetObject"
        service      = "cloudfront.amazonaws.com"
        distribution = aws_cloudfront_distribution.this.arn
        resource     = "${aws_s3_bucket.frontend.arn}/*"
    }]
    error_message = "Only this distribution may read the bucket, and nothing else than objects."
  }
}

run "web_acl" {
  variables {
    rate_limit      = 50
    post_rate_limit = 15
  }

  assert {
    condition = (
      aws_wafv2_web_acl.this.region == "us-east-1" &&
      aws_wafv2_web_acl.this.scope == "CLOUDFRONT" &&
      aws_cloudfront_distribution.this.web_acl_id == aws_wafv2_web_acl.this.arn
    )
    error_message = "The distribution must use a CLOUDFRONT web ACL from us-east-1."
  }

  assert {
    condition = [
      for r in aws_wafv2_web_acl.this.rule : {
        limit          = r.statement[0].rate_based_statement[0].limit
        window_seconds = r.statement[0].rate_based_statement[0].evaluation_window_sec
        counted_by     = r.statement[0].rate_based_statement[0].aggregate_key_type
      } if r.name == "rate-limit-per-ip" && length(r.action[0].block) == 1
      ] == [{
        limit          = 50
        window_seconds = 60
        counted_by     = "IP"
    }]
    error_message = "The web ACL must block an address above the rate limit."
  }

  assert {
    condition = [
      for r in aws_wafv2_web_acl.this.rule : {
        limit          = r.statement[0].rate_based_statement[0].limit
        window_seconds = r.statement[0].rate_based_statement[0].evaluation_window_sec
        counted_by     = r.statement[0].rate_based_statement[0].aggregate_key_type
        methods = [
          for match in r.statement[0].rate_based_statement[0].scope_down_statement[0].byte_match_statement :
          "${match.positional_constraint} ${match.search_string}" if length(match.field_to_match[0].method) == 1
        ]
      } if r.name == "rate-limit-post-per-ip" && length(r.action[0].block) == 1
      ] == [{
        limit          = 15
        window_seconds = 60
        counted_by     = "IP"
        methods        = ["EXACTLY POST"]
    }]
    error_message = "Orders need their own, lower limit that counts only POST."
  }

  assert {
    condition = toset([
      for r in aws_wafv2_web_acl.this.rule : r.statement[0].managed_rule_group_statement[0].name
      if length(r.override_action) == 1 && length(r.override_action[0].none) == 1
    ]) == toset(["AWSManagedRulesCommonRuleSet", "AWSManagedRulesKnownBadInputsRuleSet"])
    error_message = "Both managed rule groups must be active, not in count mode."
  }
}

run "security_headers_on_every_path" {
  assert {
    condition = toset([
      aws_cloudfront_distribution.this.default_cache_behavior[0].response_headers_policy_id,
      aws_cloudfront_distribution.this.ordered_cache_behavior[0].response_headers_policy_id,
    ]) == toset(["67f7725c-6f97-4210-82d7-5512b31e9d03"])
    error_message = "Both behaviors must send the managed security headers."
  }
}

run "public_name" {
  assert {
    condition = (
      aws_cloudfront_distribution.this.aliases == toset(["orders.dev.example.com"]) &&
      aws_cloudfront_distribution.this.viewer_certificate[0].acm_certificate_arn == var.certificate_arn
    )
    error_message = "The distribution must serve the public name with its certificate."
  }

  assert {
    condition = alltrue([
      for type in ["A", "AAAA"] :
      aws_route53_record.app[type].name == "orders.dev.example.com" &&
      aws_route53_record.app[type].alias[0].name == "d1.cloudfront.net"
    ])
    error_message = "IPv4 and IPv6 records must point to the distribution."
  }
}

run "rejects_certificate_from_another_region" {
  command = plan

  variables {
    certificate_arn = "arn:aws:acm:eu-north-1:111111111111:certificate/1"
  }

  expect_failures = [var.certificate_arn]
}

run "rejects_rate_limit_below_the_minimum" {
  command = plan

  variables {
    rate_limit = 9
  }

  expect_failures = [var.rate_limit]
}

run "rejects_post_rate_limit_that_never_applies" {
  command = plan

  variables {
    rate_limit      = 50
    post_rate_limit = 50
  }

  expect_failures = [var.post_rate_limit]
}

run "rejects_rate_limit_above_the_maximum" {
  command = plan

  variables {
    rate_limit = 2000000001
  }

  expect_failures = [var.rate_limit]
}

run "rejects_rate_limit_with_a_fraction" {
  command = plan

  variables {
    rate_limit = 10.5
  }

  expect_failures = [var.rate_limit]
}

run "reports_errors_of_the_app_and_of_the_load_balancer" {
  assert {
    condition = toset([for a in aws_cloudwatch_metric_alarm.alb_5xx : a.metric_name]) == toset([
      "HTTPCode_Target_5XX_Count",
      "HTTPCode_ELB_5XX_Count",
    ])
    error_message = "Without a ready pod only the load balancer returns errors, so both metrics need an alarm."
  }

  assert {
    condition = alltrue([
      for a in aws_cloudwatch_metric_alarm.alb_5xx : {
        namespace  = a.namespace
        dimensions = a.dimensions
        statistic  = a.statistic
        comparison = a.comparison_operator
        threshold  = a.threshold
        period     = a.period
        periods    = a.evaluation_periods
        missing    = a.treat_missing_data
        } == {
        namespace  = "AWS/ApplicationELB"
        dimensions = tomap({ LoadBalancer = "app/test/1" })
        statistic  = "Sum"
        comparison = "GreaterThanOrEqualToThreshold"
        threshold  = 5
        period     = 300
        periods    = 1
        missing    = "notBreaching"
      }
    ])
    error_message = "The alarms must fire at 5 errors of this load balancer in 5 minutes (ADR 0038); no traffic is not an error."
  }

  assert {
    condition     = alltrue([for a in aws_cloudwatch_metric_alarm.alb_5xx : a.alarm_actions == toset([var.alarm_topic_arn])])
    error_message = "The alarms must notify the topic."
  }
}
