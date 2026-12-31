//go:build integration

package main

import (
	"context"
	"crypto/rand"
	"errors"
	"fmt"
	"net"
	"net/http"
	"net/http/httptest"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/jackc/pgx/v5/pgxpool"
	"github.com/nats-io/nats.go"
	"github.com/prometheus/client_golang/prometheus/testutil"
)

// outageDialer connects the app to NATS, so that a test can cut the connection.
type outageDialer struct {
	mu    sync.Mutex
	down  bool
	conns []net.Conn
}

func (d *outageDialer) Dial(network, address string) (net.Conn, error) {
	d.mu.Lock()
	defer d.mu.Unlock()
	if d.down {
		return nil, errors.New("NATS is down")
	}
	conn, err := net.DialTimeout(network, address, nats.DefaultTimeout)
	if err == nil {
		d.conns = append(d.conns, conn)
	}
	return conn, err
}

func (d *outageDialer) setDown(down bool) {
	d.mu.Lock()
	defer d.mu.Unlock()
	d.down = down
	if down {
		for _, c := range d.conns {
			_ = c.Close()
		}
		d.conns = nil
	}
}

func published(t *testing.T, q *natsQueue) uint64 {
	t.Helper()
	return streamState(t, q).LastSeq
}

func outbox(t *testing.T, db *pgxpool.Pool, q queue) {
	t.Helper()
	p := startOutbox(t.Context(), db, q)
	t.Cleanup(func() { stop(t, p) })
}

func TestOrderAndEventAreStoredTogether(t *testing.T) {
	db := newTestDB(t)
	// Checked only at commit, so a second order fails after both inserts have succeeded.
	exec(t, db, `ALTER TABLE orders ADD UNIQUE (item) DEFERRABLE INITIALLY DEFERRED`)
	for _, want := range []int{http.StatusCreated, http.StatusInternalServerError} {
		if rec := createOrder(db); rec.Code != want {
			t.Fatalf("POST: status = %d, want %d", rec.Code, want)
		}
	}
	exec(t, db, `ALTER TABLE orders DROP CONSTRAINT orders_item_key`)
	wantOrdersAndEvents(t, db, 1, 1)

	exec(t, db, `DROP TABLE outbox`)
	if rec := createOrder(db); rec.Code != http.StatusInternalServerError {
		t.Fatalf("POST: status = %d, want 500", rec.Code)
	}
	if n := count(t, db, `SELECT count(*) FROM orders`); n != 1 {
		t.Fatalf("orders = %d, want 1: no order without an event", n)
	}
}

func TestNoOrderIsLostInQueueOutage(t *testing.T) {
	db, q := newTestDB(t), newTestQueue(t)
	dialer := &outageDialer{}
	dial := nats.SetCustomDialer(dialer)
	api, worker := connectQueue(t, q.stream, dial), connectQueue(t, q.stream, dial)
	var ready atomic.Bool
	ready.Store(true)
	workerReady := func() int {
		rec := httptest.NewRecorder()
		readyz(&ready, db, worker.Connected)(rec, httptest.NewRequest(http.MethodGet, "/readyz", nil))
		return rec.Code
	}
	before := testutil.ToFloat64(ordersProcessed)
	sub := consume(t, worker, processOrder(db, 0, logEvent))
	outbox(t, db, api)
	createOrder(db)
	eventually(t, "order before the outage done", func() bool {
		return count(t, db, `SELECT count(*) FROM orders WHERE status = 'done'`) == 1
	})

	dialer.setDown(true)
	eventually(t, "worker not ready", func() bool { return workerReady() == http.StatusServiceUnavailable })
	eventually(t, "publisher disconnected", func() bool { return !api.Connected() })
	// Failing at once means nothing was buffered to be sent next to the retry.
	start := time.Now()
	if err := api.Publish(t.Context(), 1); err == nil || time.Since(start) > time.Second {
		t.Fatalf("publish while disconnected: %v after %v, want an error at once", err, time.Since(start))
	}
	for range 5 {
		if rec := createOrder(db); rec.Code != http.StatusCreated {
			t.Fatalf("POST during the outage: status = %d, want 201", rec.Code)
		}
	}
	if n := count(t, db, `SELECT count(*) FROM outbox`); n != 5 {
		t.Fatalf("outbox during the outage = %d events, want 5", n)
	}
	if err := measureOutbox(t.Context(), db); err != nil {
		t.Fatal(err)
	}
	if got := testutil.ToFloat64(outboxPending); got != 5 {
		t.Fatalf("orders_outbox_pending = %v, want 5", got)
	}

	dialer.setDown(false)
	eventually(t, "all orders done", func() bool {
		return count(t, db, `SELECT count(*) FROM orders WHERE status <> 'done'`) == 0
	})
	eventually(t, "outbox empty", func() bool { return count(t, db, `SELECT count(*) FROM outbox`) == 0 })
	stop(t, sub)
	if got := published(t, q); got != 6 {
		t.Errorf("messages published = %d, want 6", got)
	}
	if got := testutil.ToFloat64(ordersProcessed) - before; got != 6 {
		t.Errorf("orders processed = %v, want 6", got)
	}
}

func TestAPIStartsWithoutQueue(t *testing.T) {
	db := newTestDB(t)
	dialer := &outageDialer{down: true}
	q := connectQueue(t, fmt.Sprintf("test-%d-%s", testID.Add(1), rand.Text()), nats.SetCustomDialer(dialer))
	outbox(t, db, q)
	if rec := createOrder(db); rec.Code != http.StatusCreated {
		t.Fatalf("POST: status = %d, want 201", rec.Code)
	}
	dialer.setDown(false)
	eventually(t, "event published to a stream created later", func() bool {
		return count(t, db, `SELECT count(*) FROM outbox`) == 0
	})
	if got := published(t, q); got != 1 {
		t.Fatalf("messages published = %d, want 1", got)
	}
}

