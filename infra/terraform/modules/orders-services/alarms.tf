locals {
  alarms = {
    dead-letter-queue = {
      description = "An order was not processed after 10 attempts and waits in the dead-letter queue. Find the cause in the worker log, then redrive the queue."
      namespace   = "AWS/SQS"
      metric      = "ApproximateNumberOfMessagesVisible"
      dimensions  = { QueueName = aws_sqs_queue.dead_letter.name }
      statistic   = "Maximum"
      comparison  = "GreaterThanOrEqualToThreshold"
      threshold   = 1
      minutes     = 1
      missing     = "notBreaching"
    }
    queue-age = {
      description = "An order has waited in the queue for over 5 minutes. Check that KEDA starts the workers and that they have a node."
      namespace   = "AWS/SQS"
      metric      = "ApproximateAgeOfOldestMessage"
      dimensions  = { QueueName = aws_sqs_queue.orders.name }
      statistic   = "Maximum"
      comparison  = "GreaterThanOrEqualToThreshold"
      threshold   = 300
      minutes     = 3
      missing     = "notBreaching"
    }
    database-cpu = {
      description = "The database has used over 80% of its CPU for 15 minutes. Look for slow queries or too many connections."
      namespace   = "AWS/RDS"
      metric      = "CPUUtilization"
      dimensions  = { DBInstanceIdentifier = aws_db_instance.this.identifier }
      statistic   = "Average"
      comparison  = "GreaterThanOrEqualToThreshold"
      threshold   = 80
      minutes     = 15
      missing     = "missing"
    }
    database-storage = {
      description = "Less than 20% of the database storage is free. A full disk stops the database: raise allocated_storage."
      namespace   = "AWS/RDS"
      metric      = "FreeStorageSpace"
      dimensions  = { DBInstanceIdentifier = aws_db_instance.this.identifier }
      statistic   = "Minimum"
      comparison  = "LessThanThreshold"
      threshold   = var.allocated_storage * pow(1024, 3) * 0.2
      minutes     = 5
      missing     = "missing"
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
  comparison_operator = each.value.comparison
  threshold           = each.value.threshold
  period              = 60
  evaluation_periods  = each.value.minutes
  treat_missing_data  = each.value.missing
  alarm_actions       = [var.alarm_topic_arn]
}
