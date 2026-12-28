locals {
  alb_errors = {
    app = {
      metric      = "HTTPCode_Target_5XX_Count"
      description = "The API returned 5 or more 5xx responses in 5 minutes. Look at the log of orders-api."
    }
    load-balancer = {
      metric      = "HTTPCode_ELB_5XX_Count"
      description = "The load balancer itself returned 5 or more 5xx responses in 5 minutes. Usually no pod of the API is ready."
    }
  }
}

resource "aws_cloudwatch_metric_alarm" "alb_5xx" {
  for_each = local.alb_errors

  alarm_name          = "${var.name}-alb-5xx-${each.key}"
  alarm_description   = each.value.description
  namespace           = "AWS/ApplicationELB"
  metric_name         = each.value.metric
  dimensions          = { LoadBalancer = var.load_balancer.arn_suffix }
  statistic           = "Sum"
  comparison_operator = "GreaterThanOrEqualToThreshold"
  threshold           = 5
  period              = 300
  evaluation_periods  = 1
  treat_missing_data  = "notBreaching"
  alarm_actions       = [var.alarm_topic_arn]
}
