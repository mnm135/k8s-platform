//go:build integration

package main

import (
	"context"
	"errors"
	"fmt"
	"sync/atomic"
	"testing"
	"time"

	"github.com/prometheus/client_golang/prometheus/testutil"
	dto "github.com/prometheus/client_model/go"
)

func completedOrders(t *testing.T) uint64 {
	t.Helper()
	var m dto.Metric
	if err := orderCompletion.Write(&m); err != nil {
		t.Fatal(err)
	}
	return m.GetHistogram().GetSampleCount()
}

func TestDuplicateMessageIsHarmless(t *testing.T) {
	db, q := newTestDB(t), newTestQueue(t)
	created := createPublishedOrder(t, db, q)
	if err := q.Publish(t.Context(), created.ID); err != nil {
		t.Fatal(err)
	}

	before := testutil.ToFloat64(ordersProcessed)
	completed := completedOrders(t)
	sub := consume(t, q, processOrder(db, 0, logEvent))
	eventually(t, "queue empty", func() bool { return queueLength(t, q) == 0 })
	stop(t, sub)
	if got := testutil.ToFloat64(ordersProcessed) - before; got != 1 {
		t.Fatalf("orders_processed_total grew by %v, want 1", got)
	}
	if got := completedOrders(t) - completed; got != 1 {
		t.Fatalf("orders_completion_seconds has %d new observations, want 1", got)
	}
	if got := orderStatus(t, db, created.ID); got != "done" {
		t.Fatalf("status = %q, want done", got)
	}
}

func TestFailedMessageIsRedeliveredWithDelay(t *testing.T) {
	q := connectQueue(t, natsURL, fmt.Sprintf("test-%d", testID.Add(1)))
	// Far longer than the first delay, so a redelivery after AckWait cannot pass for it.
	q.ackWait = time.Minute
	if err := q.Setup(t.Context()); err != nil {
		t.Fatal(err)
	}
	if err := q.Publish(t.Context(), 7); err != nil {
		t.Fatal(err)
	}
	attempts := make(chan time.Time, 10)
	sub := consume(t, q, func(_ context.Context, id int64) error {
		if id != 7 {
			t.Errorf("id = %d, want 7", id)
		}
		attempts <- time.Now()
		if len(attempts) == 1 {
			return errors.New("database is down")
		}
		return nil
	})
	eventually(t, "queue empty", func() bool { return queueLength(t, q) == 0 })
	stop(t, sub)
	if len(attempts) != 2 {
		t.Fatalf("attempts = %d, want 2", len(attempts))
	}
	first, second := <-attempts, <-attempts
	if delay := second.Sub(first); delay < 900*time.Millisecond || delay > 5*time.Second {
		t.Fatalf("redelivered after %v, want about 1s", delay)
	}
}

func TestAttemptWaitingForLockIsCancelled(t *testing.T) {
	db := newTestDB(t)
	created := decodeOrder(t, createOrder(db))
	tx, err := db.Begin(t.Context())
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = tx.Rollback(context.Background()) }()
	if _, err := tx.Exec(t.Context(), `SELECT FROM orders WHERE id = $1 FOR UPDATE`, created.ID); err != nil {
		t.Fatal(err)
	}
	h := withTimeout(processOrder(db, 0, logEvent), 500*time.Millisecond)
	if err := h(t.Context(), created.ID); !errors.Is(err, context.DeadlineExceeded) {
		t.Fatalf("locked order: %v, want a timeout", err)
	}
	eventually(t, "no statement waits in the database", func() bool {
		return count(t, db, `SELECT count(*) FROM pg_stat_activity WHERE datname = current_database() AND wait_event_type = 'Lock'`) == 0
	})
	if err := tx.Rollback(t.Context()); err != nil {
		t.Fatal(err)
	}
	if err := h(t.Context(), created.ID); err != nil || orderStatus(t, db, created.ID) != "done" {
		t.Fatalf("after the lock: %v", err)
	}
}

