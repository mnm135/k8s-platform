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
// without dependencies; the full flow is in integration_test.go.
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
		"blank item": `{"item": " \t\n"}`,
		"NUL":        `{"item": "bo\u0000ok"}`,
		"two bodies": `{"item": "book"} {"item": "pen"}`,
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
	for name, body := range map[string]string{
		"long item":     `{"item": "` + strings.Repeat("a", maxBodyBytes) + `"}`,
		"padding after": `{"item": "book"}` + strings.Repeat(" ", maxBodyBytes),
	} {
		t.Run(name, func(t *testing.T) {
			rec := httptest.NewRecorder()
			newTestMux().ServeHTTP(rec, httptest.NewRequest(http.MethodPost, "/api/orders", strings.NewReader(body)))
			if rec.Code != http.StatusRequestEntityTooLarge {
				t.Fatalf("status = %d, want %d", rec.Code, http.StatusRequestEntityTooLarge)
			}
		})
	}
}

func TestIdempotencyKey(t *testing.T) {
	for name, tc := range map[string]struct {
		values []string
		ok     bool
	}{
		"none":      {nil, true},
		"uuid":      {[]string{"0b8f2c1e-6f0a-4a53-9d0e-0c6a3f1f7a11"}, true},
		"longest":   {[]string{strings.Repeat("a", maxKeyLength)}, true},
		"too long":  {[]string{strings.Repeat("a", maxKeyLength+1)}, false},
		"empty":     {[]string{""}, false},
		"two keys":  {[]string{"a", "b"}, false},
		"space":     {[]string{"a b"}, false},
		"not UTF-8": {[]string{"a\xff"}, false},
	} {
		t.Run(name, func(t *testing.T) {
			key, err := idempotencyKey(http.Header{"Idempotency-Key": tc.values})
			if (err == nil) != tc.ok {
				t.Fatalf("err = %v, want ok = %t", err, tc.ok)
			}
			if tc.ok && len(tc.values) == 1 && (key == nil || *key != tc.values[0]) {
				t.Fatalf("key = %v, want %q", key, tc.values[0])
			}
		})
	}
}

func TestCreateOrderRejectsInvalidKey(t *testing.T) {
	req := httptest.NewRequest(http.MethodPost, "/api/orders", strings.NewReader(`{"item": "book"}`))
	req.Header.Set("Idempotency-Key", "")
	rec := httptest.NewRecorder()
	newTestMux().ServeHTTP(rec, req)
	if rec.Code != http.StatusBadRequest {
		t.Fatalf("status = %d, want %d", rec.Code, http.StatusBadRequest)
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

func TestParseOrderID(t *testing.T) {
	for body, ok := range map[string]bool{
		"123": true, "9223372036854775807": true,
		"": false, "abc": false, "0": false, "-123": false, "1.5": false, " 1": false, "9223372036854775808": false,
	} {
		if id, err := parseOrderID(body); (err == nil) != ok {
			t.Errorf("parseOrderID(%q) = %d, %v; want ok = %t", body, id, err, ok)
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
	// The API lives only under /api: on EKS CloudFront sends every other path to the static frontend.
	for _, path := range []string{"/nope", "/orders", "/api"} {
		rec := httptest.NewRecorder()
		newTestMux().ServeHTTP(rec, httptest.NewRequest(http.MethodGet, path, nil))
		if rec.Code != http.StatusNotFound {
			t.Errorf("GET %s: status = %d, want %d", path, rec.Code, http.StatusNotFound)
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
	before := testutil.ToFloat64(httpRequests.WithLabelValues("implicit", "200"))
	h(httptest.NewRecorder(), httptest.NewRequest(http.MethodGet, "/", nil))
	if got := testutil.ToFloat64(httpRequests.WithLabelValues("implicit", "200")) - before; got != 1 {
		t.Fatalf("http_requests_total{code=200} grew by %v, want 1", got)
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
