// orders is a deliberately small event-driven service used to exercise the platform.
//
//	MODE=api     HTTP API + web page: stores an order in Postgres, publishes an event to NATS
//	MODE=worker  consumes events from NATS JetStream and marks orders as done
//
// Both modes expose /healthz (liveness), /readyz (readiness) and /metrics (Prometheus).
package main

import (
	"context"
	_ "embed"
	"encoding/json"
	"errors"
	"log/slog"
	"net/http"
	"os"
	"os/signal"
	"strconv"
	"syscall"
	"time"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"
	"github.com/nats-io/nats.go"
	"github.com/nats-io/nats.go/jetstream"
	"github.com/prometheus/client_golang/prometheus"
	"github.com/prometheus/client_golang/prometheus/promauto"
	"github.com/prometheus/client_golang/prometheus/promhttp"
)

//go:embed index.html
var indexHTML []byte

var (
	streamName = env("NATS_STREAM", "orders")
	subject    = streamName + ".created"
)

const (
	consumer = "worker"
	schema   = `CREATE TABLE IF NOT EXISTS orders (
		id         BIGSERIAL PRIMARY KEY,
		item       TEXT        NOT NULL,
		status     TEXT        NOT NULL DEFAULT 'pending',
		created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
		updated_at TIMESTAMPTZ NOT NULL DEFAULT now())`
)

var consumerConfig = jetstream.ConsumerConfig{
	Durable: consumer, AckPolicy: jetstream.AckExplicitPolicy, AckWait: 30 * time.Second,
}

var (
	httpRequests = promauto.NewCounterVec(prometheus.CounterOpts{
		Name: "http_requests_total", Help: "HTTP requests by handler and status code.",
	}, []string{"handler", "code"})
	httpDuration = promauto.NewHistogramVec(prometheus.HistogramOpts{
		Name: "http_request_duration_seconds", Help: "HTTP request latency by handler.",
	}, []string{"handler"})
	ordersProcessed = promauto.NewCounter(prometheus.CounterOpts{
		Name: "orders_processed_total", Help: "Orders processed by the worker.",
	})
)

type order struct {
	ID        int64     `json:"id"`
	Item      string    `json:"item"`
	Status    string    `json:"status"`
	CreatedAt time.Time `json:"created_at"`
}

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

	nc, err := nats.Connect(env("NATS_URL", nats.DefaultURL), natsOptions()...)
	if err != nil {
		return err
	}
	defer func() {
		if err := nc.Drain(); err != nil {
			slog.Warn("nats drain failed", "err", err)
		}
	}()
	js, err := jetstream.New(nc)
	if err != nil {
		return err
	}

	// Schema and stream are created idempotently by every replica; retry until both are reachable.
	for {
		err = setup(ctx, db, js)
		if err == nil {
			break
		}
		slog.Warn("waiting for dependencies", "err", err)
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-time.After(3 * time.Second):
		}
	}

	mux := http.NewServeMux()
	mux.HandleFunc("GET /healthz", func(w http.ResponseWriter, _ *http.Request) { w.Write([]byte("ok")) })
	mux.HandleFunc("GET /readyz", func(w http.ResponseWriter, r *http.Request) {
		if err := db.Ping(r.Context()); err != nil || !nc.IsConnected() {
			http.Error(w, "dependencies not ready", http.StatusServiceUnavailable)
			return
		}
		w.Write([]byte("ok"))
	})
	mux.Handle("GET /metrics", promhttp.Handler())

	mode := env("MODE", "api")
	switch mode {
	case "api":
		registerAPI(mux, db, js)
	case "worker":
		cc, err := startWorker(ctx, db, js)
		if err != nil {
			return err
		}
		defer cc.Stop()
	default:
		return errors.New("MODE must be api or worker")
	}

	srv := &http.Server{Addr: ":8080", Handler: mux, ReadHeaderTimeout: 5 * time.Second}
	go func() {
		<-ctx.Done()
		shutdown, cancel := context.WithTimeout(context.Background(), 10*time.Second)
		defer cancel()
		if err := srv.Shutdown(shutdown); err != nil {
			slog.Warn("graceful shutdown failed", "err", err)
		}
	}()
	slog.Info("listening", "mode", mode, "addr", srv.Addr)
	if err := srv.ListenAndServe(); !errors.Is(err, http.ErrServerClosed) {
		return err
	}
	return nil
}

func natsOptions() []nats.Option {
	opts := []nats.Option{nats.RetryOnFailedConnect(true), nats.MaxReconnects(-1)}
	if user := os.Getenv("NATS_USER"); user != "" {
		opts = append(opts, nats.UserInfo(user, os.Getenv("NATS_PASSWORD")))
	}
	return opts
}

