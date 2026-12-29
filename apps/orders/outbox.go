package main

import (
	"context"
	"log/slog"
	"time"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"
)

const (
	outboxBatch   = 100
	outboxPoll    = time.Second
	outboxMetrics = 10 * time.Second

	outboxSetupTime = 5 * time.Second
	outboxBatchTime = 10 * time.Second
	// Sending stops this long before the end of the batch, to delete the confirmed events and
	// commit. Without it a slow queue or database would roll back every batch and send it again.
	outboxCommitTime = 3 * time.Second
)

// outboxPublisher moves events from the outbox table to the queue. It runs in every API
// replica: the worker is scaled to zero when the queue is empty.
type outboxPublisher struct {
	db     *pgxpool.Pool
	q      queue
	wake   chan struct{}
	cancel context.CancelFunc
	done   chan struct{}
}

func startOutbox(ctx context.Context, db *pgxpool.Pool, q queue, wake chan struct{}) *outboxPublisher {
	ctx, cancel := context.WithCancel(ctx)
	p := &outboxPublisher{db: db, q: q, wake: wake, cancel: cancel, done: make(chan struct{})}
	go p.run(ctx)
	return p
}

// Stop waits for the batch in progress. Events left in the table are published by another
// replica or after the next start.
func (p *outboxPublisher) Stop(ctx context.Context) error {
	p.cancel()
	select {
	case <-p.done:
		return nil
	case <-ctx.Done():
		return ctx.Err()
	}
}

func (p *outboxPublisher) run(ctx context.Context) {
	defer close(p.done)
	poll := time.NewTicker(outboxPoll)
	defer poll.Stop()

	var queueReady, failing bool
	var measured time.Time
	for ctx.Err() == nil {
		published, err := p.publish(ctx, &queueReady)
		switch {
		case err != nil && !failing:
			slog.Warn("outbox not published, orders are kept in the database", "err", err)
		case err == nil && failing:
			slog.Info("outbox is published again")
		}
		failing = err != nil

		if time.Since(measured) >= outboxMetrics {
			measured = time.Now()
			if err := measureOutbox(ctx, p.db); err != nil && ctx.Err() == nil {
				slog.Warn("outbox metrics not updated", "err", err)
			}
		}
		if err == nil && published > 0 {
			continue
		}
		select {
		case <-ctx.Done():
		case <-p.wake:
		case <-poll.C:
		}
	}
}

func (p *outboxPublisher) publish(ctx context.Context, queueReady *bool) (int, error) {
	if !*queueReady {
		setupCtx, cancel := context.WithTimeout(ctx, outboxSetupTime)
		defer cancel()
		if err := p.q.Setup(setupCtx); err != nil {
			return 0, err
		}
		*queueReady = true
	}
	// A batch in progress is finished after SIGTERM, so its events are not sent twice.
	n, err := publishBatch(context.WithoutCancel(ctx), p.db, p.q.Publish)
	if err != nil {
		*queueReady = false // the queue may come back without the stream
	}
	return n, err
}

// publishBatch sends the oldest events and deletes them in the same transaction. SKIP LOCKED
// gives every replica different rows. A crash between sending and the commit sends an event
// again, so delivery is at least once.
func publishBatch(ctx context.Context, db *pgxpool.Pool, publish func(ctx context.Context, orderID int64) error) (int, error) {
	ctx, cancel := context.WithTimeout(ctx, outboxBatchTime)
	defer cancel()
	deadline, _ := ctx.Deadline()
	sendCtx, cancelSend := context.WithDeadline(ctx, deadline.Add(-outboxCommitTime))
	defer cancelSend()

	var sent []int64
	var publishErr error
	err := pgx.BeginFunc(ctx, db, func(tx pgx.Tx) error {
		type event struct{ ID, OrderID int64 }
		rows, err := tx.Query(ctx, `SELECT id, order_id FROM outbox ORDER BY id LIMIT $1 FOR UPDATE SKIP LOCKED`, outboxBatch)
		if err != nil {
			return err
		}
		events, err := pgx.CollectRows(rows, pgx.RowToStructByPos[event])
		if err != nil {
			return err
		}
		for _, e := range events {
			if publishErr = sendCtx.Err(); publishErr != nil {
				break
			}
			if publishErr = publish(sendCtx, e.OrderID); publishErr != nil {
				break // commit what was sent before the failure
			}
			sent = append(sent, e.ID)
		}
		if len(sent) > 0 && sendCtx.Err() != nil {
			publishErr = nil // slow, not down: the rest goes in the next batch
		}
		if len(sent) == 0 {
			return nil
		}
		_, err = tx.Exec(ctx, `DELETE FROM outbox WHERE id = ANY($1)`, sent)
		return err
	})
	if err != nil {
		return 0, err
	}
	return len(sent), publishErr
}

func measureOutbox(ctx context.Context, db *pgxpool.Pool) error {
	var pending, oldest float64
	err := db.QueryRow(ctx, `SELECT count(*), coalesce(extract(epoch FROM now() - min(created_at)), 0) FROM outbox`).
		Scan(&pending, &oldest)
	if err != nil {
		return err
	}
	outboxPending.Set(pending)
	outboxOldest.Set(oldest)
	return nil
}
