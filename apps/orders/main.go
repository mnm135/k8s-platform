// orders is a deliberately small event-driven service used to exercise the platform.
//
//	MODE=api     HTTP API + web page: stores an order in Postgres, publishes an event to NATS
//	MODE=worker  consumes events from NATS JetStream and marks orders as done
//
// Both modes expose /healthz (liveness), /readyz (readiness) and /metrics (Prometheus).
package main

import (
	"context"
	"errors"
	"log/slog"
	"net/http"
	"os"
	"os/signal"
	"sync/atomic"
	"syscall"
	"time"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"
	"github.com/nats-io/nats.go"
	"github.com/prometheus/client_golang/prometheus/promhttp"
)

const schema = `CREATE TABLE IF NOT EXISTS orders (
		id         BIGSERIAL PRIMARY KEY,
		item       TEXT        NOT NULL,
		status     TEXT        NOT NULL DEFAULT 'pending',
		created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
		updated_at TIMESTAMPTZ NOT NULL DEFAULT now())`

func main() {
	slog.SetDefault(slog.New(slog.NewJSONHandler(os.Stdout, nil)))
	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer stop()

	if err := run(ctx); err != nil {
		slog.Error("exit", "err", err)
		os.Exit(1)
	}
}

func run(ctx context.Context) error {
	db, err := pgxpool.New(ctx, os.Getenv("DATABASE_URL"))
	if err != nil {
		return err
	}
	defer db.Close()

	q, err := newNATSQueue(env("NATS_URL", nats.DefaultURL), env("NATS_STREAM", "orders"))
	if err != nil {
		return err
	}
	defer q.Close()

	mode := env("MODE", "api")
	if mode != "api" && mode != "worker" {
		return errors.New("MODE must be api or worker")
	}
	work, err := time.ParseDuration(env("WORK_DURATION", "2s"))
	if err != nil {
		return err
	}

	// The server starts before the dependencies are reachable: liveness must not depend on
	// them, or an outage of the database would restart every pod. Readiness reports them.
	var ready atomic.Bool
	mux := http.NewServeMux()
	mux.HandleFunc("GET /healthz", func(w http.ResponseWriter, _ *http.Request) { w.Write([]byte("ok")) })
	mux.HandleFunc("GET /readyz", readyz(&ready, db, q))
	mux.Handle("GET /metrics", promhttp.Handler())

	if mode == "api" {
		registerAPI(mux, db, q)
	}

	srv := &http.Server{
		Addr: ":8080", Handler: mux,
		ReadHeaderTimeout: 5 * time.Second,
		ReadTimeout:       10 * time.Second,
		// Longer than Envoy keeps idle upstream connections (1 h), so the proxy closes them
		// first and never sends a request on a connection that is just being closed here.
		IdleTimeout: 75 * time.Minute,
	}
	serveErr := make(chan error, 1)
	go func() { serveErr <- srv.ListenAndServe() }()
	slog.Info("listening", "mode", mode, "addr", srv.Addr)

	// Schema and queue are created idempotently by every replica; retry until both are reachable.
	for !ready.Load() {
		err := setup(ctx, db, q)
		if err == nil {
			ready.Store(true)
			break
		}
		slog.Warn("waiting for dependencies", "err", err)
		select {
		case <-ctx.Done():
			return shutdown(srv, nil)
		case err := <-serveErr:
			return err
		case <-time.After(3 * time.Second):
		}
	}

	var sub subscription
	if mode == "worker" {
		if sub, err = q.Consume(ctx, processOrder(db, work)); err != nil {
			return err
		}
	}

	select {
	case <-ctx.Done():
		return shutdown(srv, sub)
	case err := <-serveErr:
		return err
	}
}

// shutdown waits for requests and for the message in progress, so that run closes the
// database and queue connections only when nothing uses them any more.
func shutdown(srv *http.Server, sub subscription) error {
	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()
	if sub != nil {
		if err := sub.Stop(ctx); err != nil {
			slog.Warn("worker still busy, the message will be redelivered", "err", err)
		}
	}
	if err := srv.Shutdown(ctx); err != nil {
		slog.Warn("graceful shutdown failed", "err", err)
	}
	return nil
}

func readyz(ready *atomic.Bool, db *pgxpool.Pool, q queue) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		if !ready.Load() || !q.Connected() || db.Ping(r.Context()) != nil {
			http.Error(w, "dependencies not ready", http.StatusServiceUnavailable)
			return
		}
		w.Write([]byte("ok"))
	}
}

func setup(ctx context.Context, db *pgxpool.Pool, q queue) error {
	// CREATE TABLE IF NOT EXISTS is not safe when several replicas run it at once, so the
	// schema change runs in a transaction holding an advisory lock (released on commit).
	err := pgx.BeginFunc(ctx, db, func(tx pgx.Tx) error {
		if _, err := tx.Exec(ctx, `SELECT pg_advisory_xact_lock(hashtext('orders-schema'))`); err != nil {
			return err
		}
		_, err := tx.Exec(ctx, schema)
		return err
	})
	if err != nil {
		return err
	}
	return q.Setup(ctx)
}

func env(key, def string) string {
	if v := os.Getenv(key); v != "" {
		return v
	}
	return def
}
