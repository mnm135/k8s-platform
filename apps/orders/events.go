package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"log/slog"
	"time"

	"github.com/aws/aws-sdk-go-v2/aws"
	"github.com/aws/aws-sdk-go-v2/config"
	"github.com/aws/aws-sdk-go-v2/service/eventbridge"
	"github.com/aws/aws-sdk-go-v2/service/eventbridge/types"
)

const (
	eventSource         = "orders"
	eventOrderCompleted = "OrderCompleted"
	eventCallTime       = 5 * time.Second
)

// completedOrder is the detail of the OrderCompleted event. It is the same in every repeat.
type completedOrder struct {
	OrderID     int64     `json:"order_id"`
	Item        string    `json:"item"`
	CompletedAt time.Time `json:"completed_at"`
}

// publisher announces a finished order. An error returns the message to the queue, so an event may
// repeat. After too many failures it waits in the dead-letter queue and is sent only by a redrive.
type publisher func(ctx context.Context, o completedOrder) error

// eventBridgeAPI is the part of the EventBridge client the publisher uses.
type eventBridgeAPI interface {
	PutEvents(context.Context, *eventbridge.PutEventsInput, ...func(*eventbridge.Options)) (*eventbridge.PutEventsOutput, error)
}

// newPublisher sends events to an EventBridge bus, or only logs them when bus is empty.
func newPublisher(ctx context.Context, bus string) (publisher, error) {
	if bus == "" {
		return logEvent, nil
	}
	cfg, err := config.LoadDefaultConfig(ctx)
	if err != nil {
		return nil, err
	}
	return eventBridgePublisher(eventbridge.NewFromConfig(cfg), bus), nil
}

func logEvent(_ context.Context, o completedOrder) error {
	slog.Info("order completed, no event bus is set", "id", o.OrderID)
	return nil
}

func eventBridgePublisher(api eventBridgeAPI, bus string) publisher {
	return func(ctx context.Context, o completedOrder) error {
		detail, err := json.Marshal(o)
		if err != nil {
			return err
		}
		ctx, cancel := context.WithTimeout(ctx, eventCallTime)
		defer cancel()
		out, err := api.PutEvents(ctx, &eventbridge.PutEventsInput{Entries: []types.PutEventsRequestEntry{{
			EventBusName: &bus,
			Source:       aws.String(eventSource),
			DetailType:   aws.String(eventOrderCompleted),
			Detail:       aws.String(string(detail)),
		}}})
		if err != nil {
			return fmt.Errorf("put event: %w", err)
		}
		// A rejected event is not an error of the call. An event for a bus that does not exist is
		// not even counted here (ADR 0039).
		if out.FailedEntryCount > 0 {
			if len(out.Entries) == 0 {
				return errors.New("put event: rejected")
			}
			e := out.Entries[0]
			return fmt.Errorf("put event: %s: %s", aws.ToString(e.ErrorCode), aws.ToString(e.ErrorMessage))
		}
		slog.Info("order completed event sent", "id", o.OrderID)
		return nil
	}
}
