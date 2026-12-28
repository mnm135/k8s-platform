package main

import (
	"context"
	"errors"
	"strings"
	"testing"
	"time"

	"github.com/aws/aws-sdk-go-v2/aws"
	"github.com/aws/aws-sdk-go-v2/service/eventbridge"
	"github.com/aws/aws-sdk-go-v2/service/eventbridge/types"
)

type fakeEventBridge func(*eventbridge.PutEventsInput) (*eventbridge.PutEventsOutput, error)

func (f fakeEventBridge) PutEvents(_ context.Context, in *eventbridge.PutEventsInput, _ ...func(*eventbridge.Options)) (*eventbridge.PutEventsOutput, error) {
	return f(in)
}

func TestOrderCompletedEvent(t *testing.T) {
	var got types.PutEventsRequestEntry
	publish := eventBridgePublisher(fakeEventBridge(func(in *eventbridge.PutEventsInput) (*eventbridge.PutEventsOutput, error) {
		if len(in.Entries) != 1 {
			t.Fatalf("%d entries, want 1", len(in.Entries))
		}
		got = in.Entries[0]
		return &eventbridge.PutEventsOutput{Entries: []types.PutEventsResultEntry{{EventId: aws.String("1")}}}, nil
	}), "bus")

	o := completedOrder{OrderID: 7, Item: `"tea"`, CompletedAt: time.Date(2026, 12, 28, 10, 0, 0, 0, time.UTC)}
	if err := publish(t.Context(), o); err != nil {
		t.Fatal(err)
	}
	if *got.EventBusName != "bus" || *got.Source != "orders" || *got.DetailType != "OrderCompleted" {
		t.Fatalf("bus %q, source %q, type %q", *got.EventBusName, *got.Source, *got.DetailType)
	}
	const want = `{"order_id":7,"item":"\"tea\"","completed_at":"2026-12-28T10:00:00Z"}`
	if *got.Detail != want {
		t.Fatalf("detail = %s, want %s", *got.Detail, want)
	}
}

func TestFailedEventIsAnError(t *testing.T) {
	down := errors.New("eventbridge is down")
	for name, tc := range map[string]struct {
		out  *eventbridge.PutEventsOutput
		err  error
		want string
	}{
		"call failed": {err: down, want: down.Error()},
		"event rejected with status 200": {
			out: &eventbridge.PutEventsOutput{FailedEntryCount: 1, Entries: []types.PutEventsResultEntry{
				{ErrorCode: aws.String("ThrottlingException"), ErrorMessage: aws.String("slow down")},
			}},
			want: "ThrottlingException",
		},
		"rejected without details": {out: &eventbridge.PutEventsOutput{FailedEntryCount: 1}, want: "rejected"},
	} {
		t.Run(name, func(t *testing.T) {
			publish := eventBridgePublisher(fakeEventBridge(func(*eventbridge.PutEventsInput) (*eventbridge.PutEventsOutput, error) {
				return tc.out, tc.err
			}), "bus")
			if err := publish(t.Context(), completedOrder{OrderID: 1}); err == nil || !strings.Contains(err.Error(), tc.want) {
				t.Fatalf("err = %v, want %q", err, tc.want)
			}
		})
	}
}
