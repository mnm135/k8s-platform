//go:build integration

package main

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"sync"
	"testing"
)

func isReplayed(rec *httptest.ResponseRecorder) bool {
	return rec.Header().Get("Idempotent-Replayed") == "true"
}

func createdOrder(t *testing.T, rec *httptest.ResponseRecorder, replayed bool) order {
	t.Helper()
	o := decodeOrder(t, rec)
	if got := isReplayed(rec); got != replayed {
		t.Fatalf("replayed = %t, want %t", got, replayed)
	}
	return o
}

func decodeOrder(t *testing.T, rec *httptest.ResponseRecorder) order {
	t.Helper()
	if rec.Code != http.StatusCreated {
		t.Fatalf("status = %d, want %d", rec.Code, http.StatusCreated)
	}
	var o order
	if err := json.NewDecoder(rec.Body).Decode(&o); err != nil {
		t.Fatal(err)
	}
	return o
}

func TestRepeatedKeyReturnsTheSameOrder(t *testing.T) {
	db, q := newTestDB(t), newTestQueue(t)
	first := createdOrder(t, postOrder(db, "book", "k1"), false)
	if again := createdOrder(t, postOrder(db, "book", "k1"), true); again.ID != first.ID {
		t.Fatalf("id = %d, want %d", again.ID, first.ID)
	}
	wantOrdersAndEvents(t, db, 1, 1)

	// A retry that comes after the order was processed must not send it to the queue again.
	if n, err := publishBatch(t.Context(), db, q.Publish); n != 1 || err != nil {
		t.Fatalf("publishBatch = %d, %v; want 1", n, err)
	}
	if err := processOrder(db, 0, logEvent)(t.Context(), first.ID); err != nil {
		t.Fatal(err)
	}
	if again := createdOrder(t, postOrder(db, "book", "k1"), true); again.ID != first.ID || again.Status != "done" {
		t.Fatalf("order = %+v, want id %d and status done", again, first.ID)
	}
	wantOrdersAndEvents(t, db, 1, 0)
}

func TestKeyReusedForDifferentOrderIsRejected(t *testing.T) {
	db := newTestDB(t)
	createdOrder(t, postOrder(db, "book", "k1"), false)
	if rec := postOrder(db, "pen", "k1"); rec.Code != http.StatusUnprocessableEntity {
		t.Fatalf("status = %d, want %d", rec.Code, http.StatusUnprocessableEntity)
	}
	wantOrdersAndEvents(t, db, 1, 1)
}

func TestSameItemWithoutOrWithDifferentKeysIsANewOrder(t *testing.T) {
	db := newTestDB(t)
	for _, key := range []string{"", "", "k1", "k2"} {
		createdOrder(t, postOrder(db, "book", key), false)
	}
	wantOrdersAndEvents(t, db, 4, 4)
}

func TestConcurrentRequestsWithOneKeyMakeOneOrder(t *testing.T) {
	db := newTestDB(t)
	var wg sync.WaitGroup
	recs := make([]*httptest.ResponseRecorder, 30)
	for i := range recs {
		wg.Go(func() { recs[i] = postOrder(db, "book", "k1") })
	}
	wg.Wait()
	created := 0
	ids := map[int64]int{}
	for _, rec := range recs {
		if !isReplayed(rec) {
			created++
		}
		o := decodeOrder(t, rec)
		if o.Item != "book" || o.ID == 0 {
			t.Fatalf("order = %+v", o)
		}
		ids[o.ID]++
	}
	if len(ids) != 1 {
		t.Fatalf("responses by order ID = %v, want one order", ids)
	}
	if created != 1 {
		t.Fatalf("%d responses say the order is new, want 1", created)
	}
	wantOrdersAndEvents(t, db, 1, 1)
}

func TestKeyOfFailedRequestCanBeUsedAgain(t *testing.T) {
	db := newTestDB(t)
	exec(t, db, `ALTER TABLE outbox RENAME TO outbox_broken`)
	if rec := postOrder(db, "book", "k1"); rec.Code != http.StatusInternalServerError {
		t.Fatalf("status = %d, want %d", rec.Code, http.StatusInternalServerError)
	}
	exec(t, db, `ALTER TABLE outbox_broken RENAME TO outbox`)
	createdOrder(t, postOrder(db, "book", "k1"), false)
	wantOrdersAndEvents(t, db, 1, 1)
}
