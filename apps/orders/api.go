package main

import (
	"context"
	_ "embed"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"net/http"
	"strconv"
	"strings"
	"time"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"
)

const (
	maxBodyBytes = 16 << 10 // an order is one short text field
	maxKeyLength = 255
)

var errKeyReused = errors.New("this Idempotency-Key was already used for a different order")

//go:embed index.html
var indexHTML []byte

type order struct {
	ID        int64     `json:"id"`
	Item      string    `json:"item"`
	Status    string    `json:"status"`
	CreatedAt time.Time `json:"created_at"`
}

func registerAPI(mux *http.ServeMux, db *pgxpool.Pool, wake chan<- struct{}) {
	mux.HandleFunc("GET /{$}", func(w http.ResponseWriter, _ *http.Request) {
		w.Header().Set("Content-Type", "text/html; charset=utf-8")
		w.Write(indexHTML)
	})
	mux.HandleFunc("GET /api/orders", instrument("list", listHandler(db)))
	mux.HandleFunc("POST /api/orders", instrument("create", createHandler(db, wake)))
}

func listHandler(db *pgxpool.Pool) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		rows, err := db.Query(r.Context(), `SELECT id, item, status, created_at FROM orders ORDER BY id DESC LIMIT 20`)
		if err != nil {
			httpError(w, err)
			return
		}
		orders, err := pgx.CollectRows(rows, pgx.RowToStructByPos[order])
		if err != nil {
			httpError(w, err)
			return
		}
		writeJSON(w, http.StatusOK, orders)
	}
}

// createHandler signals wake after storing an order, so its event does not wait for the next poll.
func createHandler(db *pgxpool.Pool, wake chan<- struct{}) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		key, err := idempotencyKey(r.Header)
		if err != nil {
			http.Error(w, err.Error(), http.StatusBadRequest)
			return
		}
		body, err := io.ReadAll(http.MaxBytesReader(w, r.Body, maxBodyBytes))
		if tooLarge := new(http.MaxBytesError); errors.As(err, &tooLarge) {
			http.Error(w, "body too large", http.StatusRequestEntityTooLarge)
			return
		}
		if err != nil {
			http.Error(w, "cannot read the body", http.StatusBadRequest)
			return
		}
		var in struct {
			Item string `json:"item"`
		}
		if err := json.Unmarshal(body, &in); err != nil || strings.TrimSpace(in.Item) == "" {
			http.Error(w, `expected JSON body {"item": "..."}`, http.StatusBadRequest)
			return
		}
		if strings.ContainsRune(in.Item, 0) { // PostgreSQL cannot store it in TEXT
			http.Error(w, "item must not contain the NUL character", http.StatusBadRequest)
			return
		}
		o, replayed, err := storeOrder(r.Context(), db, in.Item, key)
		if errors.Is(err, errKeyReused) {
			http.Error(w, err.Error(), http.StatusUnprocessableEntity)
			return
		}
		if err != nil {
			httpError(w, err)
			return
		}
		if replayed {
			w.Header().Set("Idempotent-Replayed", "true")
		} else {
			slog.Info("order stored", "id", o.ID)
			select {
			case wake <- struct{}{}:
			default:
			}
		}
		writeJSON(w, http.StatusCreated, o)
	}
}

// idempotencyKey returns nil when the client sent no key.
func idempotencyKey(h http.Header) (*string, error) {
	values := h.Values("Idempotency-Key")
	if len(values) == 0 {
		return nil, nil
	}
	key := values[0]
	printable := !strings.ContainsFunc(key, func(c rune) bool { return c < '!' || c > '~' })
	if len(values) > 1 || key == "" || len(key) > maxKeyLength || !printable {
		return nil, fmt.Errorf("expected one Idempotency-Key of 1 to %d printable ASCII characters without spaces", maxKeyLength)
	}
	return &key, nil
}

// storeOrder writes the order and its event in one transaction: there is never one without the
// other. For a key that is already stored it returns the existing order and replayed = true.
func storeOrder(ctx context.Context, db *pgxpool.Pool, item string, key *string) (o order, replayed bool, err error) {
	err = pgx.BeginFunc(ctx, db, func(tx pgx.Tx) error {
		// Waits for a concurrent transaction with the same key, so the SELECT below sees its order.
		err := tx.QueryRow(ctx, `INSERT INTO orders (item, idempotency_key) VALUES ($1, $2)
			ON CONFLICT (idempotency_key) DO NOTHING RETURNING id, item, status, created_at`, item, key).
			Scan(&o.ID, &o.Item, &o.Status, &o.CreatedAt)
		if errors.Is(err, pgx.ErrNoRows) {
			replayed = true
			err = tx.QueryRow(ctx, `SELECT id, item, status, created_at FROM orders WHERE idempotency_key = $1`, key).
				Scan(&o.ID, &o.Item, &o.Status, &o.CreatedAt)
			if err == nil && o.Item != item {
				return errKeyReused
			}
			return err
		}
		if err != nil {
			return err
		}
		_, err = tx.Exec(ctx, `INSERT INTO outbox (order_id) VALUES ($1)`, o.ID)
		return err
	})
	return o, replayed, err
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
