mock_provider "aws" {
  mock_data "aws_partition" {
    defaults = { partition = "aws" }
  }

  mock_data "aws_caller_identity" {
    defaults = { account_id = "111122223333" }
  }

  mock_data "aws_region" {
    defaults = { region = "eu-north-1" }
  }

  mock_data "aws_iam_policy_document" {
    defaults = { json = "{\"Version\":\"2012-10-17\",\"Statement\":[]}" }
  }

  mock_resource "aws_iam_role" {
    defaults = { arn = "arn:aws:iam::111122223333:role/k8s-platform-test-notifier" }
  }

  mock_resource "aws_lambda_function" {
    defaults = { arn = "arn:aws:lambda:eu-north-1:111122223333:function:k8s-platform-test-notifier" }
  }

  mock_resource "aws_dynamodb_table" {
    defaults = { arn = "arn:aws:dynamodb:eu-north-1:111122223333:table/k8s-platform-test-notifier-idempotency" }
  }

  mock_resource "aws_cloudwatch_log_group" {
    defaults = { arn = "arn:aws:logs:eu-north-1:111122223333:log-group:/aws/lambda/k8s-platform-test-notifier" }
  }

  mock_resource "aws_cloudwatch_event_rule" {
    defaults = { arn = "arn:aws:events:eu-north-1:111122223333:rule/k8s-platform-test-orders/k8s-platform-test-notifier-order-completed" }
  }
}

override_resource {
  target = aws_sqs_queue.this
  values = {
    id  = "https://sqs.eu-north-1.amazonaws.com/111122223333/k8s-platform-test-notifier"
    arn = "arn:aws:sqs:eu-north-1:111122223333:k8s-platform-test-notifier"
  }
}

override_resource {
  target = aws_sqs_queue.dead_letter
  values = {
    id  = "https://sqs.eu-north-1.amazonaws.com/111122223333/k8s-platform-test-notifier-dlq"
    arn = "arn:aws:sqs:eu-north-1:111122223333:k8s-platform-test-notifier-dlq"
  }
}

variables {
  name            = "k8s-platform-test"
  event_bus_name  = "k8s-platform-test-orders"
  image_uri       = "111122223333.dkr.ecr.eu-north-1.amazonaws.com/notifier:sha-0123abc"
  sender          = "orders@dev.example.com"
  recipient       = "customer@example.com"
  alarm_topic_arn = "arn:aws:sns:eu-north-1:111122223333:k8s-platform-test-alerts"
}

run "takes_only_finished_orders_from_the_bus" {
  assert {
    condition = jsondecode(aws_cloudwatch_event_rule.order_completed.event_pattern) == {
      source      = ["orders"]
      detail-type = ["OrderCompleted"]
    }
    error_message = "The pattern must match what the worker publishes (apps/orders/events.go)."
  }

  assert {
    condition = (
      aws_cloudwatch_event_rule.order_completed.event_bus_name == "k8s-platform-test-orders" &&
      aws_cloudwatch_event_target.queue.event_bus_name == "k8s-platform-test-orders" &&
      aws_cloudwatch_event_target.queue.arn == aws_sqs_queue.this.arn
    )
    error_message = "The rule and its target must be on the bus of orders and lead to the queue."
  }
}

run "sends_emails_by_default" {
  assert {
    condition     = aws_cloudwatch_event_rule.order_completed.state == "ENABLED"
    error_message = "Without the switch the events must reach the queue."
  }
}

run "switch_stops_the_emails" {
  command = plan

  variables {
    send_emails = false
  }

  assert {
    condition     = aws_cloudwatch_event_rule.order_completed.state == "DISABLED"
    error_message = "With send_emails = false no event may reach the queue."
  }
}

run "keeps_events_that_cannot_be_delivered" {
  assert {
    condition     = aws_cloudwatch_event_target.queue.dead_letter_config[0].arn == aws_sqs_queue.dead_letter.arn
    error_message = "Without a dead-letter queue on the target EventBridge drops an event it cannot deliver."
  }

  assert {
    condition = jsondecode(aws_sqs_queue.this.redrive_policy) == {
      deadLetterTargetArn = aws_sqs_queue.dead_letter.arn
      maxReceiveCount     = 5
    }
    error_message = "A message must go to the dead-letter queue after 5 attempts."
  }

  assert {
    condition = (
      aws_sqs_queue.this.message_retention_seconds == 4 * 24 * 60 * 60 &&
      aws_sqs_queue.dead_letter.message_retention_seconds == 14 * 24 * 60 * 60
    )
    error_message = "The dead-letter queue must keep messages longer: their age counts from the first send."
  }

  assert {
    condition = { for key, p in aws_sqs_queue_policy.events : key => jsondecode(p.policy).Statement } == {
      for key, arn in { main = aws_sqs_queue.this.arn, dead-letter = aws_sqs_queue.dead_letter.arn } : key => [{
        Sid       = "EventsOfTheRule"
        Effect    = "Allow"
        Principal = { Service = "events.amazonaws.com" }
        Action    = "sqs:SendMessage"
        Resource  = arn
        Condition = { ArnEquals = { "aws:SourceArn" = aws_cloudwatch_event_rule.order_completed.arn } }
      }]
    }
    error_message = "Only this rule may send, to both queues."
  }
}

