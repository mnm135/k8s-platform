//go:build integration

package main

import (
	"context"
	"crypto/rand"
	"encoding/json"
	"errors"
	"fmt"
	"io/fs"
	"net/http"
	"net/http/httptest"
	"os"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"testing/fstest"
	"time"

	"github.com/golang-migrate/migrate/v4"
	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"
	"github.com/prometheus/client_golang/prometheus/testutil"
	dto "github.com/prometheus/client_model/go"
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
	os.Exit(func() int {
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
	}())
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

func createOrder(db *pgxpool.Pool, wake chan<- struct{}) *httptest.ResponseRecorder {
	mux := http.NewServeMux()
	registerAPI(mux, db, wake)
	rec := httptest.NewRecorder()
	mux.ServeHTTP(rec, httptest.NewRequest(http.MethodPost, "/api/orders", strings.NewReader(`{"item": "book"}`)))
	return rec
}

// createPublishedOrder stores an order and moves its event to the queue.
func createPublishedOrder(t *testing.T, db *pgxpool.Pool, q queue) {
	t.Helper()
	if rec := createOrder(db, nil); rec.Code != http.StatusCreated {
		t.Fatalf("POST: status = %d, want %d", rec.Code, http.StatusCreated)
	}
	if n, err := publishBatch(t.Context(), db, q.Publish); n != 1 || err != nil {
		t.Fatalf("publishBatch = %d, %v; want 1", n, err)
	}
}

func orderStatus(t *testing.T, db *pgxpool.Pool, id int64) string {
	t.Helper()
	var status string
	if err := db.QueryRow(t.Context(), `SELECT status FROM orders WHERE id = $1`, id).Scan(&status); err != nil {
		t.Fatal(err)
	}
	return status
}

func TestQueueSetupIsSafeInConcurrentReplicas(t *testing.T) {
	// The stream does not exist yet, and every replica has its own connection.
	stream := fmt.Sprintf("test-%d", testID.Add(1))
	var wg sync.WaitGroup
	for range 12 {
		q := connectQueue(t, natsURL, stream)
		wg.Go(func() {
			if err := q.Setup(t.Context()); err != nil {
				t.Error(err)
			}
		})
	}
	wg.Wait()
}

func schemaVersion(t *testing.T, db *pgxpool.Pool) (version int, dirty bool) {
	t.Helper()
	if err := db.QueryRow(t.Context(), `SELECT version, dirty FROM schema_migrations`).Scan(&version, &dirty); err != nil {
		t.Fatal(err)
	}
	return version, dirty
}

func migrations(files map[string]string) fs.FS {
	fsys := fstest.MapFS{}
	for name, sql := range files {
		fsys["migrations/"+name] = &fstest.MapFile{Data: []byte(sql)}
	}
	return fsys
}

// migrationsUpTo returns the real migrations up to the given version, as an older image had them.
func migrationsUpTo(t *testing.T, version int) fs.FS {
	t.Helper()
	entries, err := embedded.ReadDir("migrations")
	if err != nil {
		t.Fatal(err)
	}
	files := map[string]string{}
	for _, e := range entries[:version] {
		sql, err := embedded.ReadFile("migrations/" + e.Name())
		if err != nil {
			t.Fatal(err)
		}
		files[e.Name()] = string(sql)
	}
	return migrations(files)
}

func TestConcurrentMigrationsOnEmptyDatabase(t *testing.T) {
	db := newEmptyDB(t)
	var wg sync.WaitGroup
	for range 6 {
		wg.Go(func() {
			if err := migrateUp(t.Context(), db.Config().ConnString(), embedded); err != nil {
				t.Error(err)
			}
		})
	}
	wg.Wait()
	if err := checkSchema(t.Context(), db); err != nil {
		t.Fatal(err)
	}
}

func TestMigrationAdoptsTableFromBeforeMigrations(t *testing.T) {
	db := newEmptyDB(t)
	// The statement every replica ran at startup up to version 0.7.0.
	if _, err := db.Exec(t.Context(), `CREATE TABLE IF NOT EXISTS orders (
		id         BIGSERIAL PRIMARY KEY,
		item       TEXT        NOT NULL,
		status     TEXT        NOT NULL DEFAULT 'pending',
		created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
		updated_at TIMESTAMPTZ NOT NULL DEFAULT now())`); err != nil {
		t.Fatal(err)
	}
	if _, err := db.Exec(t.Context(), `INSERT INTO orders (item, status) VALUES ('old', 'pending'), ('old', 'done')`); err != nil {
		t.Fatal(err)
	}
	if err := migrateUp(t.Context(), db.Config().ConnString(), embedded); err != nil {
		t.Fatal(err)
	}
	if got := orderStatus(t, db, 1); got != "pending" {
		t.Fatalf("status of the old order = %q, want pending", got)
	}
	var orderID int64
	if err := db.QueryRow(t.Context(), `SELECT order_id FROM outbox`).Scan(&orderID); err != nil || orderID != 1 {
		t.Fatalf("event for order %d, %v; want order 1", orderID, err)
	}
	if n := count(t, db, `SELECT count(*) FROM outbox`); n != 1 {
		t.Fatalf("events = %d, want 1: only for the pending order", n)
	}
}

func TestOrderBetweenTriggerAndBackfillGetsOneEvent(t *testing.T) {
	db := newEmptyDB(t)
	if err := migrateUp(t.Context(), db.Config().ConnString(), migrationsUpTo(t, 2)); err != nil {
		t.Fatal(err)
	}
	if _, err := db.Exec(t.Context(), `INSERT INTO orders (item) VALUES ('old')`); err != nil {
		t.Fatal(err)
	}
	if err := migrateUp(t.Context(), db.Config().ConnString(), embedded); err != nil {
		t.Fatal(err)
	}
	if n := count(t, db, `SELECT count(*) FROM outbox`); n != 1 {
		t.Fatalf("events = %d, want 1", n)
	}
}

func TestFailedMigrationIsRolledBackAndBlocksTheNext(t *testing.T) {
	db := newEmptyDB(t)
	url := db.Config().ConnString()
	files := map[string]string{
		"000001_a.up.sql": `CREATE TABLE a (id INT);`,
		"000002_b.up.sql": `CREATE TABLE b (id INT); ALTER TABLE missing ADD COLUMN c INT;`,
	}
	if err := migrateUp(t.Context(), url, migrations(files)); err == nil {
		t.Fatal("a broken migration succeeded")
	}
	var leftover bool
	if err := db.QueryRow(t.Context(), `SELECT to_regclass('b') IS NOT NULL`).Scan(&leftover); err != nil {
		t.Fatal(err)
	}
	if version, dirty := schemaVersion(t, db); leftover || version != 2 || !dirty {
		t.Fatalf("leftover table: %t, version %d, dirty %t; want false, 2, true", leftover, version, dirty)
	}

	files["000002_b.up.sql"] = `CREATE TABLE b (id INT);`
	var dirtyErr migrate.ErrDirty
	if err := migrateUp(t.Context(), url, migrations(files)); !errors.As(err, &dirtyErr) {
		t.Fatalf("migrating a dirty database: %v, want ErrDirty", err)
	}
	// The recovery from docs/operations/orders-migrations.md.
	if _, err := db.Exec(t.Context(), `UPDATE schema_migrations SET version = 1, dirty = false`); err != nil {
		t.Fatal(err)
	}
	if err := migrateUp(t.Context(), url, migrations(files)); err != nil {
		t.Fatal(err)
	}
}

func TestRollbackKeepsNewerSchema(t *testing.T) {
	db := newEmptyDB(t)
	url := db.Config().ConnString()
	v1 := map[string]string{"000001_a.up.sql": `CREATE TABLE a (id INT);`}
	v2 := map[string]string{"000001_a.up.sql": v1["000001_a.up.sql"], "000002_b.up.sql": `CREATE TABLE b (id INT);`}
	if err := migrateUp(t.Context(), url, migrations(v2)); err != nil {
		t.Fatal(err)
	}
	// Dirty: the newer migration failed, so the old version is deployed again.
	for _, dirty := range []bool{false, true} {
		if _, err := db.Exec(t.Context(), `UPDATE schema_migrations SET dirty = $1`, dirty); err != nil {
			t.Fatal(err)
		}
		if err := migrateUp(t.Context(), url, migrations(v1)); err != nil {
			t.Errorf("rollback to v1, dirty %t: %v", dirty, err)
		}
		if version, got := schemaVersion(t, db); version != 2 || got != dirty {
			t.Errorf("schema after the rollback: version %d, dirty %t, want 2, %t", version, got, dirty)
		}
	}
}

func TestSchemaCheck(t *testing.T) {
	db := newEmptyDB(t)
	if err := checkSchema(t.Context(), db); err == nil {
		t.Fatal("a database without migrations passed")
	}
	if err := migrateUp(t.Context(), db.Config().ConnString(), embedded); err != nil {
		t.Fatal(err)
	}
	want, err := latestMigration(embedded)
	if err != nil {
		t.Fatal(err)
	}
	for _, tc := range []struct {
		version uint
		dirty   bool
		ok      bool
	}{
		{want - 1, false, false}, {want, true, false}, {want, false, true},
		{want + 1, false, true}, {want + 1, true, true},
	} {
		if _, err := db.Exec(t.Context(), `UPDATE schema_migrations SET version = $1, dirty = $2`, tc.version, tc.dirty); err != nil {
			t.Fatal(err)
		}
		if err := checkSchema(t.Context(), db); (err == nil) != tc.ok {
			t.Errorf("version %d, dirty %t: %v, want ok = %t", tc.version, tc.dirty, err, tc.ok)
		}
	}
}

func TestListReportsErrorDuringExecution(t *testing.T) {
	db := newTestDB(t)
	mux := http.NewServeMux()
	registerAPI(mux, db, make(chan struct{}, 1))
	list := func() *httptest.ResponseRecorder {
		rec := httptest.NewRecorder()
		mux.ServeHTTP(rec, httptest.NewRequest(http.MethodGet, "/api/orders", nil))
		return rec
	}
	if rec := list(); rec.Code != http.StatusOK || strings.TrimSpace(rec.Body.String()) != "[]" {
		t.Fatalf("empty list: status %d, body %q, want 200 and []", rec.Code, rec.Body)
	}

	// The view accepts the query and fails only when it returns the rows.
	if _, err := db.Exec(t.Context(), `
		INSERT INTO orders (item) VALUES ('book');
		ALTER TABLE orders RENAME TO orders_table;
		CREATE FUNCTION broken() RETURNS text LANGUAGE plpgsql AS $$ BEGIN RAISE EXCEPTION 'broken'; END $$;
		CREATE VIEW orders AS SELECT id, broken() AS item, status, created_at FROM orders_table`); err != nil {
		t.Fatal(err)
	}
	if rec := list(); rec.Code != http.StatusInternalServerError {
		t.Errorf("failed query: status %d, body %q, want 500", rec.Code, rec.Body)
	}
}

func TestOrderGoesFromAPIToWorker(t *testing.T) {
	db, q := newTestDB(t), newTestQueue(t)
	wake := outbox(t, db, q)
	rec := createOrder(db, wake)
	if rec.Code != http.StatusCreated {
		t.Fatalf("POST: status = %d, want %d", rec.Code, http.StatusCreated)
	}
	var created order
	if err := json.NewDecoder(rec.Body).Decode(&created); err != nil {
		t.Fatal(err)
	}
	if created.Status != "pending" {
		t.Fatalf("status = %q, want pending", created.Status)
	}
	eventually(t, "event in the queue", func() bool { return queueLength(t, q) == 1 })

	sub := consume(t, q, processOrder(db, 0, logEvent))
	eventually(t, "order done", func() bool { return orderStatus(t, db, created.ID) == "done" })
	eventually(t, "queue empty", func() bool { return queueLength(t, q) == 0 })
	stop(t, sub)

	mux := http.NewServeMux()
	registerAPI(mux, db, wake)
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
	createPublishedOrder(t, db, q)
	if err := q.Publish(t.Context(), 1); err != nil {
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

func TestAttemptWaitingForLockIsCancelled(t *testing.T) {
	db := newTestDB(t)
	if rec := createOrder(db, nil); rec.Code != http.StatusCreated {
		t.Fatalf("POST: status = %d", rec.Code)
	}
	tx, err := db.Begin(t.Context())
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = tx.Rollback(context.Background()) }()
	if _, err := tx.Exec(t.Context(), `SELECT FROM orders WHERE id = 1 FOR UPDATE`); err != nil {
		t.Fatal(err)
	}
	h := withTimeout(processOrder(db, 0, logEvent), 500*time.Millisecond)
	if err := h(t.Context(), 1); !errors.Is(err, context.DeadlineExceeded) {
		t.Fatalf("locked order: %v, want a timeout", err)
	}
	eventually(t, "no statement waits in the database", func() bool {
		return count(t, db, `SELECT count(*) FROM pg_stat_activity WHERE datname = current_database() AND wait_event_type = 'Lock'`) == 0
	})
	if err := tx.Rollback(t.Context()); err != nil {
		t.Fatal(err)
	}
	if err := h(t.Context(), 1); err != nil || orderStatus(t, db, 1) != "done" {
		t.Fatalf("after the lock: %v", err)
	}
}

func TestWorkerCrashAfterUpdateBeforeAck(t *testing.T) {
	db, q := newTestDB(t), newTestQueue(t)
	createPublishedOrder(t, db, q)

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
	if got := orderStatus(t, db, 1); got != "done" {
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
	if redelivered.Load() != 1 || orderStatus(t, db, 1) != "done" {
		t.Fatalf("redelivered %d times, status %q", redelivered.Load(), orderStatus(t, db, 1))
	}
}

func TestEventIsSentAgainAfterFailure(t *testing.T) {
	db, q := newTestDB(t), newTestQueue(t)
	createPublishedOrder(t, db, q)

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
	if first.OrderID != 1 || first.Item == "" || first.CompletedAt.IsZero() {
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
