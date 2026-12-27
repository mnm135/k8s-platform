package main

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestDBConfig(t *testing.T) {
	dir := t.TempDir()
	file := func(name, content string) string {
		path := filepath.Join(dir, name)
		if err := os.WriteFile(path, []byte(content), 0o600); err != nil {
			t.Fatal(err)
		}
		return path
	}
	for name, tc := range map[string]struct {
		file, want string
		ok         bool
	}{
		"variable":     {"", "postgres://env@db/orders", true},
		"file wins":    {file("uri", "postgres://file@db/orders\n"), "postgres://file@db/orders", true},
		"empty file":   {file("empty", "\n"), "", false},
		"missing file": {filepath.Join(dir, "missing"), "", false},
	} {
		t.Run(name, func(t *testing.T) {
			t.Setenv("DATABASE_URL", "postgres://env@db/orders")
			t.Setenv("DATABASE_URL_FILE", tc.file)
			cfg, err := dbConfig("DATABASE_URL")
			if (err == nil) != tc.ok {
				t.Fatalf("err = %v, want ok = %t", err, tc.ok)
			}
			if tc.ok && cfg.ConnString() != tc.want {
				t.Fatalf("dbConfig = %q, want %q", cfg.ConnString(), tc.want)
			}
		})
	}
}

func TestDBConfigErrorHidesTheValue(t *testing.T) {
	t.Setenv("DATABASE_URL", "postgres://orders:hunter2@db:not-a-port/orders")
	if _, err := dbConfig("DATABASE_URL"); err == nil || strings.Contains(err.Error(), "hunter2") || strings.Contains(err.Error(), "@db") {
		t.Fatalf("err = %v, want one without the connection string", err)
	}
	t.Setenv("DATABASE_URL", "")
	if _, err := dbConfig("DATABASE_URL"); err == nil {
		t.Fatal("an empty DATABASE_URL was accepted")
	}
}

func TestPasswordOfRejectsSwappedUsers(t *testing.T) {
	t.Setenv("APP_DATABASE_URL", "postgres://orders_app:secret@db/orders")
	if got, err := passwordOf("APP_DATABASE_URL", appUser); err != nil || got != "secret" {
		t.Fatalf("passwordOf = %q, %v; want secret", got, err)
	}
	for _, url := range []string{"postgres://orders_migrator:secret@db/orders", "postgres://orders_app@db/orders"} {
		t.Setenv("APP_DATABASE_URL", url)
		if _, err := passwordOf("APP_DATABASE_URL", appUser); err == nil || strings.Contains(err.Error(), "secret") {
			t.Errorf("%s: err = %v, want one without the password", url, err)
		}
	}
}
