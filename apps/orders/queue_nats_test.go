package main

import (
	"testing"

	"github.com/nats-io/nats.go"
)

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
