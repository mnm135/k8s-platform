resource "aws_budgets_budget" "monthly" {
  name         = "My Monthly Cost Budget"
  budget_type  = "COST"
  limit_amount = format("%.1f", var.monthly_budget_usd)
  limit_unit   = "USD"
  time_unit    = "MONTHLY"

  billing_view_arn = "arn:aws:billing::${var.account_id}:billingview/primary"
  metrics          = ["UnblendedCost"]

  filter_expression {
    not {
      dimensions {
        key    = "RECORD_TYPE"
        values = ["Credit", "Refund"]
      }
    }
  }

  dynamic "notification" {
    for_each = {
      actual_85      = { type = "ACTUAL", threshold = 85 }
      actual_100     = { type = "ACTUAL", threshold = 100 }
      forecasted_100 = { type = "FORECASTED", threshold = 100 }
      actual_250     = { type = "ACTUAL", threshold = 250 }
    }

    content {
      comparison_operator        = "GREATER_THAN"
      notification_type          = notification.value.type
      threshold                  = notification.value.threshold
      threshold_type             = "PERCENTAGE"
      subscriber_email_addresses = var.budget_alert_emails
    }
  }
}

resource "aws_ce_cost_allocation_tag" "this" {
  provider = aws.us_east_1
  for_each = toset(["project", "owner", "stack"])

  tag_key = each.key
  status  = "Active"
}
