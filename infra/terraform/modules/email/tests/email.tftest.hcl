mock_provider "aws" {}

override_resource {
  target = aws_sesv2_email_identity.domain
  values = {
    dkim_signing_attributes = { tokens = ["aaa", "bbb", "ccc"] }
  }
}

variables {
  domain    = "dev.example.com"
  zone_id   = "Z0000000000000000000"
  recipient = "customer@example.com"
}

run "signs_mail_of_the_domain" {
  assert {
    condition = {
      for r in aws_route53_record.dkim : r.name => one(r.records)
      if r.type == "CNAME" && r.zone_id == var.zone_id
      } == {
      "aaa._domainkey.dev.example.com" = "aaa.dkim.amazonses.com"
      "bbb._domainkey.dev.example.com" = "bbb.dkim.amazonses.com"
      "ccc._domainkey.dev.example.com" = "ccc.dkim.amazonses.com"
    }
    error_message = "SES verifies the domain and signs its mail only with all three records."
  }
}

run "rejects_unsigned_mail_of_the_domain" {
  assert {
    condition = (
      aws_route53_record.dmarc.name == "_dmarc.dev.example.com" &&
      startswith(one(aws_route53_record.dmarc.records), "v=DMARC1; p=reject;")
    )
    error_message = "Other servers must be told to reject mail that is not signed by the domain."
  }
}

run "verifies_the_recipient" {
  assert {
    condition     = nonsensitive(aws_sesv2_email_identity.recipient.email_identity) == "customer@example.com"
    error_message = "The sandbox sends only to verified addresses."
  }
}

run "rejects_a_value_that_is_not_an_address" {
  command = plan

  variables {
    recipient = "not-an-address"
  }

  expect_failures = [var.recipient]
}
