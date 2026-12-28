// orders is a deliberately small event-driven service used to exercise the platform.
//
//	MODE=api     HTTP API + web page: stores an order and its event in Postgres,
//	             publishes the events to the queue
//	MODE=worker  consumes events from the queue and marks orders as done
//	MODE=migrate applies the database migrations and exits
//	MODE=roles   creates the database users of the migrations and of the app, and exits
//
// QUEUE_DRIVER selects NATS JetStream (nats, the default) or Amazon SQS (sqs).
// EVENT_BUS is the EventBridge bus for finished orders; without it the worker only logs them.
//
// The API and the worker expose /healthz (liveness), /readyz (readiness) and /metrics (Prometheus).
package main

import (
	"context"
	"errors"
	"fmt"
	"log/slog"
	"net/http"
	"os"
	"os/signal"
	"sync/atomic"
	"syscall"
	"time"

	"github.com/jackc/pgx/v5/pgxpool"
	"github.com/prometheus/client_golang/prometheus/promhttp"
)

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
	mode := env("MODE", "api")
	switch mode {
	case "migrate":
		cfg, err := dbConfig("DATABASE_URL")
		if err != nil {
			return err
		}
		if err := migrateUp(ctx, cfg.ConnString(), embedded); err != nil {
			return err
		}
		return grantAppAccess(ctx, cfg.ConnString())
	case "roles":
		return runRoles(ctx)
	case "api", "worker":
	default:
		return errors.New("MODE must be api, worker, migrate or roles")
	}

	db, err := newPool(ctx)
	if err != nil {
		return err
	}
	defer db.Close()

	q, err := newQueue(ctx)
	if err != nil {
		return err
	}
	defer q.Close()

	work, err := time.ParseDuration(env("WORK_DURATION", "2s"))
	if err != nil {
		return err
	}
	if work >= processTime {
		return fmt.Errorf("WORK_DURATION must be shorter than %s", processTime)
	}

	var publish publisher
	if mode == "worker" {
		if publish, err = newPublisher(ctx, os.Getenv("EVENT_BUS")); err != nil {
			return err
		}
	}

	// The server starts before the dependencies are reachable: liveness must not depend on
	// them, or an outage of the database would restart every pod. Readiness reports them.
	var ready atomic.Bool
	wake := make(chan struct{}, 1)
	mux := http.NewServeMux()
	mux.HandleFunc("GET /healthz", func(w http.ResponseWriter, _ *http.Request) { w.Write([]byte("ok")) })
	// Only the worker needs the queue to be ready. The API accepts orders without it, and the
	// outbox keeps their events.
	queueOK := q.Connected
	if mode == "api" {
		queueOK = func() bool { return true }
	}
	mux.HandleFunc("GET /readyz", readyz(&ready, db, queueOK))
	mux.Handle("GET /metrics", promhttp.Handler())

	if mode == "api" {
		registerAPI(mux, db, wake)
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

	// The schema is created by MODE=migrate, the queue idempotently by every worker and by the outbox.
	for !ready.Load() {
		err := checkSchema(ctx, db)
		if err == nil && mode == "worker" {
			err = q.Setup(ctx)
		}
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
	if mode == "api" {
		sub = startOutbox(ctx, db, q, wake)
	} else if sub, err = q.Consume(ctx, withTimeout(processOrder(db, work, publish), processTime)); err != nil {
		return err
	}

	select {
	case <-ctx.Done():
		return shutdown(srv, sub)
	case err := <-serveErr:
		return err
	}
}

// shutdown waits for requests and for the messages in progress, so that run closes the
// database and queue connections only when nothing uses them any more.
func shutdown(srv *http.Server, sub subscription) error {
	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()
	if sub != nil {
		if err := sub.Stop(ctx); err != nil {
			slog.Warn("still busy, unfinished messages will be delivered again", "err", err)
		}
	}
	if err := srv.Shutdown(ctx); err != nil {
		slog.Warn("graceful shutdown failed", "err", err)
	}
	return nil
}

func readyz(ready *atomic.Bool, db *pgxpool.Pool, queueOK func() bool) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		if !ready.Load() || !queueOK() || db.Ping(r.Context()) != nil {
			http.Error(w, "dependencies not ready", http.StatusServiceUnavailable)
			return
		}
		w.Write([]byte("ok"))
	}
}

func env(key, def string) string {
	if v := os.Getenv(key); v != "" {
		return v
	}
	return def
}
