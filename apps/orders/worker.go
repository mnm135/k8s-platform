package main

import (
	"context"
	"errors"
	"log/slog"
	"time"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"
)

// processTime limits one attempt. With the call that confirms or returns the message it has to
// fit in the 30 s after which both queues deliver the message again.
const processTime = 10 * time.Second

// withTimeout also cancels a statement that waits for a lock, so attempts for the same order
// do not pile up and shutdown gets its connection back.
func withTimeout(h handler, d time.Duration) handler {
	return func(ctx context.Context, id int64) error {
		ctx, cancel := context.WithTimeout(ctx, d)
		defer cancel()
		return h(ctx, id)
	}
}

// processOrder may run more than once for the same order. The status condition keeps a
// repeated delivery out of the metrics.
func processOrder(db *pgxpool.Pool, work time.Duration) handler {
	return func(ctx context.Context, id int64) error {
		select { // simulated processing
		case <-time.After(work):
		case <-ctx.Done():
			return ctx.Err()
		}
		var seconds float64
		err := db.QueryRow(ctx, `UPDATE orders SET status = 'done', updated_at = now() WHERE id = $1 AND status <> 'done'
			RETURNING extract(epoch FROM now() - created_at)::float8`, id).Scan(&seconds)
		if errors.Is(err, pgx.ErrNoRows) {
			slog.Info("order already processed or missing", "id", id)
			return nil
		}
		if err != nil {
			return err
		}
		ordersProcessed.Inc()
		orderCompletion.Observe(seconds)
		slog.Info("order processed", "id", id, "seconds", seconds)
		return nil
	}
}
