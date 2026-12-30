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

  mock_resource "aws_kms_key" {
    defaults = { arn = "arn:aws:kms:eu-north-1:111122223333:key/11111111-2222-3333-4444-555555555555" }
  }

  mock_resource "aws_iam_role" {
    defaults = { arn = "arn:aws:iam::111122223333:role/mock" }
  }

  mock_resource "aws_db_instance" {
    defaults = {
      address = "k8s-platform-test-orders.mock.eu-north-1.rds.amazonaws.com"
      master_user_secret = [{
        secret_arn = "arn:aws:secretsmanager:eu-north-1:111122223333:secret:rds!db-11111111-2222-3333-4444-555555555555-AbC123"
      }]
    }
  }
}

override_resource {
  target = aws_sqs_queue.orders
  values = { arn = "arn:aws:sqs:eu-north-1:111122223333:k8s-platform-test-orders" }
}

override_resource {
  target = aws_sqs_queue.dead_letter
  values = { arn = "arn:aws:sqs:eu-north-1:111122223333:k8s-platform-test-orders-dlq" }
}

override_resource {
  target = aws_cloudwatch_event_bus.orders
  values = { arn = "arn:aws:events:eu-north-1:111122223333:event-bus/k8s-platform-test-orders" }
}

override_resource {
  target = aws_secretsmanager_secret.database["migrator"]
  values = { arn = "arn:aws:secretsmanager:eu-north-1:111122223333:secret:k8s-platform-test/orders/migrator-AbC123" }
}

override_resource {
  target = aws_secretsmanager_secret.database["app"]
  values = { arn = "arn:aws:secretsmanager:eu-north-1:111122223333:secret:k8s-platform-test/orders/app-AbC123" }
}

variables {
  name                     = "k8s-platform-test"
  namespace                = "orders-test"
  vpc_id                   = "vpc-0123456789abcdef0"
  database_subnet_ids      = ["subnet-0123456789abcdef0", "subnet-0123456789abcdef1"]
  client_security_group_id = "sg-0123456789abcdef0"
  engine_version           = "18.7"
  multi_az                 = false
  backup_retention_days    = 1
  deletion_protection      = false
  retain_backups           = false
  apply_immediately        = true
  ready_event_target_ids   = []
  alarm_topic_arn          = "arn:aws:sns:eu-north-1:111122223333:k8s-platform-test-alerts"
}

run "uses_the_names_the_chart_expects" {
  assert {
    condition = (
      output.queue_name == "k8s-platform-test-orders" &&
      output.event_bus_name == "k8s-platform-test-orders" &&
      aws_db_instance.this.db_name == "orders"
    )
    error_message = "values-eks.yaml refers to the queue, the event bus and the database by these names."
  }

  assert {
    condition = { for key, secret in aws_secretsmanager_secret.database : key => secret.name } == {
      migrator = "k8s-platform-test/orders/migrator"
      app      = "k8s-platform-test/orders/app"
    }
    error_message = "values-eks.yaml refers to the secrets by these names."
  }

  assert {
    condition     = output.database_master_secret_name == "rds!db-11111111-2222-3333-4444-555555555555"
    error_message = "The name of the master secret is its ARN without the random suffix."
  }
}

run "protects_access_to_the_database" {
  assert {
    condition = (
      aws_db_instance.this.kms_key_id == aws_kms_key.this[0].arn &&
      aws_db_instance.this.master_user_secret_kms_key_id == aws_kms_key.this[0].arn
    )
    error_message = "The storage and the master secret must be encrypted with the key of the module."
  }

  assert {
    condition = (
      aws_vpc_security_group_ingress_rule.database.referenced_security_group_id == var.client_security_group_id &&
      aws_vpc_security_group_ingress_rule.database.cidr_ipv4 == null &&
      aws_vpc_security_group_ingress_rule.database.from_port == 5432 &&
      aws_vpc_security_group_ingress_rule.database.to_port == 5432
    )
    error_message = "Only the nodes and pods may connect, and only to PostgreSQL."
  }

  assert {
    condition = { for p in aws_db_parameter_group.this.parameter : p.name => p.value } == {
      "rds.force_ssl"           = "1"
      "log_statement"           = "none"
      "log_min_error_statement" = "panic"
    }
    error_message = "The server must refuse connections without TLS and must not log ALTER ROLE, also when it fails."
  }
}

