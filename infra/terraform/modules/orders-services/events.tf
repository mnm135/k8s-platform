resource "aws_cloudwatch_event_bus" "orders" {
  name        = local.name
  description = "Events of the orders app."
}

# Last on create and first on destroy: a bus without a route accepts events and drops them (ADR 0042).
resource "aws_iam_role_policy" "publish_events" {
  name = "publish-events"
  role = aws_iam_role.pod["worker"].id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect   = "Allow"
      Action   = ["events:PutEvents"]
      Resource = [aws_cloudwatch_event_bus.orders.arn]
    }]
  })

  depends_on = [var.ready_event_target_ids]
}
