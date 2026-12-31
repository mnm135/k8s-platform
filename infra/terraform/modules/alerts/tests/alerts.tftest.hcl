mock_provider "aws" {
  source = "../../tests/aws"

  mock_resource "aws_sns_topic" {
    defaults = { arn = "arn:aws:sns:eu-north-1:111122223333:k8s-platform-test-alerts" }
  }
}

variables {
  name  = "k8s-platform-test"
  email = "alerts@example.com"
}

run "sends_alarms_to_the_address" {
  assert {
    condition     = aws_sns_topic.this.name == "k8s-platform-test-alerts"
    error_message = "The stacks with alarms look the topic up by this name."
  }

  assert {
    condition = (
      aws_sns_topic_subscription.email.protocol == "email" &&
      aws_sns_topic_subscription.email.endpoint == "alerts@example.com" &&
      aws_sns_topic_subscription.email.topic_arn == aws_sns_topic.this.arn
    )
    error_message = "The address must be subscribed to the topic."
  }
}

run "lets_cloudwatch_publish_only_alarms_of_this_environment" {
  assert {
    condition = (
      length(data.aws_iam_policy_document.publish.statement) == 1 &&
      one(data.aws_iam_policy_document.publish.statement[0].principals).identifiers == toset(["cloudwatch.amazonaws.com"]) &&
      { for c in data.aws_iam_policy_document.publish.statement[0].condition : c.variable => one(c.values) } == {
        "aws:SourceAccount" = "111122223333"
        "aws:SourceArn"     = "arn:aws:cloudwatch:eu-north-1:111122223333:alarm:k8s-platform-test-*"
      }
    )
    error_message = "The policy must let CloudWatch publish only for alarms of this account and environment."
  }
}

run "rejects_a_value_that_is_not_an_address" {
  command = plan

  variables {
    email = "not-an-address"
  }

  expect_failures = [var.email]
}
