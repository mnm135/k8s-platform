//go:build integration

package main

import (
	"context"
	"crypto/rand"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"
	"github.com/prometheus/client_golang/prometheus/testutil"
	"github.com/testcontainers/testcontainers-go"
	"github.com/testcontainers/testcontainers-go/wait"
)

const (
	postgresImage = "postgres:18.7-alpine@sha256:8b91ad9fee480dd9c050dd82285299bd6922db2a7cf19afb00fdb936ec561ce5"
	natsImage     = "nats:2.15.3-alpine@sha256:558394a23dd3c36f2d3a64b51865fd09908010e80a542cea5e75c2af543ed62a"
)

var (
	postgresAddr string
	natsURL      string
	testID       atomic.Int64

	// Docker publishes the ports on every interface, so the servers must not be open.
	password = rand.Text()
)

func TestMain(m *testing.M) {
	os.Exit(func() int {
		ctx, cancel := context.WithTimeout(context.Background(), 3*time.Minute)
		defer cancel()

		pg, err := testcontainers.Run(ctx, postgresImage,
			testcontainers.WithEnv(map[string]string{"POSTGRES_PASSWORD": password}),
			testcontainers.WithExposedPorts("5432/tcp"),
			testcontainers.WithWaitStrategy(
				// The first start is the image's own initialisation, then the server restarts.
				wait.ForLog("database system is ready to accept connections").WithOccurrence(2),
				wait.ForListeningPort("5432/tcp")))
		defer func() { _ = testcontainers.TerminateContainer(pg) }()
		if err != nil {
			fmt.Fprintln(os.Stderr, "postgres:", err)
			return 1
		}
		if postgresAddr, err = pg.PortEndpoint(ctx, "5432/tcp", ""); err != nil {
			fmt.Fprintln(os.Stderr, "postgres:", err)
			return 1
		}

		nc, err := runNATS(ctx)
		defer func() { _ = testcontainers.TerminateContainer(nc) }()
		if err != nil {
			fmt.Fprintln(os.Stderr, "nats:", err)
			return 1
		}
		if natsURL, err = natsEndpoint(ctx, nc); err != nil {
			fmt.Fprintln(os.Stderr, "nats:", err)
			return 1
		}
		return m.Run()
	}())
}

func runNATS(ctx context.Context) (*testcontainers.DockerContainer, error) {
	return testcontainers.Run(ctx, natsImage,
		testcontainers.WithCmd("-js", "--user", "test", "--pass", password),
		testcontainers.WithExposedPorts("4222/tcp"),
		testcontainers.WithWaitStrategy(
			wait.ForLog("Server is ready"), wait.ForListeningPort("4222/tcp")))
}

func natsEndpoint(ctx context.Context, c *testcontainers.DockerContainer) (string, error) {
	addr, err := c.PortEndpoint(ctx, "4222/tcp", "")
	return "nats://test:" + password + "@" + addr, err
}

// newTestDB returns a pool on a new, empty database.
func newTestDB(t *testing.T) *pgxpool.Pool {
	t.Helper()
	ctx := t.Context()
	name := fmt.Sprintf("test_%d", testID.Add(1))
	admin, err := pgx.Connect(ctx, "postgres://postgres:"+password+"@"+postgresAddr+"/postgres")
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = admin.Close(ctx) }()
	if _, err := admin.Exec(ctx, "CREATE DATABASE "+name); err != nil {
		t.Fatal(err)
	}
	db, err := pgxpool.New(ctx, "postgres://postgres:"+password+"@"+postgresAddr+"/"+name)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(db.Close)
	return db
}

func connectQueue(t *testing.T, url, stream string) *natsQueue {
	t.Helper()
	q, err := newNATSQueue(url, stream)
	if err != nil {
		t.Fatal(err)
	}
	q.ackWait = 2 * time.Second
	t.Cleanup(q.nc.Close)
	return q
}

