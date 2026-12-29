resource "aws_cloudwatch_event_rule" "order_completed" {
  name           = "${local.name}-order-completed"
  description    = "Finished orders, for the notifier."
  event_bus_name = var.event_bus_name
  state          = var.send_emails ? "ENABLED" : "DISABLED"

  event_pattern = jsonencode({
    source      = ["orders"]
    detail-type = ["OrderCompleted"]
  })
}

resource "aws_cloudwatch_event_target" "queue" {
  rule           = aws_cloudwatch_event_rule.order_completed.name
  event_bus_name = var.event_bus_name
  target_id      = "notifier-queue"
  arn            = aws_sqs_queue.this.arn

  dead_letter_config {
    arn = aws_sqs_queue.dead_letter.arn
  }

  depends_on = [aws_sqs_queue_policy.events, aws_lambda_event_source_mapping.queue]
}
