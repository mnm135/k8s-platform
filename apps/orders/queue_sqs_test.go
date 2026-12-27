package main

import (
	"context"
	"errors"
	"strconv"
	"sync"
	"sync/atomic"
	"testing"
	"testing/synctest"
	"time"

	"github.com/aws/aws-sdk-go-v2/aws"
	"github.com/aws/aws-sdk-go-v2/service/sqs"
	"github.com/aws/aws-sdk-go-v2/service/sqs/types"
)

const maxReceiveCount = 10

type fakeMessage struct {
	body      string
	receives  int
	visibleAt time.Time
}

// fakeSQS models the parts of SQS the driver depends on: visibility, the receive count, long
// polling and the redrive policy. The tests run in synctest bubbles, so its clock is virtual.
type fakeSQS struct {
	mu       sync.Mutex
	messages map[string]*fakeMessage
	dlq      []string
	deadAt   time.Time
	nextID   int
	down     bool
}

var errSQSDown = errors.New("sqs is down")

func newFakeSQS(bodies ...string) *fakeSQS {
	f := &fakeSQS{messages: map[string]*fakeMessage{}}
	for _, b := range bodies {
		f.add(b)
	}
	return f
}

func (f *fakeSQS) add(body string) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.nextID++
	f.messages[strconv.Itoa(f.nextID)] = &fakeMessage{body: body, visibleAt: time.Now()}
}

func (f *fakeSQS) setDown(down bool) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.down = down
}

func (f *fakeSQS) counts() (queued, dead int) {
	f.mu.Lock()
	defer f.mu.Unlock()
	return len(f.messages), len(f.dlq)
}

func (f *fakeSQS) GetQueueUrl(_ context.Context, in *sqs.GetQueueUrlInput, _ ...func(*sqs.Options)) (*sqs.GetQueueUrlOutput, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	if f.down {
		return nil, errSQSDown
	}
	return &sqs.GetQueueUrlOutput{QueueUrl: aws.String("https://sqs.test/" + *in.QueueName)}, nil
}

func (f *fakeSQS) SendMessage(_ context.Context, in *sqs.SendMessageInput, _ ...func(*sqs.Options)) (*sqs.SendMessageOutput, error) {
	f.add(*in.MessageBody)
	return &sqs.SendMessageOutput{}, nil
}

func (f *fakeSQS) ReceiveMessage(ctx context.Context, in *sqs.ReceiveMessageInput, _ ...func(*sqs.Options)) (*sqs.ReceiveMessageOutput, error) {
	for deadline := time.Now().Add(time.Duration(in.WaitTimeSeconds) * time.Second); ; {
		m, err := f.take(time.Duration(in.VisibilityTimeout) * time.Second)
		if err != nil {
			return nil, err
		}
		if m != nil {
			return &sqs.ReceiveMessageOutput{Messages: []types.Message{*m}}, nil
		}
		if !time.Now().Before(deadline) {
			return &sqs.ReceiveMessageOutput{}, nil
		}
		select {
		case <-ctx.Done():
			return nil, ctx.Err()
		case <-time.After(100 * time.Millisecond):
		}
	}
}

func (f *fakeSQS) take(visibility time.Duration) (*types.Message, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	if f.down {
		return nil, errSQSDown
	}
	for id, m := range f.messages {
		if time.Now().Before(m.visibleAt) {
			continue
		}
		if m.receives == maxReceiveCount {
			f.dlq = append(f.dlq, m.body)
			f.deadAt = time.Now()
			delete(f.messages, id)
			continue
		}
		m.receives++
		m.visibleAt = time.Now().Add(visibility)
		return &types.Message{
			MessageId: aws.String(id), ReceiptHandle: aws.String(id), Body: aws.String(m.body),
			Attributes: map[string]string{"ApproximateReceiveCount": strconv.Itoa(m.receives)},
		}, nil
	}
	return nil, nil
}

func (f *fakeSQS) DeleteMessage(_ context.Context, in *sqs.DeleteMessageInput, _ ...func(*sqs.Options)) (*sqs.DeleteMessageOutput, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	delete(f.messages, *in.ReceiptHandle)
	return &sqs.DeleteMessageOutput{}, nil
}

func (f *fakeSQS) ChangeMessageVisibility(_ context.Context, in *sqs.ChangeMessageVisibilityInput, _ ...func(*sqs.Options)) (*sqs.ChangeMessageVisibilityOutput, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.messages[*in.ReceiptHandle].visibleAt = time.Now().Add(time.Duration(in.VisibilityTimeout) * time.Second)
	return &sqs.ChangeMessageVisibilityOutput{}, nil
}

func startSQS(t *testing.T, api *fakeSQS, h handler) (*sqsQueue, subscription) {
	t.Helper()
	q := &sqsQueue{api: api, name: "orders"}
	if err := q.Setup(t.Context()); err != nil {
		t.Fatal(err)
	}
	sub, err := q.Consume(t.Context(), h)
	if err != nil {
		t.Fatal(err)
	}
	return q, sub
}

func stopSQS(t *testing.T, sub subscription) {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()
	if err := sub.Stop(ctx); err != nil {
		t.Fatalf("stop: %v", err)
	}
}