func TestReplicasShareTheOutbox(t *testing.T) {
	db, q := newTestDB(t), newTestQueue(t)
	exec(t, db, `INSERT INTO outbox (order_id) SELECT generate_series(1, 1000)`)
	var total atomic.Int64
	var wg sync.WaitGroup
	for range 4 {
		wg.Go(func() {
			for {
				n, err := publishBatch(t.Context(), db, q.Publish)
				if err != nil {
					t.Error(err)
					return
				}
				if n == 0 {
					return
				}
				total.Add(int64(n))
			}
		})
	}
	wg.Wait()
	if left := count(t, db, `SELECT count(*) FROM outbox`); left != 0 || total.Load() != 1000 || published(t, q) != 1000 {
		t.Fatalf("left %d, sent %d, in the stream %d; want 0, 1000, 1000", left, total.Load(), published(t, q))
	}
}

func TestPublishFailureKeepsUnsentEvents(t *testing.T) {
	db, q := newTestDB(t), newTestQueue(t)
	exec(t, db, `INSERT INTO outbox (order_id) SELECT generate_series(1, 5)`)
	failing := func(ctx context.Context, id int64) error {
		if id == 3 {
			return errors.New("queue is down")
		}
		return q.Publish(ctx, id)
	}
	if n, err := publishBatch(t.Context(), db, failing); n != 2 || err == nil {
		t.Fatalf("publishBatch = %d, %v; want 2 and an error", n, err)
	}
	if got := count(t, db, `SELECT min(order_id) FROM outbox`); got != 3 {
		t.Fatalf("first unsent event = %d, want 3", got)
	}
}

func TestSlowBatchKeepsWhatWasSent(t *testing.T) {
	for name, dbDelay := range map[string]time.Duration{"slow queue": 0, "slow queue and database": time.Second} {
		t.Run(name, func(t *testing.T) {
			db := newTestDB(t)
			exec(t, db, `INSERT INTO outbox (order_id) SELECT generate_series(1, $1)`, outboxBatch)
			tx, err := db.Begin(t.Context())
			if err != nil {
				t.Fatal(err)
			}
			if _, err := tx.Exec(t.Context(), `LOCK TABLE outbox`); err != nil {
				t.Fatal(err)
			}
			time.AfterFunc(dbDelay, func() { _ = tx.Rollback(context.Background()) })

			sent := 0
			slow := func(ctx context.Context, _ int64) error {
				select {
				case <-time.After(150 * time.Millisecond):
					sent++
					return nil
				case <-ctx.Done():
					return ctx.Err()
				}
			}
			ctx, cancel := context.WithTimeout(t.Context(), outboxCommitTime+2*time.Second)
			defer cancel()
			n, err := publishBatch(ctx, db, slow)
			if err != nil || n == 0 || n == outboxBatch {
				t.Fatalf("publishBatch = %d, %v; want a part of the batch without an error", n, err)
			}
			if left := count(t, db, `SELECT count(*) FROM outbox`); left != outboxBatch-n || sent != n {
				t.Fatalf("left %d, sent %d, reported %d: confirmed events must be deleted", left, sent, n)
			}
		})
	}
}

func TestNothingIsSentWithoutTimeToCommit(t *testing.T) {
	db := newTestDB(t)
	createOrder(db)
	ctx, cancel := context.WithTimeout(t.Context(), outboxCommitTime-time.Second)
	defer cancel()
	unexpected := func(context.Context, int64) error {
		t.Error("an event was sent")
		return nil
	}
	if n, err := publishBatch(ctx, db, unexpected); n != 0 || err == nil {
		t.Fatalf("publishBatch = %d, %v; want 0 and an error", n, err)
	}
}

func TestPublisherCrashBeforeCommitSendsAgain(t *testing.T) {
	db, q := newTestDB(t), newTestQueue(t)
	createOrder(db)
	ctx, crash := context.WithCancel(t.Context())
	crashing := func(ctx context.Context, id int64) error {
		err := q.Publish(ctx, id)
		crash()
		return err
	}
	if _, err := publishBatch(ctx, db, crashing); err == nil {
		t.Fatal("the transaction was committed after the crash")
	}
	if n, err := publishBatch(t.Context(), db, q.Publish); n != 1 || err != nil {
		t.Fatalf("publishBatch after the crash = %d, %v; want 1", n, err)
	}
	if got := queueLength(t, q); got != 2 {
		t.Fatalf("messages = %d, want 2", got)
	}

	before := testutil.ToFloat64(ordersProcessed)
	sub := consume(t, q, processOrder(db, 0, logEvent))
	eventually(t, "queue empty", func() bool { return queueLength(t, q) == 0 })
	stop(t, sub)
	if got := testutil.ToFloat64(ordersProcessed) - before; got != 1 {
		t.Fatalf("orders processed = %v, want 1", got)
	}
}

func TestLostStreamIsCreatedAgain(t *testing.T) {
	db, q := newTestDB(t), newTestQueue(t)
	outbox(t, db, q)
	createOrder(db)
	eventually(t, "first event published", func() bool { return count(t, db, `SELECT count(*) FROM outbox`) == 0 })
	if err := q.js.DeleteStream(t.Context(), q.stream); err != nil {
		t.Fatal(err)
	}
	createOrder(db)
	eventually(t, "second event published", func() bool { return count(t, db, `SELECT count(*) FROM outbox`) == 0 })
	if got := queueLength(t, q); got != 1 {
		t.Fatalf("queue length = %d, want 1", got)
	}
}
