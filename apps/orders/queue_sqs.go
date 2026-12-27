package main

import (
	"context"
	"errors"
	"log/slog"
	"strconv"
	"sync/atomic"
	"time"

	"github.com/aws/aws-sdk-go-v2/aws"
	"github.com/aws/aws-sdk-go-v2/config"
	"github.com/aws/aws-sdk-go-v2/service/sqs"
	"github.com/aws/aws-sdk-go-v2/service/sqs/types"
)

const (
	sqsWait       = 20 * time.Second
	sqsVisibility = 30 * time.Second
	sqsCallTime   = 5 * time.Second
	sqsRetry      = time.Second
)

// sqsAPI is the part of the SQS client the driver uses.
type sqsAPI interface {
	GetQueueUrl(context.Context, *sqs.GetQueueUrlInput, ...func(*sqs.Options)) (*sqs.GetQueueUrlOutput, error)
	SendMessage(context.Context, *sqs.SendMessageInput, ...func(*sqs.Options)) (*sqs.SendMessageOutput, error)
	ReceiveMessage(context.Context, *sqs.ReceiveMessageInput, ...func(*sqs.Options)) (*sqs.ReceiveMessageOutput, error)
	DeleteMessage(context.Context, *sqs.DeleteMessageInput, ...func(*sqs.Options)) (*sqs.DeleteMessageOutput, error)
	ChangeMessageVisibility(context.Context, *sqs.ChangeMessageVisibilityInput, ...func(*sqs.Options)) (*sqs.ChangeMessageVisibilityOutput, error)
}

// sqsQueue uses a queue made by Terraform. Its redrive policy moves a message to the
// dead-letter queue after too many deliveries.
type sqsQueue struct {
	api       sqsAPI
	name      string
	url       atomic.Pointer[string]
	connected atomic.Bool
}

func newSQSQueue(ctx context.Context, name string) (*sqsQueue, error) {
	if name == "" {
		return nil, errors.New("SQS_QUEUE is not set")
	}
	cfg, err := config.LoadDefaultConfig(ctx)
	if err != nil {
		return nil, err
	}
	return &sqsQueue{api: sqs.NewFromConfig(cfg), name: name}, nil
}

// Setup only looks the queue up by name, so the address with the account ID is not configuration.
func (q *sqsQueue) Setup(ctx context.Context) error {
	ctx, cancel := context.WithTimeout(ctx, sqsCallTime)
	defer cancel()
	out, err := q.api.GetQueueUrl(ctx, &sqs.GetQueueUrlInput{QueueName: &q.name})
	if err != nil {
		return err
	}
	q.url.Store(out.QueueUrl)
	q.connected.Store(true)
	return nil
}

// Connected reports whether the last call for messages succeeded.
func (q *sqsQueue) Connected() bool { return q.connected.Load() }

func (q *sqsQueue) Publish(ctx context.Context, orderID int64) error {
	_, err := q.api.SendMessage(ctx, &sqs.SendMessageInput{
		QueueUrl: q.url.Load(), MessageBody: aws.String(strconv.FormatInt(orderID, 10)),
	})
	return err
}

func (q *sqsQueue) Consume(ctx context.Context, h handler) (subscription, error) {
	if q.url.Load() == nil {
		return nil, errors.New("sqs: Consume before Setup")
	}
	// A message in progress is finished after SIGTERM; only the wait for the next one is cancelled.
	ctx = context.WithoutCancel(ctx)
	poll, cancel := context.WithCancel(ctx)
	s := sqsSubscription{cancel: cancel, done: make(chan struct{})}
	go func() {
		defer close(s.done)
		for poll.Err() == nil {
			msgs, err := q.receive(poll)
			if poll.Err() != nil && err != nil {
				return
			}
			if err != nil {
				if q.connected.Swap(false) {
					slog.Warn("sqs receive failed, trying again", "err", err)
				}
				select {
				case <-poll.Done():
				case <-time.After(sqsRetry):
				}
				continue
			}
			if !q.connected.Swap(true) {
				slog.Info("sqs receive works again")
			}
			for _, m := range msgs {
				q.handle(ctx, m, h)
			}
		}
	}()
	return s, nil
}

// receive takes one message at a time: its visibility timeout starts now, so a message
// waiting behind a slow one would time out and be processed twice.
func (q *sqsQueue) receive(ctx context.Context) ([]types.Message, error) {
	ctx, cancel := context.WithTimeout(ctx, sqsWait+sqsCallTime)
	defer cancel()
	out, err := q.api.ReceiveMessage(ctx, &sqs.ReceiveMessageInput{
		QueueUrl: q.url.Load(), MaxNumberOfMessages: 1,
		WaitTimeSeconds: seconds(sqsWait), VisibilityTimeout: seconds(sqsVisibility),
		MessageSystemAttributeNames: []types.MessageSystemAttributeName{
			types.MessageSystemAttributeNameApproximateReceiveCount,
		},
	})
	if err != nil {
		return nil, err
	}
	return out.Messages, nil
}

func (q *sqsQueue) handle(ctx context.Context, m types.Message, h handler) {
	id, err := parseOrderID(aws.ToString(m.Body))
	if err != nil {
		// No delay: it can never succeed, so it goes through its deliveries to the dead-letter queue at once.
		slog.Error("bad message, leaving it to the dead-letter queue", "message", aws.ToString(m.MessageId))
		q.retryAfter(ctx, m, 0, 0)
		return
	}
	if err := h(ctx, id); err != nil {
		delay := backoff(receiveCount(m))
		slog.Error("processing failed, will be redelivered", "id", id, "delay", delay.String(), "err", err)
		q.retryAfter(ctx, m, delay, id)
		return
	}
	ctx, cancel := context.WithTimeout(ctx, sqsCallTime)
	defer cancel()
	if _, err := q.api.DeleteMessage(ctx, &sqs.DeleteMessageInput{
		QueueUrl: q.url.Load(), ReceiptHandle: m.ReceiptHandle,
	}); err != nil {
		slog.Warn("sqs delete failed, will be redelivered", "id", id, "err", err)
	}
}

func (q *sqsQueue) retryAfter(ctx context.Context, m types.Message, delay time.Duration, id int64) {
	ctx, cancel := context.WithTimeout(ctx, sqsCallTime)
	defer cancel()
	if _, err := q.api.ChangeMessageVisibility(ctx, &sqs.ChangeMessageVisibilityInput{
		QueueUrl: q.url.Load(), ReceiptHandle: m.ReceiptHandle, VisibilityTimeout: seconds(delay),
	}); err != nil {
		slog.Warn("sqs change visibility failed, redelivered after the visibility timeout", "id", id, "err", err)
	}
}

func (q *sqsQueue) Close() {}

func receiveCount(m types.Message) uint64 {
	n, err := strconv.ParseUint(m.Attributes[string(types.MessageSystemAttributeNameApproximateReceiveCount)], 10, 64)
	if err != nil {
		return 1
	}
	return n
}

func seconds(d time.Duration) int32 { return int32(d / time.Second) }

type sqsSubscription struct {
	cancel context.CancelFunc
	done   chan struct{}
}

func (s sqsSubscription) Stop(ctx context.Context) error {
	s.cancel()
	select {
	case <-s.done:
		return nil
	case <-ctx.Done():
		return ctx.Err()
	}
}
