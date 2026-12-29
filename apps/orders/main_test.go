package main

import "testing"

func TestEnv(t *testing.T) {
	t.Setenv("ORDERS_TEST_VAR", "set")
	if got := env("ORDERS_TEST_VAR", "default"); got != "set" {
		t.Fatalf("env = %q, want set", got)
	}
	if got := env("ORDERS_TEST_UNSET", "default"); got != "default" {
		t.Fatalf("env = %q, want default", got)
	}
}
