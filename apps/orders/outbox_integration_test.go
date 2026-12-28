//go:build integration

package main

import (
	"context"
	"crypto/rand"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"net/url"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/jackc/pgx/v5/pgxpool"
	"github.com/prometheus/client_golang/prometheus/testutil"
)

// proxy stands between the app and NATS, so that a test can cut the connection.
type proxy struct {
	target string
	addr   string
	mu     sync.Mutex
	up     bool
	conns  []net.Conn
}

func startProxy(t *testing.T, up bool) (p *proxy, natsURLThroughProxy string) {
	t.Helper()
	u, err := url.Parse(natsURL)
	if err != nil {
		t.Fatal(err)
	}
	l, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	p = &proxy{target: u.Host, addr: l.Addr().String(), up: up}
	t.Cleanup(func() { _ = l.Close(); p.set(false) })
	go func() {
		for {
			client, err := l.Accept()
			if err != nil {
				return
			}
			p.connect(client)
		}
	}()
	u.Host = p.addr
	return p, u.String()
}

func (p *proxy) connect(client net.Conn) {
	p.mu.Lock()
	defer p.mu.Unlock()
	if !p.up {
		_ = client.Close()
		return
	}
	server, err := net.Dial("tcp", p.target)
	if err != nil {
		_ = client.Close()
		return
	}
	p.conns = append(p.conns, client, server)
	go func() { _, _ = io.Copy(server, client); _ = server.Close() }()
	go func() { _, _ = io.Copy(client, server); _ = client.Close() }()
}

func (p *proxy) set(up bool) {
	p.mu.Lock()
	defer p.mu.Unlock()
	p.up = up
	if !up {
		for _, c := range p.conns {
			_ = c.Close()
		}
		p.conns = nil
	}
}

// fakePublish replaces Publish of a real queue.
type fakePublish struct {
	queue
	publish func(ctx context.Context, id int64) error
}

func (f fakePublish) Publish(ctx context.Context, id int64) error { return f.publish(ctx, id) }

func count(t *testing.T, db *pgxpool.Pool, query string) (n int) {
	t.Helper()
	if err := db.QueryRow(t.Context(), query).Scan(&n); err != nil {
		t.Fatal(err)
	}
	return n
}

func published(t *testing.T, q *natsQueue) uint64 {
	t.Helper()
	s, err := q.js.Stream(t.Context(), q.stream)
	if err != nil {
		t.Fatal(err)
	}
	return s.CachedInfo().State.LastSeq
}

func outbox(t *testing.T, db *pgxpool.Pool, q queue) chan struct{} {
	t.Helper()
	wake := make(chan struct{}, 1)
	p := startOutbox(t.Context(), db, q, wake)
	t.Cleanup(func() { stop(t, p) })
	return wake
}

func TestOrderAndEventAreStoredTogether(t *testing.T) {
	db := newTestDB(t)
	// Checked only at commit, so a second order fails after both inserts have succeeded.
	if _, err := db.Exec(t.Context(), `ALTER TABLE orders ADD UNIQUE (item) DEFERRABLE INITIALLY DEFERRED`); err != nil {
		t.Fatal(err)
	}
	for _, want := range []int{http.StatusCreated, http.StatusInternalServerError} {
		if rec := createOrder(db, nil); rec.Code != want {
			t.Fatalf("POST: status = %d, want %d", rec.Code, want)
		}
	}
	if _, err := db.Exec(t.Context(), `ALTER TABLE orders DROP CONSTRAINT orders_item_key`); err != nil {
		t.Fatal(err)
	}
	if orders, events := count(t, db, `SELECT count(*) FROM orders`), count(t, db, `SELECT count(*) FROM outbox`); orders != 1 || events != 1 {
		t.Fatalf("after a failed commit: %d orders, %d events, want 1 and 1", orders, events)
	}

	if _, err := db.Exec(t.Context(), `DROP TABLE outbox`); err != nil {
		t.Fatal(err)
	}
	if rec := createOrder(db, nil); rec.Code != http.StatusInternalServerError {
		t.Fatalf("POST: status = %d, want 500", rec.Code)
	}
	if n := count(t, db, `SELECT count(*) FROM orders`); n != 1 {
		t.Fatalf("orders = %d, want 1: no order without an event", n)
	}
}

