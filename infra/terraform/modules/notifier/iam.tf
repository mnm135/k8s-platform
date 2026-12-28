data "aws_iam_policy_document" "trust" {
  statement {
    actions = ["sts:AssumeRole"]

    principals {
      type        = "Service"
      identifiers = ["lambda.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "this" {
  name               = local.name
  description        = "Execution role of the Lambda function ${local.name}."
  assume_role_policy = data.aws_iam_policy_document.trust.json
}

resource "aws_iam_role_policy" "this" {
  name = "notifier"
  role = aws_iam_role.this.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid      = "ReceiveEvents"
        Effect   = "Allow"
        Action   = ["sqs:DeleteMessage", "sqs:GetQueueAttributes", "sqs:ReceiveMessage"]
        Resource = [aws_sqs_queue.this.arn]
      },
      {
        Sid      = "RememberOrders"
        Effect   = "Allow"
        Action   = ["dynamodb:DeleteItem", "dynamodb:GetItem", "dynamodb:PutItem", "dynamodb:UpdateItem"]
        Resource = [aws_dynamodb_table.idempotency.arn]
      },
      {
        # In the sandbox SES checks the identity of the recipient too.
        Sid       = "SendAsOneSender"
        Effect    = "Allow"
        Action    = ["ses:SendEmail"]
        Resource  = ["${local.ses_identity_prefix}/${split("@", var.sender)[1]}", "${local.ses_identity_prefix}/${var.recipient}"]
        Condition = { StringEquals = { "ses:FromAddress" = var.sender } }
      },
      {
        # Without logs:CreateLogGroup a late log cannot bring back a deleted group.
        Sid      = "WriteLogs"
        Effect   = "Allow"
        Action   = ["logs:CreateLogStream", "logs:PutLogEvents"]
        Resource = ["${aws_cloudwatch_log_group.this.arn}:*"]
      },
    ]
  })
}
