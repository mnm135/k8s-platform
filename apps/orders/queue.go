package main

import (
	"context"
	"errors"
	"fmt"
	"os"
	"strconv"
	"time"

	"github.com/nats-io/nats.go"
)

const maxBackoff = time.Minute

// queue carries order IDs from the API to the workers. Delivery is at least once: a
// message comes back until its handler returns nil, so handlers must tolerate repeats.
type queue interface {
	// Setup creates what the driver needs; it is idempotent and safe to run in every replica.
	Setup(ctx context.Context) error
	Connected() bool
	Publish(ctx context.Context, orderID int64) error
	// Consume handles one message at a time until the subscription is stopped.
	Consume(ctx context.Context, h handler) (*subscription, error)
	Close()
}

func newQueue(ctx context.Context) (queue, error) {
	switch env("QUEUE_DRIVER", "nats") {
	case "nats":
		return newNATSQueue(env("NATS_URL", nats.DefaultURL), env("NATS_STREAM", "orders"))
	case "sqs":
		return newSQSQueue(ctx, os.Getenv("SQS_QUEUE"))
	default:
		return nil, errors.New("QUEUE_DRIVER must be nats or sqs")
	}
}

type handler func(ctx context.Context, orderID int64) error

// subscription is work in the background: a queue consumer or the outbox publisher.
type subscription struct {
	stop func()
	done <-chan struct{} // closed when the work in progress is finished
}

// Stop takes no new work and waits for the one in progress, up to the ctx deadline.
func (s *subscription) Stop(ctx context.Context) error {
	s.stop()
	select {
	case <-s.done:
		return nil
	case <-ctx.Done():
		return ctx.Err()
	}
}

// backoff doubles from 1 s up to maxBackoff with every delivery.
func backoff(delivered uint64) time.Duration {
	delay := time.Second
	for n := uint64(1); n < delivered && delay < maxBackoff; n++ {
		delay *= 2
	}
	return min(delay, maxBackoff)
}

func parseOrderID(body string) (int64, error) {
	id, err := strconv.ParseInt(body, 10, 64)
	if err != nil {
		return 0, err
	}
	if id <= 0 {
		return 0, fmt.Errorf("order ID %d is not positive", id)
	}
	return id, nil
}