run "moves_failed_messages_to_the_dead_letter_queue" {
  assert {
    condition = jsondecode(aws_sqs_queue.orders.redrive_policy) == {
      deadLetterTargetArn = aws_sqs_queue.dead_letter.arn
      maxReceiveCount     = 10
    }
    error_message = "The backoff of the worker assumes 10 deliveries (ADR 0033)."
  }

  assert {
    condition = (
      aws_sqs_queue.orders.message_retention_seconds == 4 * 24 * 60 * 60 &&
      aws_sqs_queue.dead_letter.message_retention_seconds == 14 * 24 * 60 * 60
    )
    error_message = "The dead-letter queue must keep messages longer: their age counts from the first send."
  }
}

run "gives_each_pod_only_its_own_calls" {
  assert {
    condition = { for key, a in aws_eks_pod_identity_association.pod : key => "${a.namespace}/${a.service_account}" } == {
      api              = "orders-test/orders-api"
      worker           = "orders-test/orders-worker"
      keda             = "keda/keda-operator"
      external-secrets = "external-secrets/external-secrets"
    }
    error_message = "The associations must match the ServiceAccounts of the charts."
  }

  assert {
    condition = jsonencode({
      for key in ["api", "worker", "keda"] : key => [
        for s in jsondecode(aws_iam_role_policy.pod[key].policy).Statement : {
          actions   = sort(s.Action)
          resources = s.Resource
        }
      ]
      }) == jsonencode({
      api = [{
        actions   = ["sqs:GetQueueUrl", "sqs:SendMessage"]
        resources = [aws_sqs_queue.orders.arn]
      }]
      worker = [{
        actions   = ["sqs:ChangeMessageVisibility", "sqs:DeleteMessage", "sqs:GetQueueUrl", "sqs:ReceiveMessage"]
        resources = [aws_sqs_queue.orders.arn]
      }]
      keda = [{
        actions   = ["sqs:GetQueueAttributes"]
        resources = [aws_sqs_queue.orders.arn]
      }]
    })
    error_message = "The API only sends, the worker only receives, KEDA only reads the length; all on the main queue."
  }

  assert {
    condition = jsondecode(aws_iam_role_policy.publish_events.policy).Statement == [{
      Effect   = "Allow"
      Action   = ["events:PutEvents"]
      Resource = ["arn:aws:events:eu-north-1:111122223333:event-bus/k8s-platform-test-orders"]
    }]
    error_message = "The worker may publish to this bus only: a wider right hides a missing bus, and its events are lost (ADR 0039)."
  }

  assert {
    condition = toset(jsondecode(aws_iam_role_policy.pod["external-secrets"].policy).Statement[0].Resource) == toset([
      "arn:aws:secretsmanager:eu-north-1:111122223333:secret:rds!db-11111111-2222-3333-4444-555555555555-AbC123",
      "arn:aws:secretsmanager:eu-north-1:111122223333:secret:k8s-platform-test/orders/migrator-AbC123",
      "arn:aws:secretsmanager:eu-north-1:111122223333:secret:k8s-platform-test/orders/app-AbC123",
    ])
    error_message = "External Secrets may read these three secrets only."
  }

  assert {
    condition = jsondecode(aws_iam_role_policy.pod["external-secrets"].policy).Statement[1] == {
      Effect    = "Allow"
      Action    = ["kms:Decrypt"]
      Resource  = [aws_kms_key.this[0].arn]
      Condition = { StringEquals = { "kms:ViaService" = "secretsmanager.eu-north-1.amazonaws.com" } }
    }
    error_message = "External Secrets may use the key only through Secrets Manager."
  }
}

run "leaves_nothing_behind_when_the_data_is_disposable" {
  assert {
    condition = (
      !aws_db_instance.this.deletion_protection &&
      aws_db_instance.this.skip_final_snapshot &&
      aws_db_instance.this.delete_automated_backups
    )
    error_message = "make aws-destroy must not stop at the database or leave backups."
  }

  assert {
    condition     = alltrue([for secret in aws_secretsmanager_secret.database : secret.recovery_window_in_days == 0])
    error_message = "A secret in its recovery window would block the next make aws-up."
  }
}

