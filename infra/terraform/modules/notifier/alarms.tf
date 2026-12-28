locals {
  alarms = {
    dead-letter-queue = {
      description = "The e-mail of a finished order was not sent and its event waits in the dead-letter queue. Find the cause in the log of the function or in the attributes of the message, then redrive with the main queue as the explicit destination (runbook notifier-redrive.md)."
      namespace   = "AWS/SQS"
      metric      = "ApproximateNumberOfMessagesVisible"
      dimensions  = { QueueName = aws_sqs_queue.dead_letter.name }
      statistic   = "Maximum"
      threshold   = 1
      minutes     = 1
    }
    queue-age = {
      description = "An event has waited in the queue of the notifier for over 15 minutes. Check that the event source mapping of the function is enabled and that the function is not throttled."
      namespace   = "AWS/SQS"
      metric      = "ApproximateAgeOfOldestMessage"
      dimensions  = { QueueName = aws_sqs_queue.this.name }
      statistic   = "Maximum"
      threshold   = 900
      minutes     = 3
    }
    failed-invocations = {
      description = "EventBridge could not put an event in the queue of the notifier. Check the queue policies. If the event is not in the dead-letter queue either, it is lost."
      namespace   = "AWS/Events"
      metric      = "FailedInvocations"
      dimensions  = { EventBusName = var.event_bus_name, RuleName = aws_cloudwatch_event_rule.order_completed.name }
      statistic   = "Sum"
      threshold   = 1
      minutes     = 1
    }
  }
}

resource "aws_cloudwatch_metric_alarm" "this" {
  for_each = local.alarms

  alarm_name          = "${local.name}-${each.key}"
  alarm_description   = each.value.description
  namespace           = each.value.namespace
  metric_name         = each.value.metric
  dimensions          = each.value.dimensions
  statistic           = each.value.statistic
  comparison_operator = "GreaterThanOrEqualToThreshold"
  threshold           = each.value.threshold
  period              = 60
  evaluation_periods  = each.value.minutes
  treat_missing_data  = "notBreaching"
  alarm_actions       = [var.alarm_topic_arn]
}