func TestNoOrderIsLostInQueueOutage(t *testing.T) {
	db, q := newTestDB(t), newTestQueue(t)
	p, url := startProxy(t, true)
	api, worker := connectQueue(t, url, q.stream), connectQueue(t, url, q.stream)
	var ready atomic.Bool
	ready.Store(true)
	workerReady := func() int {
		rec := httptest.NewRecorder()
		readyz(&ready, db, worker.Connected)(rec, httptest.NewRequest(http.MethodGet, "/readyz", nil))
		return rec.Code
	}
	before := testutil.ToFloat64(ordersProcessed)
	sub := consume(t, worker, processOrder(db, 0, logEvent))
	wake := outbox(t, db, api)
	createOrder(db, wake)
	eventually(t, "order before the outage done", func() bool {
		return count(t, db, `SELECT count(*) FROM orders WHERE status = 'done'`) == 1
	})

	p.set(false)
	eventually(t, "worker not ready", func() bool { return workerReady() == http.StatusServiceUnavailable })
	eventually(t, "publisher disconnected", func() bool { return !api.Connected() })
	// Failing at once means nothing was buffered to be sent next to the retry.
	start := time.Now()
	if err := api.Publish(t.Context(), 1); err == nil || time.Since(start) > time.Second {
		t.Fatalf("publish while disconnected: %v after %v, want an error at once", err, time.Since(start))
	}
	for range 5 {
		if rec := createOrder(db, wake); rec.Code != http.StatusCreated {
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

	p.set(true)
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
	p, url := startProxy(t, false)
	q := connectQueue(t, url, fmt.Sprintf("test-%d-%s", testID.Add(1), rand.Text()))
	wake := outbox(t, db, q)
	if rec := createOrder(db, wake); rec.Code != http.StatusCreated {
		t.Fatalf("POST: status = %d, want 201", rec.Code)
	}
	p.set(true)
	eventually(t, "event published to a stream created later", func() bool {
		return count(t, db, `SELECT count(*) FROM outbox`) == 0
	})
	if got := published(t, q); got != 1 {
		t.Fatalf("messages published = %d, want 1", got)
	}
}

func TestReplicasShareTheOutbox(t *testing.T) {
	db, q := newTestDB(t), newTestQueue(t)
	if _, err := db.Exec(t.Context(), `INSERT INTO outbox (order_id) SELECT generate_series(1, 1000)`); err != nil {
		t.Fatal(err)
	}
	var total atomic.Int64
	var wg sync.WaitGroup
	for range 4 {
		wg.Go(func() {
			for {
				n, err := publishBatch(t.Context(), db, q)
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
	if _, err := db.Exec(t.Context(), `INSERT INTO outbox (order_id) SELECT generate_series(1, 5)`); err != nil {
		t.Fatal(err)
	}
	failing := fakePublish{q, func(ctx context.Context, id int64) error {
		if id == 3 {
			return errors.New("queue is down")
		}
		return q.Publish(ctx, id)
	}}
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
			if _, err := db.Exec(t.Context(), `INSERT INTO outbox (order_id) SELECT generate_series(1, $1)`, outboxBatch); err != nil {
				t.Fatal(err)
			}
			tx, err := db.Begin(t.Context())
			if err != nil {
				t.Fatal(err)
			}
			if _, err := tx.Exec(t.Context(), `LOCK TABLE outbox`); err != nil {
				t.Fatal(err)
			}
			time.AfterFunc(dbDelay, func() { _ = tx.Rollback(context.Background()) })

			sent := 0
			slow := fakePublish{publish: func(ctx context.Context, _ int64) error {
				select {
				case <-time.After(150 * time.Millisecond):
					sent++
					return nil
				case <-ctx.Done():
					return ctx.Err()
				}
			}}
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
	createOrder(db, nil)
	ctx, cancel := context.WithTimeout(t.Context(), outboxCommitTime-time.Second)
	defer cancel()
	unexpected := fakePublish{publish: func(context.Context, int64) error {
		t.Error("an event was sent")
		return nil
	}}
	if n, err := publishBatch(ctx, db, unexpected); n != 0 || err == nil {
		t.Fatalf("publishBatch = %d, %v; want 0 and an error", n, err)
	}
}

func TestDroppingTheTriggerKeepsEvents(t *testing.T) {
	db := newEmptyDB(t)
	if err := migrateUp(t.Context(), db.Config().ConnString(), migrationsUpTo(t, 5)); err != nil {
		t.Fatal(err)
	}
	// The statement of the API up to 0.8.0, which needs the trigger.
	if _, err := db.Exec(t.Context(), `INSERT INTO orders (item) VALUES ('old')`); err != nil {
		t.Fatal(err)
	}
	if err := migrateUp(t.Context(), db.Config().ConnString(), embedded); err != nil {
		t.Fatal(err)
	}
	if n := count(t, db, `SELECT (SELECT count(*) FROM pg_trigger WHERE tgname = 'orders_outbox_compat') +
		(SELECT count(*) FROM pg_proc WHERE proname = 'orders_outbox_compat')`); n != 0 {
		t.Fatalf("trigger and function left: %d, want 0", n)
	}
	createOrder(db, nil)
	if n := count(t, db, `SELECT count(*) FROM outbox`); n != 2 {
		t.Fatalf("events = %d, want one per order", n)
	}
}

func TestPublisherCrashBeforeCommitSendsAgain(t *testing.T) {
	db, q := newTestDB(t), newTestQueue(t)
	createOrder(db, nil)
	ctx, crash := context.WithCancel(t.Context())
	crashing := fakePublish{q, func(ctx context.Context, id int64) error {
		err := q.Publish(ctx, id)
		crash()
		return err
	}}
	if _, err := publishBatch(ctx, db, crashing); err == nil {
		t.Fatal("the transaction was committed after the crash")
	}
	if n, err := publishBatch(t.Context(), db, q); n != 1 || err != nil {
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
	wake := outbox(t, db, q)
	createOrder(db, wake)
	eventually(t, "first event published", func() bool { return count(t, db, `SELECT count(*) FROM outbox`) == 0 })
	if err := q.js.DeleteStream(t.Context(), q.stream); err != nil {
		t.Fatal(err)
	}
	createOrder(db, wake)
	eventually(t, "second event published", func() bool { return count(t, db, `SELECT count(*) FROM outbox`) == 0 })
	if got := queueLength(t, q); got != 1 {
		t.Fatalf("queue length = %d, want 1", got)
	}
}
