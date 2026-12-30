package main

import (
	"context"
	"testing"
	"time"
)

func stop(t *testing.T, sub *subscription) {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()
	if err := sub.Stop(ctx); err != nil {
		t.Fatalf("stop: %v", err)
	}
}

func TestBackoff(t *testing.T) {
	for delivered, want := range map[uint64]time.Duration{
		0: time.Second, 1: time.Second, 2: 2 * time.Second, 6: 32 * time.Second,
		7: time.Minute, 1 << 40: time.Minute,
	} {
		if got := backoff(delivered); got != want {
			t.Errorf("backoff(%d) = %v, want %v", delivered, got, want)
		}
	}
}

func TestParseOrderID(t *testing.T) {
	for body, ok := range map[string]bool{
		"123": true, "9223372036854775807": true,
		"": false, "abc": false, "0": false, "-123": false, "1.5": false, " 1": false, "9223372036854775808": false,
	} {
		if id, err := parseOrderID(body); (err == nil) != ok {
			t.Errorf("parseOrderID(%q) = %d, %v; want ok = %t", body, id, err, ok)
		}
	}
}

func TestNewQueueRejectsWrongConfiguration(t *testing.T) {
	t.Setenv("QUEUE_DRIVER", "kafka")
	if _, err := newQueue(t.Context()); err == nil {
		t.Error("an unknown driver was accepted")
	}
	t.Setenv("QUEUE_DRIVER", "sqs")
	t.Setenv("SQS_QUEUE", "")
	if _, err := newQueue(t.Context()); err == nil {
		t.Error("sqs without a queue name was accepted")
	}
}
