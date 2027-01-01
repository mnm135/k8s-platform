locals {
  master_secret_arn = one(aws_db_instance.this.master_user_secret).secret_arn

  pod_roles = {
    api = {
      namespace       = var.namespace
      service_account = "orders-api"
      statements = [{
        Effect   = "Allow"
        Action   = ["sqs:GetQueueUrl", "sqs:SendMessage"]
        Resource = [aws_sqs_queue.orders.arn]
      }]
    }
    worker = {
      namespace       = var.namespace
      service_account = "orders-worker"
      statements = [{
        Effect   = "Allow"
        Action   = ["sqs:ChangeMessageVisibility", "sqs:DeleteMessage", "sqs:GetQueueUrl", "sqs:ReceiveMessage"]
        Resource = [aws_sqs_queue.orders.arn]
      }]
    }
    keda = {
      namespace       = "keda"
      service_account = "keda-operator"
      statements = [{
        Effect   = "Allow"
        Action   = ["sqs:GetQueueAttributes"]
        Resource = [aws_sqs_queue.orders.arn]
      }]
    }
    external-secrets = {
      namespace       = "external-secrets"
      service_account = "external-secrets"
      statements = [
        {
          Sid      = "ReadDatabaseSecrets"
          Effect   = "Allow"
          Action   = ["secretsmanager:DescribeSecret", "secretsmanager:GetSecretValue"]
          Resource = concat([local.master_secret_arn], values(aws_secretsmanager_secret.database)[*].arn)
        },
        {
          Sid       = "DecryptThroughSecretsManager"
          Effect    = "Allow"
          Action    = ["kms:Decrypt"]
          Resource  = [local.kms_key_arn]
          Condition = { StringEquals = { "kms:ViaService" = "secretsmanager.${data.aws_region.current.region}.amazonaws.com" } }
        },
      ]
    }
  }
}

data "aws_iam_policy_document" "pod_identity" {
  statement {
    actions = ["sts:AssumeRole", "sts:TagSession"]

    principals {
      type        = "Service"
      identifiers = ["pods.eks.amazonaws.com"]
    }

    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [data.aws_caller_identity.current.account_id]
    }
  }
}

resource "aws_iam_role" "pod" {
  for_each = local.pod_roles

  name               = "${local.name}-${each.key}"
  description        = "${each.value.namespace}/${each.value.service_account} in ${var.name}, assumed through Pod Identity."
  assume_role_policy = data.aws_iam_policy_document.pod_identity.json
}

resource "aws_iam_role_policy" "pod" {
  for_each = local.pod_roles

  name = "orders"
  role = aws_iam_role.pod[each.key].id
  policy = jsonencode({
    Version   = "2012-10-17"
    Statement = each.value.statements
  })
}

resource "aws_eks_pod_identity_association" "pod" {
  for_each = local.pod_roles

  cluster_name    = var.name
  namespace       = each.value.namespace
  service_account = each.value.service_account
  role_arn        = aws_iam_role.pod[each.key].arn

  depends_on = [aws_iam_role_policy.pod]
}