func TestWorkerCrashAfterUpdateBeforeAck(t *testing.T) {
	db, q := newTestDB(t), newTestQueue(t)
	created := createPublishedOrder(t, db, q)

	crashing := connectQueue(t, natsURL, q.stream)
	crashed := make(chan struct{})
	consume(t, crashing, func(ctx context.Context, id int64) error {
		err := processOrder(db, 0, logEvent)(ctx, id)
		crashing.nc.Close()
		close(crashed)
		return err
	})
	select {
	case <-crashed:
	case <-time.After(10 * time.Second):
		t.Fatal("the first worker got no message")
	}
	if got := orderStatus(t, db, created.ID); got != "done" {
		t.Fatalf("status after the crash = %q, want done", got)
	}
	if got := queueLength(t, q); got != 1 {
		t.Fatalf("queue length after the crash = %d, want 1", got)
	}

	var redelivered atomic.Int64
	sub := consume(t, q, func(ctx context.Context, id int64) error {
		redelivered.Add(1)
		return processOrder(db, 0, logEvent)(ctx, id)
	})
	eventually(t, "queue empty", func() bool { return queueLength(t, q) == 0 })
	stop(t, sub)
	if redelivered.Load() != 1 || orderStatus(t, db, created.ID) != "done" {
		t.Fatalf("redelivered %d times, status %q", redelivered.Load(), orderStatus(t, db, created.ID))
	}
}

func TestEventIsSentAgainAfterFailure(t *testing.T) {
	db, q := newTestDB(t), newTestQueue(t)
	created := createPublishedOrder(t, db, q)

	processed := testutil.ToFloat64(ordersProcessed)
	var attempts []completedOrder // the queue hands over one message at a time
	sub := consume(t, q, processOrder(db, 0, func(_ context.Context, o completedOrder) error {
		attempts = append(attempts, o)
		if len(attempts) == 1 {
			return errors.New("eventbridge is down")
		}
		return nil
	}))
	eventually(t, "queue empty", func() bool { return queueLength(t, q) == 0 })
	stop(t, sub)

	if len(attempts) != 2 {
		t.Fatalf("event sent %d times, want 2", len(attempts))
	}
	first, second := attempts[0], attempts[1]
	if first.OrderID != created.ID || first.Item == "" || first.CompletedAt.IsZero() {
		t.Fatalf("incomplete event: %+v", first)
	}
	if first.OrderID != second.OrderID || first.Item != second.Item || !first.CompletedAt.Equal(second.CompletedAt) {
		t.Fatalf("the repeat differs: %+v, then %+v", first, second)
	}
	if got := testutil.ToFloat64(ordersProcessed) - processed; got != 1 {
		t.Fatalf("orders_processed_total grew by %v, want 1", got)
	}
}

func TestMissingOrderSendsNoEvent(t *testing.T) {
	db := newTestDB(t)
	h := processOrder(db, 0, func(context.Context, completedOrder) error {
		t.Error("event sent for a missing order")
		return nil
	})
	if err := h(t.Context(), 1); err != nil {
		t.Fatal(err)
	}
}

func TestBadMessageIsDropped(t *testing.T) {
	q := newTestQueue(t)
	if _, err := q.js.Publish(t.Context(), q.stream+".created", []byte("not a number")); err != nil {
		t.Fatal(err)
	}
	sub := consume(t, q, func(context.Context, int64) error {
		t.Error("the handler got a bad message")
		return nil
	})
	eventually(t, "queue empty", func() bool { return queueLength(t, q) == 0 })
	stop(t, sub)
}

func TestStopWaitsForMessageInProgress(t *testing.T) {
	q := newTestQueue(t)
	if err := q.Publish(t.Context(), 1); err != nil {
		t.Fatal(err)
	}
	started := make(chan struct{})
	var finished atomic.Bool
	sub := consume(t, q, func(context.Context, int64) error {
		close(started)
		time.Sleep(500 * time.Millisecond)
		finished.Store(true)
		return nil
	})
	<-started
	stop(t, sub)
	if !finished.Load() {
		t.Fatal("Stop returned before the handler finished")
	}
	eventually(t, "queue empty", func() bool { return queueLength(t, q) == 0 })
}
