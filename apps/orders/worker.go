package main

import (
	"context"
	"errors"
	"fmt"
	"log/slog"
	"os"
	"time"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"
)

// processTime limits one attempt. With the call that confirms or returns the message it has to
// fit in the 30 s after which both queues deliver the message again.
const processTime = 10 * time.Second

// newWorker reads the configuration of MODE=worker and returns the handler of its messages.
func newWorker(ctx context.Context, db *pgxpool.Pool) (handler, error) {
	work, err := time.ParseDuration(env("WORK_DURATION", "2s"))
	if err != nil {
		return nil, err
	}
	if work >= processTime {
		return nil, fmt.Errorf("WORK_DURATION must be shorter than %s", processTime)
	}
	publish, err := newPublisher(ctx, os.Getenv("EVENT_BUS"))
	if err != nil {
		return nil, err
	}
	return withTimeout(processOrder(db, work, publish), processTime), nil
}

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
// repeated delivery out of the metrics. The event is sent again every time: the previous
// attempt may have failed after the update and before the event.
func processOrder(db *pgxpool.Pool, work time.Duration, publish publisher) handler {
	return func(ctx context.Context, id int64) error {
		select { // simulated processing
		case <-time.After(work):
		case <-ctx.Done():
			return ctx.Err()
		}
		o := completedOrder{OrderID: id}
		var seconds float64
		err := db.QueryRow(ctx, `UPDATE orders SET status = 'done', updated_at = now() WHERE id = $1 AND status <> 'done'
			RETURNING item, updated_at, extract(epoch FROM now() - created_at)::float8`, id).
			Scan(&o.Item, &o.CompletedAt, &seconds)
		switch {
		case err == nil:
			ordersProcessed.Inc()
			orderCompletion.Observe(seconds)
			slog.Info("order processed", "id", id, "seconds", seconds)
		case errors.Is(err, pgx.ErrNoRows):
			err = db.QueryRow(ctx, `SELECT item, updated_at FROM orders WHERE id = $1`, id).Scan(&o.Item, &o.CompletedAt)
			if errors.Is(err, pgx.ErrNoRows) {
				slog.Warn("order is missing", "id", id)
				return nil
			}
			if err != nil {
				return err
			}
			slog.Info("order already processed", "id", id)
		default:
			return err
		}
		return publish(ctx, o)
	}
}