run "protects_the_data" {
  variables {
    multi_az              = true
    backup_retention_days = 7
    deletion_protection   = true
    retain_backups        = true
    apply_immediately     = false
    kms_key_arn           = "arn:aws:kms:eu-north-1:111122223333:key/from-base"
  }

  assert {
    condition = (
      aws_db_instance.this.multi_az &&
      aws_db_instance.this.deletion_protection &&
      !aws_db_instance.this.apply_immediately
    )
    error_message = "Every protection must be on."
  }

  assert {
    condition = (
      length(aws_kms_key.this) == 0 &&
      aws_db_instance.this.kms_key_id == var.kms_key_arn &&
      alltrue([for secret in aws_secretsmanager_secret.database : secret.kms_key_id == var.kms_key_arn])
    )
    error_message = "The key of a protected database must not belong to this stack."
  }
}

run "keeps_backups_after_deletion_protection_is_turned_off" {
  variables {
    multi_az              = true
    backup_retention_days = 7
    deletion_protection   = false
    retain_backups        = true
    apply_immediately     = false
    kms_key_arn           = "arn:aws:kms:eu-north-1:111122223333:key/from-base"
  }

  assert {
    condition = (
      !aws_db_instance.this.deletion_protection &&
      !aws_db_instance.this.skip_final_snapshot &&
      startswith(aws_db_instance.this.final_snapshot_identifier, "k8s-platform-test-orders-final-") &&
      !aws_db_instance.this.delete_automated_backups
    )
    error_message = "The step before a destroy must not give up the final snapshot or the backups."
  }
}

run "rejects_kept_backups_with_a_key_that_is_deleted" {
  command = plan

  variables {
    retain_backups = true
  }

  expect_failures = [var.kms_key_arn]
}

run "rejects_a_single_subnet" {
  command = plan

  variables {
    database_subnet_ids = ["subnet-0123456789abcdef0"]
  }

  expect_failures = [var.database_subnet_ids]
}

run "rejects_a_major_version_only" {
  command = plan

  variables {
    engine_version = "18"
  }

  expect_failures = [var.engine_version]
}

run "sends_every_alarm_to_the_topic" {
  assert {
    condition = alltrue([
      for a in aws_cloudwatch_metric_alarm.this :
      a.alarm_actions == toset([var.alarm_topic_arn]) && startswith(a.alarm_name, "k8s-platform-test-")
    ])
    error_message = "The topic accepts only alarms with the prefix of the environment."
  }
}

run "alarms_fire_in_the_right_direction_and_time" {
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
        dimensions = tomap({ QueueName = "k8s-platform-test-orders-dlq" })
        statistic  = "Maximum"
        comparison = "GreaterThanOrEqualToThreshold"
        threshold  = 1
        period     = 60
        periods    = 1
        missing    = "notBreaching"
      }
      queue-age = {
        metric     = "AWS/SQS ApproximateAgeOfOldestMessage"
        dimensions = tomap({ QueueName = "k8s-platform-test-orders" })
        statistic  = "Maximum"
        comparison = "GreaterThanOrEqualToThreshold"
        threshold  = 300
        period     = 60
        periods    = 3
        missing    = "notBreaching"
      }
      database-cpu = {
        metric     = "AWS/RDS CPUUtilization"
        dimensions = tomap({ DBInstanceIdentifier = "k8s-platform-test-orders" })
        statistic  = "Average"
        comparison = "GreaterThanOrEqualToThreshold"
        threshold  = 80
        period     = 60
        periods    = 15
        missing    = "missing"
      }
      database-storage = {
        metric     = "AWS/RDS FreeStorageSpace"
        dimensions = tomap({ DBInstanceIdentifier = "k8s-platform-test-orders" })
        statistic  = "Minimum"
        comparison = "LessThanThreshold"
        threshold  = 0.2 * 20 * pow(1024, 3)
        period     = 60
        periods    = 5
        missing    = "missing"
      }
    }
    error_message = "The alarms must match ADR 0038. Storage is in bytes: less than 20% of 20 GiB."
  }
}

run "storage_alarm_follows_the_size_of_the_volume" {
  variables {
    allocated_storage = 100
  }

  assert {
    condition     = aws_cloudwatch_metric_alarm.this["database-storage"].threshold == 20 * pow(1024, 3)
    error_message = "The alarm must fire below 20% of the volume: 20 GiB of 100 GiB."
  }
}