func setup(ctx context.Context, db *pgxpool.Pool, js jetstream.JetStream) error {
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
	// WorkQueue retention: a message is removed once the worker acknowledges it,
	// so the number of pending messages is the queue length (used by KEDA later).
	_, err = js.CreateOrUpdateStream(ctx, jetstream.StreamConfig{
		Name: streamName, Subjects: []string{streamName + ".>"},
		Retention: jetstream.WorkQueuePolicy, Storage: jetstream.FileStorage,
	})
	if err != nil {
		return err
	}
	_, err = js.CreateOrUpdateConsumer(ctx, streamName, consumerConfig)
	return err
}

func registerAPI(mux *http.ServeMux, db *pgxpool.Pool, js jetstream.JetStream) {
	mux.HandleFunc("GET /{$}", func(w http.ResponseWriter, _ *http.Request) {
		w.Header().Set("Content-Type", "text/html; charset=utf-8")
		w.Write(indexHTML)
	})

	mux.HandleFunc("GET /orders", instrument("list", func(w http.ResponseWriter, r *http.Request) {
		rows, err := db.Query(r.Context(), `SELECT id, item, status, created_at FROM orders ORDER BY id DESC LIMIT 20`)
		if err != nil {
			httpError(w, err)
			return
		}
		defer rows.Close()
		orders := []order{}
		for rows.Next() {
			var o order
			if err := rows.Scan(&o.ID, &o.Item, &o.Status, &o.CreatedAt); err != nil {
				httpError(w, err)
				return
			}
			orders = append(orders, o)
		}
		writeJSON(w, http.StatusOK, orders)
	}))

	mux.HandleFunc("POST /orders", instrument("create", func(w http.ResponseWriter, r *http.Request) {
		var in struct {
			Item string `json:"item"`
		}
		if err := json.NewDecoder(r.Body).Decode(&in); err != nil || in.Item == "" {
			http.Error(w, `expected JSON body {"item": "..."}`, http.StatusBadRequest)
			return
		}
		o := order{Item: in.Item}
		err := db.QueryRow(r.Context(), `INSERT INTO orders (item) VALUES ($1) RETURNING id, status, created_at`, in.Item).
			Scan(&o.ID, &o.Status, &o.CreatedAt)
		if err != nil {
			httpError(w, err)
			return
		}
		if _, err := js.Publish(r.Context(), subject, []byte(strconv.FormatInt(o.ID, 10))); err != nil {
			httpError(w, err)
			return
		}
		writeJSON(w, http.StatusCreated, o)
	}))
}

func startWorker(ctx context.Context, db *pgxpool.Pool, js jetstream.JetStream) (jetstream.ConsumeContext, error) {
	cons, err := js.Consumer(ctx, streamName, consumer)
	if err != nil {
		return nil, err
	}
	work, _ := time.ParseDuration(env("WORK_DURATION", "2s"))

	return cons.Consume(func(msg jetstream.Msg) {
		id, err := strconv.ParseInt(string(msg.Data()), 10, 64)
		if err != nil {
			slog.Error("bad message, dropping", "data", string(msg.Data()))
			ackLog(msg.Term(), "term", 0)
			return
		}
		time.Sleep(work) // simulated processing
		if _, err := db.Exec(ctx, `UPDATE orders SET status = 'done', updated_at = now() WHERE id = $1`, id); err != nil {
			slog.Error("update failed, will be redelivered", "id", id, "err", err)
			ackLog(msg.Nak(), "nak", id)
			return
		}
		if err := msg.Ack(); err != nil {
			// The update is already committed; a lost ack only means a harmless redelivery.
			ackLog(err, "ack", id)
			return
		}
		ordersProcessed.Inc()
		slog.Info("order processed", "id", id)
	})
}

// ackLog logs a failed JetStream acknowledgement; the message is then redelivered after AckWait.
func ackLog(err error, op string, id int64) {
	if err != nil {
		slog.Warn("jetstream "+op+" failed", "id", id, "err", err)
	}
}

// instrument records request count and latency per handler and status code.
func instrument(name string, h http.HandlerFunc) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		start := time.Now()
		rec := &statusRecorder{ResponseWriter: w, code: http.StatusOK}
		h(rec, r)
		httpRequests.WithLabelValues(name, strconv.Itoa(rec.code)).Inc()
		httpDuration.WithLabelValues(name).Observe(time.Since(start).Seconds())
	}
}

type statusRecorder struct {
	http.ResponseWriter
	code int
}

func (s *statusRecorder) WriteHeader(code int) {
	s.code = code
	s.ResponseWriter.WriteHeader(code)
}

func writeJSON(w http.ResponseWriter, code int, v any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(code)
	json.NewEncoder(w).Encode(v)
}

func httpError(w http.ResponseWriter, err error) {
	slog.Error("request failed", "err", err)
	http.Error(w, "internal error", http.StatusInternalServerError)
}

func env(key, def string) string {
	if v := os.Getenv(key); v != "" {
		return v
	}
	return def
}
