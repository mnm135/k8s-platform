package main

import (
	"context"
	"log/slog"
	"os"
	"strconv"
	"time"

	"github.com/nats-io/nats.go"
	"github.com/nats-io/nats.go/jetstream"
)

const (
	consumerName = "worker"
	maxNakDelay  = time.Minute
)

type natsQueue struct {
	nc      *nats.Conn
	js      jetstream.JetStream
	stream  string
	ackWait time.Duration
}

func newNATSQueue(url, stream string) (*natsQueue, error) {
	nc, err := nats.Connect(url, natsOptions()...)
	if err != nil {
		return nil, err
	}
	js, err := jetstream.New(nc)
	if err != nil {
		nc.Close()
		return nil, err
	}
	return &natsQueue{nc: nc, js: js, stream: stream, ackWait: 30 * time.Second}, nil
}

func natsOptions() []nats.Option {
	opts := []nats.Option{
		nats.RetryOnFailedConnect(true), nats.MaxReconnects(-1),
		// Fail at once while disconnected: a buffered message would be sent later, next to the retry.
		nats.ReconnectBufSize(-1),
	}
	if user := os.Getenv("NATS_USER"); user != "" {
		opts = append(opts, nats.UserInfo(user, os.Getenv("NATS_PASSWORD")))
	}
	return opts
}

func (q *natsQueue) Setup(ctx context.Context) error {
	// WorkQueue retention: a message is removed once the worker acknowledges it,
	// so the number of pending messages is the queue length (used by KEDA).
	_, err := q.js.CreateOrUpdateStream(ctx, jetstream.StreamConfig{
		Name: q.stream, Subjects: []string{q.stream + ".>"},
		Retention: jetstream.WorkQueuePolicy, Storage: jetstream.FileStorage,
	})
	if err != nil {
		return err
	}
	_, err = q.js.CreateOrUpdateConsumer(ctx, q.stream, jetstream.ConsumerConfig{
		Durable: consumerName, AckPolicy: jetstream.AckExplicitPolicy, AckWait: q.ackWait,
	})
	return err
}

func (q *natsQueue) Connected() bool { return q.nc.IsConnected() }

func (q *natsQueue) Publish(ctx context.Context, orderID int64) error {
	_, err := q.js.Publish(ctx, q.stream+".created", []byte(strconv.FormatInt(orderID, 10)))
	return err
}

func (q *natsQueue) Consume(ctx context.Context, h handler) (subscription, error) {
	cons, err := q.js.Consumer(ctx, q.stream, consumerName)
	if err != nil {
		return nil, err
	}
	// A message in progress is finished after SIGTERM; Stop limits how long that takes.
	ctx = context.WithoutCancel(ctx)

	cc, err := cons.Consume(func(msg jetstream.Msg) {
		id, err := strconv.ParseInt(string(msg.Data()), 10, 64)
		if err != nil {
			slog.Error("bad message, dropping", "data", string(msg.Data()))
			ackLog(msg.Term(), "term", 0)
			return
		}
		if err := h(ctx, id); err != nil {
			slog.Error("processing failed, will be redelivered", "id", id, "err", err)
			ackLog(msg.NakWithDelay(nakDelay(msg)), "nak", id)
			return
		}
		ackLog(msg.Ack(), "ack", id)
	},
		// One message at a time: AckWait starts at delivery, so messages buffered behind a slow
		// one would time out and be processed twice, and new replicas could not take them over.
		jetstream.PullMaxMessages(1))
	if err != nil {
		return nil, err
	}
	return natsSubscription{cc}, nil
}

func (q *natsQueue) Close() {
	// Close does not wait for the last acknowledgements, so send them out first.
	if err := q.nc.FlushTimeout(5 * time.Second); err != nil {
		slog.Warn("nats flush failed", "err", err)
	}
	q.nc.Close()
}

type natsSubscription struct{ cc jetstream.ConsumeContext }

func (s natsSubscription) Stop(ctx context.Context) error {
	closed := s.cc.Closed()
	s.cc.Drain()
	select {
	case <-closed:
		return nil
	case <-ctx.Done():
		return ctx.Err()
	}
}

// nakDelay doubles from 1 s up to maxNakDelay with every delivery. There is no delivery
// limit on purpose: it would drop valid orders during a longer database outage.
func nakDelay(msg jetstream.Msg) time.Duration {
	meta, err := msg.Metadata()
	if err != nil {
		return maxNakDelay
	}
	return backoff(meta.NumDelivered)
}

func backoff(delivered uint64) time.Duration {
	if delivered > 6 {
		return maxNakDelay
	}
	return min(time.Second<<max(delivered, 1)>>1, maxNakDelay)
}

// ackLog logs a failed JetStream acknowledgement; the message is then redelivered after AckWait.
func ackLog(err error, op string, id int64) {
	if err != nil {
		slog.Warn("jetstream "+op+" failed", "id", id, "err", err)
	}
}