// newTestQueue returns a queue on a new, empty stream.
func newTestQueue(t *testing.T) *natsQueue {
	t.Helper()
	q := connectQueue(t, natsURL, fmt.Sprintf("test-%d", testID.Add(1)))
	if err := q.Setup(t.Context()); err != nil {
		t.Fatal(err)
	}
	return q
}

func consume(t *testing.T, q queue, h handler) subscription {
	t.Helper()
	sub, err := q.Consume(t.Context(), h)
	if err != nil {
		t.Fatal(err)
	}
	return sub
}

func stop(t *testing.T, sub subscription) {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	if err := sub.Stop(ctx); err != nil {
		t.Fatalf("stop: %v", err)
	}
}

func eventually(t *testing.T, what string, ok func() bool) {
	t.Helper()
	for deadline := time.Now().Add(15 * time.Second); time.Now().Before(deadline); time.Sleep(50 * time.Millisecond) {
		if ok() {
			return
		}
	}
	t.Fatalf("timed out waiting: %s", what)
}

func queueLength(t *testing.T, q *natsQueue) uint64 {
	t.Helper()
	s, err := q.js.Stream(t.Context(), q.stream)
	if err != nil {
		t.Fatal(err)
	}
	return s.CachedInfo().State.Msgs
}

func createOrder(db *pgxpool.Pool, q queue) *httptest.ResponseRecorder {
	mux := http.NewServeMux()
	registerAPI(mux, db, q)
	rec := httptest.NewRecorder()
	mux.ServeHTTP(rec, httptest.NewRequest(http.MethodPost, "/api/orders", strings.NewReader(`{"item": "book"}`)))
	return rec
}

func orderStatus(t *testing.T, db *pgxpool.Pool, id int64) string {
	t.Helper()
	var status string
	if err := db.QueryRow(t.Context(), `SELECT status FROM orders WHERE id = $1`, id).Scan(&status); err != nil {
		t.Fatal(err)
	}
	return status
}

func TestSetupIsSafeInConcurrentReplicas(t *testing.T) {
	// Neither the table nor the stream exists yet, and every replica has its own connection.
	db, stream := newTestDB(t), fmt.Sprintf("test-%d", testID.Add(1))
	var wg sync.WaitGroup
	for range 12 {
		q := connectQueue(t, natsURL, stream)
		wg.Go(func() {
			if err := setup(t.Context(), db, q); err != nil {
				t.Error(err)
			}
		})
	}
	wg.Wait()
}

func TestOrderGoesFromAPIToWorker(t *testing.T) {
	db, q := newTestDB(t), newTestQueue(t)
	if err := setup(t.Context(), db, q); err != nil {
		t.Fatal(err)
	}

	rec := createOrder(db, q)
	if rec.Code != http.StatusCreated {
		t.Fatalf("POST: status = %d, want %d", rec.Code, http.StatusCreated)
	}
	var created order
	if err := json.NewDecoder(rec.Body).Decode(&created); err != nil {
		t.Fatal(err)
	}
	if created.Status != "pending" || queueLength(t, q) != 1 {
		t.Fatalf("status = %q, queue length = %d, want pending and 1", created.Status, queueLength(t, q))
	}

	sub := consume(t, q, processOrder(db, 0))
	eventually(t, "order done", func() bool { return orderStatus(t, db, created.ID) == "done" })
	eventually(t, "queue empty", func() bool { return queueLength(t, q) == 0 })
	stop(t, sub)

	mux := http.NewServeMux()
	registerAPI(mux, db, q)
	rec = httptest.NewRecorder()
	mux.ServeHTTP(rec, httptest.NewRequest(http.MethodGet, "/api/orders", nil))
	var listed []order
	if err := json.NewDecoder(rec.Body).Decode(&listed); err != nil {
		t.Fatal(err)
	}
	if len(listed) != 1 || listed[0].ID != created.ID || listed[0].Status != "done" {
		t.Fatalf("GET = %+v, want the one processed order", listed)
	}
}

