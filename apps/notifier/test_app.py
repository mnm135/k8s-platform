import json
from types import SimpleNamespace
from unittest.mock import Mock

import boto3
import pytest
from aws_lambda_powertools.utilities.batch.exceptions import BatchProcessingError
from aws_lambda_powertools.utilities.idempotency.exceptions import (
    IdempotencyAlreadyInProgressError,
)
from moto import mock_aws

TABLE = "idempotency"


@pytest.fixture
def app(monkeypatch):
    for name, value in {
        "AWS_ACCESS_KEY_ID": "test",
        "AWS_SECRET_ACCESS_KEY": "test",
        "AWS_DEFAULT_REGION": "eu-north-1",
        "IDEMPOTENCY_TABLE": TABLE,
        "SENDER": "orders@example.com",
        "RECIPIENT": "customer@example.com",
    }.items():
        monkeypatch.setenv(name, value)
    with mock_aws():
        boto3.client("dynamodb").create_table(
            TableName=TABLE,
            KeySchema=[{"AttributeName": "id", "KeyType": "HASH"}],
            AttributeDefinitions=[{"AttributeName": "id", "AttributeType": "S"}],
            BillingMode="PAY_PER_REQUEST",
        )
        import app

        send = Mock(return_value={"MessageId": "ses-1"})
        monkeypatch.setattr(app.ses, "send_email", send)
        yield app


def record(message_id, detail, **envelope):
    event = {
        "id": "event-1",
        "source": "orders",
        "detail-type": "OrderCompleted",
        "detail": detail,
    }
    return {
        "messageId": message_id,
        "eventSource": "aws:sqs",
        "body": json.dumps(event | envelope),
    }


def order(order_id):
    return {
        "order_id": order_id,
        "item": "tea",
        "completed_at": "2026-12-28T10:00:00Z",
    }


def invoke(app, *records):
    context = SimpleNamespace(
        function_name="notifier",
        memory_limit_in_mb=256,
        invoked_function_arn="arn:aws:lambda:eu-north-1:111122223333:function:notifier",
        aws_request_id="request-1",
        get_remaining_time_in_millis=lambda: 30_000,
    )
    return app.handler({"Records": list(records)}, context)


def failed(result):
    return [f["itemIdentifier"] for f in result["batchItemFailures"]]


def test_sends_one_email(app):
    assert failed(invoke(app, record("m1", order(7)))) == []

    app.ses.send_email.assert_called_once()
    sent = app.ses.send_email.call_args.kwargs
    assert sent["FromEmailAddress"] == "orders@example.com"
    assert sent["Destination"] == {"ToAddresses": ["customer@example.com"]}
    assert sent["Content"]["Simple"]["Subject"]["Data"] == "Order 7 is done"
    assert "Item: tea" in sent["Content"]["Simple"]["Body"]["Text"]["Data"]


def test_repeated_event_sends_no_second_email(app):
    invoke(app, record("m1", order(7), id="event-1"))
    # The worker sent the event again, so EventBridge gave it a new ID.
    assert failed(invoke(app, record("m2", order(7), id="event-2"))) == []
    assert app.ses.send_email.call_count == 1


def test_different_orders_get_their_own_emails(app):
    invoke(app, record("m1", order(7)), record("m2", order(8)))
    assert app.ses.send_email.call_count == 2


def test_failed_email_is_sent_by_the_retry(app):
    app.ses.send_email.side_effect = [RuntimeError("SES is down"), {"MessageId": "1"}]
    with pytest.raises(BatchProcessingError):
        invoke(app, record("m1", order(7)))
    assert failed(invoke(app, record("m1", order(7)))) == []
    assert app.ses.send_email.call_count == 2


def test_bad_event_does_not_stop_the_others(app):
    result = invoke(
        app,
        record("no-order-id", {"item": "tea"}),
        record("good", order(7)),
        {"messageId": "not-json", "eventSource": "aws:sqs", "body": "{"},
    )
    assert failed(result) == ["no-order-id", "not-json"]
    assert app.ses.send_email.call_count == 1


@pytest.mark.parametrize(
    "wrong",
    [
        record("m1", order(7), source="payments"),
        record("m1", order(7), **{"detail-type": "OrderCancelled"}),
        record("m1", order("7")),
        record("m1", order(True)),
        record("m1", order(0)),
        record("m1", order(7) | {"item": None}),
        record("m1", order(7) | {"item": ""}),
        record("m1", None),
    ],
)
def test_wrong_event_does_not_block_the_right_one(app, wrong):
    with pytest.raises(BatchProcessingError):
        invoke(app, wrong)
    app.ses.send_email.assert_not_called()

    assert failed(invoke(app, record("m2", order(7)))) == []
    app.ses.send_email.assert_called_once()


def test_order_in_progress_elsewhere_is_not_sent_twice(app):
    def second_delivery(**_):
        with pytest.raises(IdempotencyAlreadyInProgressError):
            app.send_email(order=order(7))
        return {"MessageId": "1"}

    app.ses.send_email.side_effect = second_delivery
    assert failed(invoke(app, record("m1", order(7)))) == []
    assert app.ses.send_email.call_count == 1
