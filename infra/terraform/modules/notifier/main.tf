data "aws_caller_identity" "current" {}

data "aws_region" "current" {}

locals {
  name = "${var.name}-notifier"

  timeout_seconds = 30

  ses_identity_prefix = "arn:aws:ses:${data.aws_region.current.region}:${data.aws_caller_identity.current.account_id}:identity"
}

resource "aws_cloudwatch_log_group" "this" {
  #checkov:skip=CKV_AWS_158:The log has order IDs and no customer data; CloudWatch encrypts it with its own key.
  #checkov:skip=CKV_AWS_338:Kept for a few days on purpose, like the other logs of this stack.

  name              = "/aws/lambda/${local.name}"
  retention_in_days = 7
}

resource "aws_dynamodb_table" "idempotency" {
  #checkov:skip=CKV_AWS_119:Holds order IDs and SES message IDs for 30 days; the key owned by AWS is enough.
  #checkov:skip=CKV_AWS_28:A restored table would not know the e-mails sent since the backup.

  name         = "${local.name}-idempotency"
  billing_mode = "PAY_PER_REQUEST"
  hash_key     = "id"

  attribute {
    name = "id"
    type = "S"
  }

  ttl {
    attribute_name = "expiration"
    enabled        = true
  }
}

resource "aws_lambda_function" "this" {
  #checkov:skip=CKV_AWS_50:One short function; its logs and metrics are enough, and traces are billed.
  #checkov:skip=CKV_AWS_115:The event source mapping limits the concurrency; reserving would take from the small limit of a new account.
  #checkov:skip=CKV_AWS_116:SQS calls the function, so failed messages go to the dead-letter queue of SQS.
  #checkov:skip=CKV_AWS_117:Talks only to public AWS APIs; in a VPC it would need NAT or endpoints.
  #checkov:skip=CKV_AWS_173:The variables hold no secrets.
  #checkov:skip=CKV_AWS_272:Code signing does not work with container images.

  function_name = local.name
  description   = "Sends an e-mail for every finished order."
  role          = aws_iam_role.this.arn

  package_type  = "Image"
  image_uri     = "${data.aws_caller_identity.current.account_id}.dkr.ecr.${data.aws_region.current.region}.amazonaws.com/notifier:${var.image_tag}"
  architectures = ["arm64"]
  memory_size   = 512
  timeout       = local.timeout_seconds

  environment {
    variables = {
      IDEMPOTENCY_TABLE = aws_dynamodb_table.idempotency.name
      SENDER            = var.sender
      RECIPIENT         = var.recipient
    }
  }

  logging_config {
    log_format = "Text"
    log_group  = aws_cloudwatch_log_group.this.name
  }

  depends_on = [aws_iam_role_policy.this]
}

resource "aws_lambda_event_source_mapping" "queue" {
  event_source_arn        = aws_sqs_queue.this.arn
  function_name           = aws_lambda_function.this.arn
  batch_size              = 3
  function_response_types = ["ReportBatchItemFailures"]

  scaling_config {
    maximum_concurrency = 2
  }
}
