package main

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/nats-io/nats.go"
	"github.com/prometheus/client_golang/prometheus/testutil"
)

// Handlers that reject a request before touching Postgres or NATS can be tested
// without dependencies; the full flow is covered by the load test on the cluster.
func newTestMux() *http.ServeMux {
	mux := http.NewServeMux()
	registerAPI(mux, nil, nil)
	return mux
}

func TestCreateOrderRejectsInvalidBody(t *testing.T) {
	for name, body := range map[string]string{
		"not json":   "item=book",
		"empty item": `{"item": ""}`,
		"no item":    `{}`,
	} {
		t.Run(name, func(t *testing.T) {
			rec := httptest.NewRecorder()
			newTestMux().ServeHTTP(rec, httptest.NewRequest(http.MethodPost, "/api/orders", strings.NewReader(body)))
			if rec.Code != http.StatusBadRequest {
				t.Fatalf("status = %d, want %d", rec.Code, http.StatusBadRequest)
			}
		})
	}
}

func TestCreateOrderRejectsLargeBody(t *testing.T) {
	body := `{"item": "` + strings.Repeat("a", maxBodyBytes) + `"}`
	rec := httptest.NewRecorder()
	newTestMux().ServeHTTP(rec, httptest.NewRequest(http.MethodPost, "/api/orders", strings.NewReader(body)))
	if rec.Code != http.StatusRequestEntityTooLarge {
		t.Fatalf("status = %d, want %d", rec.Code, http.StatusRequestEntityTooLarge)
	}
}

func TestBackoff(t *testing.T) {
	for delivered, want := range map[uint64]time.Duration{
		0: time.Second, 1: time.Second, 2: 2 * time.Second, 6: 32 * time.Second,
		7: time.Minute, 1 << 40: time.Minute,
	} {
		if got := backoff(delivered); got != want {
			t.Errorf("backoff(%d) = %v, want %v", delivered, got, want)
		}
	}
}

func TestIndexPage(t *testing.T) {
	rec := httptest.NewRecorder()
	newTestMux().ServeHTTP(rec, httptest.NewRequest(http.MethodGet, "/", nil))
	if rec.Code != http.StatusOK {
		t.Fatalf("status = %d, want %d", rec.Code, http.StatusOK)
	}
	if ct := rec.Header().Get("Content-Type"); !strings.HasPrefix(ct, "text/html") {
		t.Fatalf("Content-Type = %q, want text/html", ct)
	}
}

func TestUnknownPathIsNotFound(t *testing.T) {
	rec := httptest.NewRecorder()
	newTestMux().ServeHTTP(rec, httptest.NewRequest(http.MethodGet, "/nope", nil))
	if rec.Code != http.StatusNotFound {
		t.Fatalf("status = %d, want %d", rec.Code, http.StatusNotFound)
	}
}

// Both paths must work until every client uses /api/orders.
func TestOrdersPaths(t *testing.T) {
	for _, path := range []string{"/api/orders", "/orders"} {
		for _, method := range []string{http.MethodGet, http.MethodPost} {
			if _, pattern := newTestMux().Handler(httptest.NewRequest(method, path, nil)); pattern != method+" "+path {
				t.Errorf("%s %s is served by %q", method, path, pattern)
			}
		}
	}
}

func TestInstrumentCountsStatusCode(t *testing.T) {
	h := instrument("test", func(w http.ResponseWriter, _ *http.Request) {
		w.WriteHeader(http.StatusTeapot)
	})
	before := testutil.ToFloat64(httpRequests.WithLabelValues("test", "418"))
	h(httptest.NewRecorder(), httptest.NewRequest(http.MethodGet, "/", nil))
	if got := testutil.ToFloat64(httpRequests.WithLabelValues("test", "418")) - before; got != 1 {
		t.Fatalf("http_requests_total{code=418} grew by %v, want 1", got)
	}
}

func TestInstrumentDefaultsTo200(t *testing.T) {
	h := instrument("implicit", func(w http.ResponseWriter, _ *http.Request) {
		_, _ = w.Write([]byte("ok"))
	})
	h(httptest.NewRecorder(), httptest.NewRequest(http.MethodGet, "/", nil))
	if got := testutil.ToFloat64(httpRequests.WithLabelValues("implicit", "200")); got != 1 {
		t.Fatalf("http_requests_total{code=200} = %v, want 1", got)
	}
}

func TestWriteJSON(t *testing.T) {
	rec := httptest.NewRecorder()
	writeJSON(rec, http.StatusCreated, order{ID: 7, Item: "book", Status: "pending"})
	if rec.Code != http.StatusCreated {
		t.Fatalf("status = %d, want %d", rec.Code, http.StatusCreated)
	}
	var got order
	if err := json.NewDecoder(rec.Body).Decode(&got); err != nil {
		t.Fatal(err)
	}
	if got.ID != 7 || got.Item != "book" {
		t.Fatalf("body = %+v", got)
	}
}

func TestEnv(t *testing.T) {
	t.Setenv("ORDERS_TEST_VAR", "set")
	if got := env("ORDERS_TEST_VAR", "default"); got != "set" {
		t.Fatalf("env = %q, want set", got)
	}
	if got := env("ORDERS_TEST_UNSET", "default"); got != "default" {
		t.Fatalf("env = %q, want default", got)
	}
}

func TestNATSOptions(t *testing.T) {
	for name, tc := range map[string]struct{ user, password string }{
		"anonymous":   {},
		"credentials": {user: "orders-dev", password: "secret"},
	} {
		t.Run(name, func(t *testing.T) {
			t.Setenv("NATS_USER", tc.user)
			t.Setenv("NATS_PASSWORD", tc.password)
			opts := nats.GetDefaultOptions()
			for _, o := range natsOptions() {
				if err := o(&opts); err != nil {
					t.Fatal(err)
				}
			}
			if opts.User != tc.user || opts.Password != tc.password {
				t.Fatalf("user/password = %q/%q, want %q/%q", opts.User, opts.Password, tc.user, tc.password)
			}
			if opts.MaxReconnect != -1 || !opts.RetryOnFailedConnect {
				t.Fatalf("reconnect options not set: %+v", opts)
			}
		})
	}
}