func TestDuplicateMessageIsHarmless(t *testing.T) {
	db, q := newTestDB(t), newTestQueue(t)
	if err := setup(t.Context(), db, q); err != nil {
		t.Fatal(err)
	}
	if rec := createOrder(db, q); rec.Code != http.StatusCreated {
		t.Fatalf("POST: status = %d", rec.Code)
	}
	if err := q.Publish(t.Context(), 1); err != nil {
		t.Fatal(err)
	}

	before := testutil.ToFloat64(ordersProcessed)
	sub := consume(t, q, processOrder(db, 0))
	eventually(t, "queue empty", func() bool { return queueLength(t, q) == 0 })
	stop(t, sub)
	if got := testutil.ToFloat64(ordersProcessed) - before; got != 1 {
		t.Fatalf("orders_processed_total grew by %v, want 1", got)
	}
	if got := orderStatus(t, db, 1); got != "done" {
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

func TestWorkerCrashAfterUpdateBeforeAck(t *testing.T) {
	db, q := newTestDB(t), newTestQueue(t)
	if err := setup(t.Context(), db, q); err != nil {
		t.Fatal(err)
	}
	if rec := createOrder(db, q); rec.Code != http.StatusCreated {
		t.Fatalf("POST: status = %d", rec.Code)
	}

	crashing := connectQueue(t, natsURL, q.stream)
	crashed := make(chan struct{})
	consume(t, crashing, func(ctx context.Context, id int64) error {
		err := processOrder(db, 0)(ctx, id)
		crashing.nc.Close()
		close(crashed)
		return err
	})
	select {
	case <-crashed:
	case <-time.After(10 * time.Second):
		t.Fatal("the first worker got no message")
	}
	if got := orderStatus(t, db, 1); got != "done" {
		t.Fatalf("status after the crash = %q, want done", got)
	}
	if got := queueLength(t, q); got != 1 {
		t.Fatalf("queue length after the crash = %d, want 1", got)
	}

	var redelivered atomic.Int64
	sub := consume(t, q, func(ctx context.Context, id int64) error {
		redelivered.Add(1)
		return processOrder(db, 0)(ctx, id)
	})
	eventually(t, "queue empty", func() bool { return queueLength(t, q) == 0 })
	stop(t, sub)
	if redelivered.Load() != 1 || orderStatus(t, db, 1) != "done" {
		t.Fatalf("redelivered %d times, status %q", redelivered.Load(), orderStatus(t, db, 1))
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

func TestQueueOutage(t *testing.T) {
	c, err := runNATS(t.Context())
	testcontainers.CleanupContainer(t, c)
	if err != nil {
		t.Fatal(err)
	}
	url, err := natsEndpoint(t.Context(), c)
	if err != nil {
		t.Fatal(err)
	}
	db, q := newTestDB(t), connectQueue(t, url, "orders")
	if err := setup(t.Context(), db, q); err != nil {
		t.Fatal(err)
	}
	var ready atomic.Bool
	ready.Store(true)
	readiness := func() int {
		rec := httptest.NewRecorder()
		readyz(&ready, db, q)(rec, httptest.NewRequest(http.MethodGet, "/readyz", nil))
		return rec.Code
	}
	if got := readiness(); got != http.StatusOK {
		t.Fatalf("readiness before the outage = %d, want 200", got)
	}

	if err := c.Stop(t.Context(), nil); err != nil {
		t.Fatal(err)
	}
	eventually(t, "not ready", func() bool { return readiness() == http.StatusServiceUnavailable })

	// The gap the outbox has to close: the client gets an error, but the order is stored.
	if rec := createOrder(db, q); rec.Code != http.StatusInternalServerError {
		t.Fatalf("POST during the outage: status = %d, want 500", rec.Code)
	}
	if got := orderStatus(t, db, 1); got != "pending" {
		t.Fatalf("status = %q, want pending", got)
	}
}