run "gives_the_function_what_the_code_expects" {
  assert {
    condition = nonsensitive(aws_lambda_function.this.environment[0].variables) == tomap({
      IDEMPOTENCY_TABLE = "k8s-platform-test-notifier-idempotency"
      SENDER            = "orders@dev.example.com"
      RECIPIENT         = "customer@example.com"
    })
    error_message = "apps/notifier/app.py reads these variables."
  }

  assert {
    condition = (
      aws_dynamodb_table.idempotency.hash_key == "id" &&
      aws_dynamodb_table.idempotency.ttl[0].attribute_name == "expiration" &&
      aws_dynamodb_table.idempotency.ttl[0].enabled
    )
    error_message = "Powertools uses these attribute names."
  }

  assert {
    condition     = aws_lambda_function.this.architectures == tolist(["arm64"]) && aws_lambda_function.this.image_uri == var.image_uri
    error_message = "CI builds the image for arm64 only."
  }
}

run "retries_only_failed_messages_and_never_during_a_run" {
  assert {
    condition     = aws_lambda_event_source_mapping.queue.function_response_types == toset(["ReportBatchItemFailures"])
    error_message = "Without it a partly failed batch counts as done (ADR 0040)."
  }

  assert {
    condition     = aws_sqs_queue.this.visibility_timeout_seconds >= 6 * aws_lambda_function.this.timeout
    error_message = "AWS recommends a visibility timeout of at least six times the timeout of the function."
  }

  assert {
    condition     = aws_lambda_function.this.timeout > aws_lambda_event_source_mapping.queue.batch_size * 8
    error_message = "One call of SES may take 8 s (3 s connect, 5 s read), and the batch must fit in one run."
  }
}

run "gives_the_function_only_its_own_calls" {
  assert {
    condition = nonsensitive(jsonencode([
      for s in jsondecode(aws_iam_role_policy.this.policy).Statement : {
        actions   = sort(s.Action)
        resources = s.Resource
        condition = try(s.Condition, null)
      }
      ])) == jsonencode([
      {
        actions   = ["sqs:DeleteMessage", "sqs:GetQueueAttributes", "sqs:ReceiveMessage"]
        resources = ["arn:aws:sqs:eu-north-1:111122223333:k8s-platform-test-notifier"]
        condition = null
      },
      {
        actions   = ["dynamodb:DeleteItem", "dynamodb:GetItem", "dynamodb:PutItem", "dynamodb:UpdateItem"]
        resources = ["arn:aws:dynamodb:eu-north-1:111122223333:table/k8s-platform-test-notifier-idempotency"]
        condition = null
      },
      {
        actions = ["ses:SendEmail"]
        resources = [
          "arn:aws:ses:eu-north-1:111122223333:identity/dev.example.com",
          "arn:aws:ses:eu-north-1:111122223333:identity/customer@example.com",
        ]
        condition = { StringEquals = { "ses:FromAddress" = "orders@dev.example.com" } }
      },
      {
        actions   = ["logs:CreateLogStream", "logs:PutLogEvents"]
        resources = ["arn:aws:logs:eu-north-1:111122223333:log-group:/aws/lambda/k8s-platform-test-notifier:*"]
        condition = null
      },
    ])
    error_message = "The function may use its own queue, table and log, and send only from one address."
  }
}

run "alarms_match_what_they_watch" {
  assert {
    condition = {
      for key, a in aws_cloudwatch_metric_alarm.this : key => {
        metric     = "${a.namespace} ${a.metric_name}"
        dimensions = a.dimensions
        statistic  = a.statistic
        comparison = a.comparison_operator
        threshold  = a.threshold
        period     = a.period
        periods    = a.evaluation_periods
        missing    = a.treat_missing_data
      }
      } == {
      dead-letter-queue = {
        metric     = "AWS/SQS ApproximateNumberOfMessagesVisible"
        dimensions = tomap({ QueueName = "k8s-platform-test-notifier-dlq" })
        statistic  = "Maximum"
        comparison = "GreaterThanOrEqualToThreshold"
        threshold  = 1
        period     = 60
        periods    = 1
        missing    = "notBreaching"
      }
      queue-age = {
        metric     = "AWS/SQS ApproximateAgeOfOldestMessage"
        dimensions = tomap({ QueueName = "k8s-platform-test-notifier" })
        statistic  = "Maximum"
        comparison = "GreaterThanOrEqualToThreshold"
        threshold  = 900
        period     = 60
        periods    = 3
        missing    = "notBreaching"
      }
      failed-invocations = {
        metric = "AWS/Events FailedInvocations"
        dimensions = tomap({
          EventBusName = "k8s-platform-test-orders"
          RuleName     = "k8s-platform-test-notifier-order-completed"
        })
        statistic  = "Sum"
        comparison = "GreaterThanOrEqualToThreshold"
        threshold  = 1
        period     = 60
        periods    = 1
        missing    = "notBreaching"
      }
    }
    error_message = "The alarms must match ADR 0042. A rule on a custom bus needs both dimensions, otherwise the alarm watches nothing."
  }

  assert {
    condition = alltrue([
      for a in aws_cloudwatch_metric_alarm.this :
      a.alarm_actions == toset([var.alarm_topic_arn]) && startswith(a.alarm_name, "k8s-platform-test-")
    ])
    error_message = "The topic accepts only alarms with the prefix of the environment."
  }
}

run "rejects_an_image_without_a_commit_tag" {
  command = plan

  variables {
    image_uri = "111122223333.dkr.ecr.eu-north-1.amazonaws.com/notifier:latest"
  }

  expect_failures = [var.image_uri]
}

run "rejects_a_recipient_with_a_wildcard" {
  command = plan

  variables {
    recipient = "*@example.com"
  }

  expect_failures = [var.recipient]
}
