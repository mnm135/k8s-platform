//go:build integration

package main

import (
	"context"
	"crypto/rand"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/jackc/pgx/v5/pgxpool"
	"github.com/nats-io/nats.go"
	"github.com/nats-io/nats.go/jetstream"
	"github.com/testcontainers/testcontainers-go"
	"github.com/testcontainers/testcontainers-go/wait"
)

const (
	postgresImage = "postgres:18.7-alpine@sha256:8b91ad9fee480dd9c050dd82285299bd6922db2a7cf19afb00fdb936ec561ce5"
	natsImage     = "nats:2.15.4-alpine@sha256:fa092d225d8f01cf6a2e8dd0cb51f2dc9457a4cabc47996c18eb1c0bd79aa523"
)

var (
	postgresAddr string
	natsURL      string
	testID       atomic.Int64

	// Docker publishes the ports on every interface, so the servers must not be open.
	password = rand.Text()
)

func TestMain(m *testing.M) {
	os.Exit(runIntegrationTests(m))
}

func runIntegrationTests(m *testing.M) int {
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Minute)
	defer cancel()

	pg, err := testcontainers.Run(ctx, postgresImage,
		testcontainers.WithEnv(map[string]string{"POSTGRES_PASSWORD": password}),
		testcontainers.WithExposedPorts("5432/tcp"),
		testcontainers.WithWaitStrategyAndDeadline(2*time.Minute,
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
}

func runNATS(ctx context.Context) (*testcontainers.DockerContainer, error) {
	return testcontainers.Run(ctx, natsImage,
		testcontainers.WithCmd("-js", "--user", "test", "--pass", password),
		testcontainers.WithExposedPorts("4222/tcp"),
		testcontainers.WithWaitStrategyAndDeadline(2*time.Minute,
			wait.ForLog("Server is ready"), wait.ForListeningPort("4222/tcp")))
}

func natsEndpoint(ctx context.Context, c *testcontainers.DockerContainer) (string, error) {
	addr, err := c.PortEndpoint(ctx, "4222/tcp", "")
	return "nats://test:" + password + "@" + addr, err
}

// newTestDB returns a pool on a new database with the current schema.
func newTestDB(t *testing.T) *pgxpool.Pool {
	t.Helper()
	db := newEmptyDB(t)
	if err := migrateUp(t.Context(), db.Config().ConnString(), embedded); err != nil {
		t.Fatal(err)
	}
	return db
}

func newEmptyDB(t *testing.T) *pgxpool.Pool {
	t.Helper()
	server := "postgres://postgres:" + password + "@" + postgresAddr + "/"
	name := fmt.Sprintf("test_%d", testID.Add(1))
	exec(t, pool(t, server+"postgres"), "CREATE DATABASE "+name)
	return pool(t, server+name)
}

func pool(t *testing.T, url string) *pgxpool.Pool {
	t.Helper()
	db, err := pgxpool.New(t.Context(), url)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(db.Close)
	return db
}

func exec(t *testing.T, db *pgxpool.Pool, sql string, args ...any) {
	t.Helper()
	if _, err := db.Exec(t.Context(), sql, args...); err != nil {
		t.Fatalf("%s: %v", sql, err)
	}
}

func count(t *testing.T, db *pgxpool.Pool, query string) (n int) {
	t.Helper()
	if err := db.QueryRow(t.Context(), query).Scan(&n); err != nil {
		t.Fatal(err)
	}
	return n
}

func connectQueue(t *testing.T, stream string, opts ...nats.Option) *natsQueue {
	t.Helper()
	q, err := newNATSQueue(natsURL, stream, opts...)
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
	q := connectQueue(t, fmt.Sprintf("test-%d", testID.Add(1)))
	if err := q.Setup(t.Context()); err != nil {
		t.Fatal(err)
	}
	return q
}

func consume(t *testing.T, q queue, h handler) *subscription {
	t.Helper()
	sub, err := q.Consume(t.Context(), h)
	if err != nil {
		t.Fatal(err)
	}
	return sub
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

func streamState(t *testing.T, q *natsQueue) jetstream.StreamState {
	t.Helper()
	s, err := q.js.Stream(t.Context(), q.stream)
	if err != nil {
		t.Fatal(err)
	}
	return s.CachedInfo().State
}

func queueLength(t *testing.T, q *natsQueue) uint64 {
	t.Helper()
	return streamState(t, q).Msgs
}

func postOrder(db *pgxpool.Pool, item, key string) *httptest.ResponseRecorder {
	mux := http.NewServeMux()
	registerAPI(mux, db)
	req := httptest.NewRequest(http.MethodPost, "/api/orders", strings.NewReader(`{"item": "`+item+`"}`))
	if key != "" {
		req.Header.Set("Idempotency-Key", key)
	}
	rec := httptest.NewRecorder()
	mux.ServeHTTP(rec, req)
	return rec
}

func createOrder(db *pgxpool.Pool) *httptest.ResponseRecorder {
	return postOrder(db, "book", "")
}

func decodeOrder(t *testing.T, rec *httptest.ResponseRecorder) order {
	t.Helper()
	if rec.Code != http.StatusCreated {
		t.Fatalf("status = %d, want %d", rec.Code, http.StatusCreated)
	}
	var o order
	if err := json.NewDecoder(rec.Body).Decode(&o); err != nil {
		t.Fatal(err)
	}
	return o
}

// createPublishedOrder stores an order and moves its event to the queue.
func createPublishedOrder(t *testing.T, db *pgxpool.Pool, q queue) order {
	t.Helper()
	created := decodeOrder(t, createOrder(db))
	if n, err := publishBatch(t.Context(), db, q.Publish); n != 1 || err != nil {
		t.Fatalf("publishBatch = %d, %v; want 1", n, err)
	}
	return created
}

func orderStatus(t *testing.T, db *pgxpool.Pool, id int64) string {
	t.Helper()
	var status string
	if err := db.QueryRow(t.Context(), `SELECT status FROM orders WHERE id = $1`, id).Scan(&status); err != nil {
		t.Fatal(err)
	}
	return status
}

func wantOrdersAndEvents(t *testing.T, db *pgxpool.Pool, wantOrders, wantEvents int) {
	t.Helper()
	orders, events := count(t, db, `SELECT count(*) FROM orders`), count(t, db, `SELECT count(*) FROM outbox`)
	if orders != wantOrders || events != wantEvents {
		t.Fatalf("%d orders, %d events, want %d and %d", orders, events, wantOrders, wantEvents)
	}
}

func TestQueueSetupIsSafeInConcurrentReplicas(t *testing.T) {
	// The stream does not exist yet, and every replica has its own connection.
	stream := fmt.Sprintf("test-%d", testID.Add(1))
	var wg sync.WaitGroup
	for range 12 {
		q := connectQueue(t, stream)
		wg.Go(func() {
			if err := q.Setup(t.Context()); err != nil {
				t.Error(err)
			}
		})
	}
	wg.Wait()
}

func TestListReportsErrorDuringExecution(t *testing.T) {
	db := newTestDB(t)
	mux := http.NewServeMux()
	registerAPI(mux, db)
	list := func() *httptest.ResponseRecorder {
		rec := httptest.NewRecorder()
		mux.ServeHTTP(rec, httptest.NewRequest(http.MethodGet, "/api/orders", nil))
		return rec
	}
	if rec := list(); rec.Code != http.StatusOK || strings.TrimSpace(rec.Body.String()) != "[]" {
		t.Fatalf("empty list: status %d, body %q, want 200 and []", rec.Code, rec.Body)
	}

	// The view accepts the query and fails only when it returns the rows.
	exec(t, db, `
		INSERT INTO orders (item) VALUES ('book');
		ALTER TABLE orders RENAME TO orders_table;
		CREATE FUNCTION broken() RETURNS text LANGUAGE plpgsql AS $$ BEGIN RAISE EXCEPTION 'broken'; END $$;
		CREATE VIEW orders AS SELECT id, broken() AS item, status, created_at FROM orders_table`)
	if rec := list(); rec.Code != http.StatusInternalServerError {
		t.Errorf("failed query: status %d, body %q, want 500", rec.Code, rec.Body)
	}
}

func TestOrderGoesFromAPIToWorker(t *testing.T) {
	db, q := newTestDB(t), newTestQueue(t)
	outbox(t, db, q)
	created := decodeOrder(t, createOrder(db))
	if created.Status != "pending" {
		t.Fatalf("status = %q, want pending", created.Status)
	}
	eventually(t, "event in the queue", func() bool { return queueLength(t, q) == 1 })

	sub := consume(t, q, processOrder(db, 0, logEvent))
	eventually(t, "order done", func() bool { return orderStatus(t, db, created.ID) == "done" })
	eventually(t, "queue empty", func() bool { return queueLength(t, q) == 0 })
	stop(t, sub)

	mux := http.NewServeMux()
	registerAPI(mux, db)
	rec := httptest.NewRecorder()
	mux.ServeHTTP(rec, httptest.NewRequest(http.MethodGet, "/api/orders", nil))
	var listed []order
	if err := json.NewDecoder(rec.Body).Decode(&listed); err != nil {
		t.Fatal(err)
	}
	if len(listed) != 1 || listed[0].ID != created.ID || listed[0].Status != "done" {
		t.Fatalf("GET = %+v, want the one processed order", listed)
	}
}
