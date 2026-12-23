mock_provider "aws" {
  mock_data "aws_iam_openid_connect_provider" {
    defaults = { arn = "arn:aws:iam::111122223333:oidc-provider/token.actions.githubusercontent.com" }
  }

  mock_data "aws_iam_policy_document" {
    defaults = { json = "{\"Version\":\"2012-10-17\",\"Statement\":[]}" }
  }

  mock_resource "aws_ecr_repository" {
    defaults = { arn = "arn:aws:ecr:eu-north-1:111122223333:repository/orders" }
  }
}

variables {
  repository_name            = "orders"
  github_oidc_subject_prefix = "repo:owner@1/repo@2"
}

run "repository" {
  assert {
    condition     = aws_ecr_repository.this.image_tag_mutability == "IMMUTABLE"
    error_message = "A published tag must not be overwritten."
  }

  assert {
    condition     = one(aws_ecr_registry_scanning_configuration.this.rule).scan_frequency == "SCAN_ON_PUSH"
    error_message = "Images must be scanned on push."
  }

  assert {
    condition     = jsondecode(aws_ecr_lifecycle_policy.this.policy).rules[1].selection.countNumber == 50
    error_message = "The newest 50 releases must stay."
  }
}

run "push_role_trusts_only_main" {
  assert {
    condition = one([
      for c in data.aws_iam_policy_document.push_trust.statement[0].condition : c.values
      if c.variable == "token.actions.githubusercontent.com:sub"
    ]) == tolist(["repo:owner@1/repo@2:ref:refs/heads/main"])
    error_message = "Only workflows on main may push."
  }
}

run "push_role_reaches_one_repository" {
  assert {
    condition = alltrue([
      for s in data.aws_iam_policy_document.push.statement :
      s.sid == "LogIn"
      ? s.actions == toset(["ecr:GetAuthorizationToken"])
      : s.resources == toset(["arn:aws:ecr:eu-north-1:111122223333:repository/orders"])
    ])
    error_message = "Only the login action may use a wildcard resource."
  }

  assert {
    condition = length([
      for a in flatten([for s in data.aws_iam_policy_document.push.statement : tolist(s.actions)]) : a
      if strcontains(a, "Delete") || strcontains(a, "*")
    ]) == 0
    error_message = "The push role must not delete images or use wildcard actions."
  }
}

run "rejects_low_retention" {
  command = plan

  variables {
    keep_images = 5
  }

  expect_failures = [var.keep_images]
}

run "rejects_mutable_subject" {
  command = plan

  variables {
    github_oidc_subject_prefix = "repo:owner/repo"
  }

  expect_failures = [var.github_oidc_subject_prefix]
}
