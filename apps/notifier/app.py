"""Sends one e-mail for every finished order: EventBridge -> SQS -> this function -> SES."""

import json
import os

import boto3
from aws_lambda_powertools import Logger, Metrics
from aws_lambda_powertools.metrics import MetricUnit
from aws_lambda_powertools.utilities.batch import (
    BatchProcessor,
    EventType,
    process_partial_response,
)
from aws_lambda_powertools.utilities.idempotency import (
    DynamoDBPersistenceLayer,
    IdempotencyConfig,
    idempotent_function,
)
from botocore.config import Config

# Longer than one wait in both dead-letter queues, 14 days each. A redrive starts the 14 days
# again, so an event redriven after this time sends a second e-mail (ADR 0040).
REMEMBER_SECONDS = 30 * 24 * 60 * 60

logger = Logger(service="notifier")
metrics = Metrics(namespace="k8s-platform", service="notifier")
processor = BatchProcessor(event_type=EventType.SQS)
store = DynamoDBPersistenceLayer(table_name=os.environ["IDEMPOTENCY_TABLE"])
idempotency = IdempotencyConfig(
    # Not the ID of the event: a repeated PutEvents gets a new one.
    event_key_jmespath="order_id",
    raise_on_no_idempotency_key=True,
    expires_after_seconds=REMEMBER_SECONDS,
)
# SQS repeats a failed message. A retry inside the client could send the e-mail twice.
ses = boto3.client(
    "sesv2",
    config=Config(connect_timeout=3, read_timeout=5, retries={"total_max_attempts": 1}),
)


@idempotent_function(
    data_keyword_argument="order", persistence_store=store, config=idempotency
)
def send_email(order):
    text = f"Your order {order['order_id']} is done.\n\nItem: {order['item']}\n"
    response = ses.send_email(
        FromEmailAddress=os.environ["SENDER"],
        Destination={"ToAddresses": [os.environ["RECIPIENT"]]},
        Content={
            "Simple": {
                "Subject": {"Data": f"Order {order['order_id']} is done"},
                "Body": {"Text": {"Data": text}},
            }
        },
    )
    metrics.add_metric(name="EmailsSent", unit=MetricUnit.Count, value=1)
    logger.info("e-mail sent", order_id=order["order_id"])
    return response["MessageId"]


def parse_order(body):
    """Rejects a wrong event before its order_id is stored and blocks the right one."""
    event = json.loads(body)
    if (event.get("source"), event.get("detail-type")) != ("orders", "OrderCompleted"):
        raise ValueError("not an OrderCompleted event of orders")
    order = event.get("detail")
    if (
        not isinstance(order, dict)
        or type(order.get("order_id")) is not int
        or order["order_id"] <= 0
        or not isinstance(order.get("item"), str)
        or not order["item"]
    ):
        raise ValueError("wrong detail of an OrderCompleted event")
    return order


def handle_record(record):
    order = parse_order(record.body)
    message_id = send_email(order=order)
    logger.info("event handled", order_id=order["order_id"], ses_message_id=message_id)


@logger.inject_lambda_context
@metrics.log_metrics
def handler(event, context):
    idempotency.register_lambda_context(context)
    return process_partial_response(
        event=event, record_handler=handle_record, processor=processor, context=context
    )
