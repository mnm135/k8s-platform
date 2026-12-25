package main

import "context"

// queue carries order IDs from the API to the workers. Delivery is at least once: a
// message comes back until its handler returns nil, so handlers must tolerate repeats.
type queue interface {
	// Setup creates what the driver needs; it is idempotent and safe to run in every replica.
	Setup(ctx context.Context) error
	Connected() bool
	Publish(ctx context.Context, orderID int64) error
	// Consume handles one message at a time until the subscription is stopped.
	Consume(ctx context.Context, h handler) (subscription, error)
	Close()
}

type handler func(ctx context.Context, orderID int64) error

type subscription interface {
	// Stop takes no new messages and waits for the one in progress, up to the ctx deadline.
	Stop(ctx context.Context) error
}
