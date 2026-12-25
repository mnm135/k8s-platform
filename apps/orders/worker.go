package main

import (
	"context"
	"log/slog"
	"time"

	"github.com/jackc/pgx/v5/pgxpool"
)

// processOrder may run more than once for the same order. The status condition keeps a
// repeated delivery out of the metric.
func processOrder(db *pgxpool.Pool, work time.Duration) handler {
	return func(ctx context.Context, id int64) error {
		time.Sleep(work) // simulated processing
		tag, err := db.Exec(ctx, `UPDATE orders SET status = 'done', updated_at = now() WHERE id = $1 AND status <> 'done'`, id)
		if err != nil {
			return err
		}
		if tag.RowsAffected() == 0 {
			slog.Info("order already processed or missing", "id", id)
			return nil
		}
		ordersProcessed.Inc()
		slog.Info("order processed", "id", id)
		return nil
	}
}