func TestSQSPublishedOrderIsProcessedOnce(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		api := newFakeSQS()
		var got []int64
		q, sub := startSQS(t, api, func(_ context.Context, id int64) error {
			got = append(got, id)
			return nil
		})
		if err := q.Publish(t.Context(), 7); err != nil {
			t.Fatal(err)
		}
		time.Sleep(2 * sqsVisibility)
		stopSQS(t, sub)
		if len(got) != 1 || got[0] != 7 {
			t.Fatalf("processed %v, want [7]", got)
		}
		if queued, dead := api.counts(); queued != 0 || dead != 0 {
			t.Fatalf("queued %d, dead %d; want an empty queue", queued, dead)
		}
	})
}

func TestSQSFailingOrderBacksOffAndEndsInDLQ(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		api := newFakeSQS("7")
		var attempts []time.Time
		_, sub := startSQS(t, api, func(context.Context, int64) error {
			attempts = append(attempts, time.Now())
			return errors.New("database is down")
		})
		time.Sleep(10 * time.Minute)
		stopSQS(t, sub)
		if len(attempts) != maxReceiveCount {
			t.Fatalf("attempts = %d, want %d", len(attempts), maxReceiveCount)
		}
		// 1+2+4+8+16+32+60+60+60 s, plus the polling step of the fake.
		if window := attempts[len(attempts)-1].Sub(attempts[0]); window < 243*time.Second || window > 245*time.Second {
			t.Fatalf("retried for %v, want about 243s", window)
		}
		if queued, dead := api.counts(); queued != 0 || dead != 1 {
			t.Fatalf("queued %d, dead %d; want the order in the DLQ", queued, dead)
		}
		// The last attempt hides the message for another 60 s, and SQS moves it at the next receive.
		if dead := api.deadAt.Sub(attempts[0]); dead < 303*time.Second || dead > 306*time.Second {
			t.Fatalf("in the DLQ after %v, want about 303s", dead)
		}
	})
}

func TestSQSBadMessageGoesToDLQAtOnce(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		api := newFakeSQS("not a number", "0", "-123")
		_, sub := startSQS(t, api, func(context.Context, int64) error {
			t.Error("the handler got a bad message")
			return nil
		})
		time.Sleep(time.Second)
		if queued, dead := api.counts(); queued != 0 || dead != 3 {
			t.Fatalf("queued %d, dead %d; want 3 messages in the DLQ", queued, dead)
		}
		stopSQS(t, sub)
	})
}

func TestSQSStuckOrderIsNotProcessedTwiceAtOnce(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		api := newFakeSQS("7")
		var active, attempts, overlaps atomic.Int64
		stuck := withTimeout(func(ctx context.Context, _ int64) error {
			attempts.Add(1)
			if active.Add(1) > 1 {
				overlaps.Add(1)
			}
			defer active.Add(-1)
			<-ctx.Done()
			return ctx.Err()
		}, processTime)
		_, first := startSQS(t, api, stuck)
		_, second := startSQS(t, api, stuck)
		time.Sleep(10 * time.Minute)
		stopSQS(t, first)
		stopSQS(t, second)
		if attempts.Load() != maxReceiveCount || overlaps.Load() != 0 {
			t.Fatalf("attempts %d, overlapping %d; want %d, 0", attempts.Load(), overlaps.Load(), maxReceiveCount)
		}
	})
}

func TestSQSOutageIsReportedAndEnds(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		api := newFakeSQS()
		var processed atomic.Int64
		q, sub := startSQS(t, api, func(context.Context, int64) error { processed.Add(1); return nil })
		api.setDown(true)
		time.Sleep(5 * time.Second)
		if q.Connected() {
			t.Fatal("connected during the outage")
		}
		api.setDown(false)
		api.add("7")
		time.Sleep(5 * time.Second)
		if !q.Connected() || processed.Load() != 1 {
			t.Fatalf("after the outage: connected %t, processed %d; want true, 1", q.Connected(), processed.Load())
		}
		stopSQS(t, sub)
	})
}

func TestSQSStopFinishesTheMessageInProgress(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		api := newFakeSQS("7")
		var finished bool
		_, sub := startSQS(t, api, func(ctx context.Context, _ int64) error {
			time.Sleep(2 * time.Second)
			finished = ctx.Err() == nil
			return nil
		})
		time.Sleep(time.Second)
		stopSQS(t, sub)
		if queued, _ := api.counts(); !finished || queued != 0 {
			t.Fatalf("finished %t, queued %d; want true, 0", finished, queued)
		}
	})
}

func TestNewQueueRejectsWrongConfiguration(t *testing.T) {
	t.Setenv("QUEUE_DRIVER", "kafka")
	if _, err := newQueue(t.Context()); err == nil {
		t.Error("an unknown driver was accepted")
	}
	t.Setenv("QUEUE_DRIVER", "sqs")
	t.Setenv("SQS_QUEUE", "")
	if _, err := newQueue(t.Context()); err == nil {
		t.Error("sqs without a queue name was accepted")
	}
}
