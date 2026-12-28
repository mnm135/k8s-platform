mock_provider "aws" {
  mock_data "aws_iam_openid_connect_provider" {
    defaults = { arn = "arn:aws:iam::111122223333:oidc-provider/token.actions.githubusercontent.com" }
  }

  mock_data "aws_iam_policy_document" {
    defaults = { json = "{\"Version\":\"2012-10-17\",\"Statement\":[]}" }
  }

  mock_data "aws_caller_identity" {
    defaults = { account_id = "111122223333" }
  }

  mock_data "aws_partition" {
    defaults = { partition = "aws" }
  }

  mock_data "aws_region" {
    defaults = { region = "eu-north-1" }
  }
}

override_resource {
  target = aws_ecr_repository.this["orders"]
  values = { arn = "arn:aws:ecr:eu-north-1:111122223333:repository/orders" }
}

override_resource {
  target = aws_ecr_repository.this["notifier"]
  values = { arn = "arn:aws:ecr:eu-north-1:111122223333:repository/notifier" }
}

variables {
  repositories = {
    orders   = {}
    notifier = { lambda = true }
  }
  github_oidc_subject_prefix = "repo:owner@1/repo@2"
}

run "repositories" {
  assert {
    condition     = alltrue([for r in aws_ecr_repository.this : r.image_tag_mutability == "IMMUTABLE"])
    error_message = "A published tag must not be overwritten."
  }

  assert {
    condition     = one(aws_ecr_registry_scanning_configuration.this.rule).scan_frequency == "SCAN_ON_PUSH"
    error_message = "Images must be scanned on push."
  }

  assert {
    condition     = alltrue([for p in aws_ecr_lifecycle_policy.this : jsondecode(p.policy).rules[1].selection.countNumber == 50])
    error_message = "The newest 50 releases must stay."
  }
}

run "only_lambda_of_this_account_pulls_the_notifier" {
  assert {
    condition     = keys(aws_ecr_repository_policy.lambda_pull) == ["notifier"]
    error_message = "Lambda needs the notifier image and must not get a policy on the orders repository."
  }

  assert {
    condition = one(data.aws_iam_policy_document.lambda_pull.statement[0].condition).values == tolist([
      "arn:aws:lambda:eu-north-1:111122223333:function:*"
    ])
    error_message = "Only functions of this account may use the image."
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

run "push_role_reaches_only_these_repositories" {
  assert {
    condition = alltrue([
      for s in data.aws_iam_policy_document.push.statement :
      s.sid == "LogIn"
      ? s.actions == toset(["ecr:GetAuthorizationToken"])
      : s.resources == toset([
        "arn:aws:ecr:eu-north-1:111122223333:repository/notifier",
        "arn:aws:ecr:eu-north-1:111122223333:repository/orders",
      ])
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
