package main

import (
	"context"
	"errors"
	"slices"
	"testing"
	"testing/synctest"
	"time"

	"github.com/aws/aws-sdk-go-v2/aws"
	"github.com/aws/aws-sdk-go-v2/service/sqs"
	"github.com/aws/aws-sdk-go-v2/service/sqs/types"
)

const testQueueURL = "https://sqs.test/orders"

type sqsResponse struct {
	messages []types.Message
	err      error
}

// sqsCall is a call that sends, deletes or returns a message. The text is its body or receipt handle.
type sqsCall struct {
	action, url, text string
	delay             int32
}

// fakeSQS answers ReceiveMessage with the responses a test sends and records the other calls.
// It does not redeliver messages: visibility and the dead-letter queue belong to SQS.
type fakeSQS struct {
	responses chan sqsResponse
	received  []*sqs.ReceiveMessageInput
	calls     []sqsCall
}

func (f *fakeSQS) GetQueueUrl(context.Context, *sqs.GetQueueUrlInput, ...func(*sqs.Options)) (*sqs.GetQueueUrlOutput, error) {
	return &sqs.GetQueueUrlOutput{QueueUrl: aws.String(testQueueURL)}, nil
}

func (f *fakeSQS) SendMessage(_ context.Context, in *sqs.SendMessageInput, _ ...func(*sqs.Options)) (*sqs.SendMessageOutput, error) {
	f.calls = append(f.calls, sqsCall{"send", aws.ToString(in.QueueUrl), aws.ToString(in.MessageBody), 0})
	return &sqs.SendMessageOutput{}, nil
}

func (f *fakeSQS) ReceiveMessage(ctx context.Context, in *sqs.ReceiveMessageInput, _ ...func(*sqs.Options)) (*sqs.ReceiveMessageOutput, error) {
	f.received = append(f.received, in)
	select {
	case r := <-f.responses:
		return &sqs.ReceiveMessageOutput{Messages: r.messages}, r.err
	case <-ctx.Done():
		return nil, ctx.Err()
	}
}

func (f *fakeSQS) DeleteMessage(ctx context.Context, in *sqs.DeleteMessageInput, _ ...func(*sqs.Options)) (*sqs.DeleteMessageOutput, error) {
	f.calls = append(f.calls, sqsCall{"delete", aws.ToString(in.QueueUrl), aws.ToString(in.ReceiptHandle), 0})
	return &sqs.DeleteMessageOutput{}, ctx.Err()
}

func (f *fakeSQS) ChangeMessageVisibility(ctx context.Context, in *sqs.ChangeMessageVisibilityInput, _ ...func(*sqs.Options)) (*sqs.ChangeMessageVisibilityOutput, error) {
	f.calls = append(f.calls, sqsCall{"return", aws.ToString(in.QueueUrl), aws.ToString(in.ReceiptHandle), in.VisibilityTimeout})
	return &sqs.ChangeMessageVisibilityOutput{}, ctx.Err()
}

func (f *fakeSQS) deliver(body, receiveCount string) {
	f.responses <- sqsResponse{messages: []types.Message{{
		Body: &body, ReceiptHandle: aws.String("receipt-" + body),
		Attributes: map[string]string{"ApproximateReceiveCount": receiveCount},
	}}}
	synctest.Wait()
}

func startSQS(t *testing.T, h handler) (*fakeSQS, *sqsQueue, *subscription) {
	t.Helper()
	api := &fakeSQS{responses: make(chan sqsResponse)}
	q := &sqsQueue{api: api, name: "orders"}
	if err := q.Setup(t.Context()); err != nil {
		t.Fatal(err)
	}
	sub, err := q.Consume(t.Context(), h)
	if err != nil {
		t.Fatal(err)
	}
	return api, q, sub
}

func (f *fakeSQS) wantCall(t *testing.T, want sqsCall) {
	t.Helper()
	if !slices.Equal(f.calls, []sqsCall{want}) {
		t.Errorf("calls = %+v, want only %+v", f.calls, want)
	}
}

func TestSQSPublishSendsTheOrderID(t *testing.T) {
	api := &fakeSQS{}
	q := &sqsQueue{api: api, url: testQueueURL}
	if err := q.Publish(t.Context(), 7); err != nil {
		t.Fatal(err)
	}
	api.wantCall(t, sqsCall{"send", testQueueURL, "7", 0})
}

func TestSQSProcessedOrderIsDeleted(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		var got []int64
		api, _, sub := startSQS(t, func(_ context.Context, id int64) error {
			got = append(got, id)
			return nil
		})
		api.deliver("7", "1")
		stop(t, sub)
		if len(got) != 1 || got[0] != 7 {
			t.Errorf("processed %v, want [7]", got)
		}
		api.wantCall(t, sqsCall{"delete", testQueueURL, "receipt-7", 0})
	})
}

func TestSQSFailedOrderIsReturnedWithADelay(t *testing.T) {
	for receiveCount, delay := range map[string]int32{"1": 1, "4": 8, "10": 60} {
		synctest.Test(t, func(t *testing.T) {
			api, _, sub := startSQS(t, func(context.Context, int64) error { return errors.New("database is down") })
			api.deliver("7", receiveCount)
			stop(t, sub)
			api.wantCall(t, sqsCall{"return", testQueueURL, "receipt-7", delay})
		})
	}
}

func TestSQSBadMessageIsReturnedAtOnce(t *testing.T) {
	for _, body := range []string{"not a number", "0", "-123"} {
		synctest.Test(t, func(t *testing.T) {
			api, _, sub := startSQS(t, func(context.Context, int64) error {
				t.Error("the handler got a bad message")
				return nil
			})
			api.deliver(body, "4")
			stop(t, sub)
			api.wantCall(t, sqsCall{"return", testQueueURL, "receipt-" + body, 0})
		})
	}
}

// SQS delivers a message again after its visibility timeout, also when it is still being processed.
func TestSQSReceiveConfiguration(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		api, _, sub := startSQS(t, nil)
		synctest.Wait()
		stop(t, sub)
		in := api.received[0]
		if in.MaxNumberOfMessages != 1 {
			t.Errorf("asked for %d messages, want 1: the others would wait with their timeout running", in.MaxNumberOfMessages)
		}
		if visibility := time.Duration(in.VisibilityTimeout) * time.Second; processTime+sqsCallTime >= visibility {
			t.Errorf("an attempt takes up to %v, the visibility timeout is %v", processTime+sqsCallTime, visibility)
		}
		if len(in.MessageSystemAttributeNames) != 1 || in.MessageSystemAttributeNames[0] != "ApproximateReceiveCount" {
			t.Errorf("attributes = %v, the delay needs ApproximateReceiveCount", in.MessageSystemAttributeNames)
		}
	})
}

func TestSQSOutageIsReportedAndEnds(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		processed := 0
		api, q, sub := startSQS(t, func(context.Context, int64) error {
			processed++
			return nil
		})
		start := time.Now()
		for range 3 {
			api.responses <- sqsResponse{err: errors.New("sqs is down")}
			synctest.Wait()
			if q.Connected() {
				t.Fatal("connected during the outage")
			}
		}
		api.deliver("7", "1")
		if !q.Connected() {
			t.Error("not connected after the outage")
		}
		if waited := time.Since(start); waited != 3*sqsRetry {
			t.Errorf("3 failed calls took %v, want %v", waited, 3*sqsRetry)
		}
		stop(t, sub)
		if processed != 1 {
			t.Errorf("processed %d orders after the outage, want 1", processed)
		}
		api.wantCall(t, sqsCall{"delete", testQueueURL, "receipt-7", 0})
	})
}

func TestSQSStopFinishesTheMessageInProgress(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		var handlerErr error
		api, _, sub := startSQS(t, func(ctx context.Context, _ int64) error {
			time.Sleep(2 * time.Second)
			handlerErr = ctx.Err()
			return handlerErr
		})
		api.deliver("7", "1")
		stop(t, sub)
		if handlerErr != nil {
			t.Errorf("stop cancelled the handler: %v", handlerErr)
		}
		api.wantCall(t, sqsCall{"delete", testQueueURL, "receipt-7", 0})
		if len(api.received) != 1 {
			t.Errorf("asked for messages %d times, want 1", len(api.received))
		}
	})
}
