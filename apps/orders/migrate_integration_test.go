//go:build integration

package main

import (
	"errors"
	"io/fs"
	"sync"
	"testing"
	"testing/fstest"

	"github.com/golang-migrate/migrate/v4"
	"github.com/jackc/pgx/v5/pgxpool"
)

func schemaVersion(t *testing.T, db *pgxpool.Pool) (version int, dirty bool) {
	t.Helper()
	if err := db.QueryRow(t.Context(), `SELECT version, dirty FROM schema_migrations`).Scan(&version, &dirty); err != nil {
		t.Fatal(err)
	}
	return version, dirty
}

func migrations(files map[string]string) fs.FS {
	fsys := fstest.MapFS{}
	for name, sql := range files {
		fsys["migrations/"+name] = &fstest.MapFile{Data: []byte(sql)}
	}
	return fsys
}

// migrationsUpTo returns the real migrations up to the given version, as an older image had them.
func migrationsUpTo(t *testing.T, version int) fs.FS {
	t.Helper()
	entries, err := embedded.ReadDir("migrations")
	if err != nil {
		t.Fatal(err)
	}
	files := map[string]string{}
	for _, e := range entries[:version] {
		sql, err := embedded.ReadFile("migrations/" + e.Name())
		if err != nil {
			t.Fatal(err)
		}
		files[e.Name()] = string(sql)
	}
	return migrations(files)
}

func TestConcurrentMigrationsOnEmptyDatabase(t *testing.T) {
	db := newEmptyDB(t)
	var wg sync.WaitGroup
	for range 6 {
		wg.Go(func() {
			if err := migrateUp(t.Context(), db.Config().ConnString(), embedded); err != nil {
				t.Error(err)
			}
		})
	}
	wg.Wait()
	if err := checkSchema(t.Context(), db); err != nil {
		t.Fatal(err)
	}
}

func TestMigrationAdoptsTableFromBeforeMigrations(t *testing.T) {
	db := newEmptyDB(t)
	// The statement every replica ran at startup up to version 0.7.0.
	if _, err := db.Exec(t.Context(), `CREATE TABLE IF NOT EXISTS orders (
		id         BIGSERIAL PRIMARY KEY,
		item       TEXT        NOT NULL,
		status     TEXT        NOT NULL DEFAULT 'pending',
		created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
		updated_at TIMESTAMPTZ NOT NULL DEFAULT now())`); err != nil {
		t.Fatal(err)
	}
	if _, err := db.Exec(t.Context(), `INSERT INTO orders (item, status) VALUES ('old', 'pending'), ('old', 'done')`); err != nil {
		t.Fatal(err)
	}
	if err := migrateUp(t.Context(), db.Config().ConnString(), embedded); err != nil {
		t.Fatal(err)
	}
	if got := orderStatus(t, db, 1); got != "pending" {
		t.Fatalf("status of the old order = %q, want pending", got)
	}
	var orderID int64
	if err := db.QueryRow(t.Context(), `SELECT order_id FROM outbox`).Scan(&orderID); err != nil || orderID != 1 {
		t.Fatalf("event for order %d, %v; want order 1", orderID, err)
	}
	if n := count(t, db, `SELECT count(*) FROM outbox`); n != 1 {
		t.Fatalf("events = %d, want 1: only for the pending order", n)
	}
}

func TestOrderBetweenTriggerAndBackfillGetsOneEvent(t *testing.T) {
	db := newEmptyDB(t)
	if err := migrateUp(t.Context(), db.Config().ConnString(), migrationsUpTo(t, 2)); err != nil {
		t.Fatal(err)
	}
	if _, err := db.Exec(t.Context(), `INSERT INTO orders (item) VALUES ('old')`); err != nil {
		t.Fatal(err)
	}
	if err := migrateUp(t.Context(), db.Config().ConnString(), embedded); err != nil {
		t.Fatal(err)
	}
	if n := count(t, db, `SELECT count(*) FROM outbox`); n != 1 {
		t.Fatalf("events = %d, want 1", n)
	}
}

func TestFailedMigrationIsRolledBackAndBlocksTheNext(t *testing.T) {
	db := newEmptyDB(t)
	url := db.Config().ConnString()
	files := map[string]string{
		"000001_a.up.sql": `CREATE TABLE a (id INT);`,
		"000002_b.up.sql": `CREATE TABLE b (id INT); ALTER TABLE missing ADD COLUMN c INT;`,
	}
	if err := migrateUp(t.Context(), url, migrations(files)); err == nil {
		t.Fatal("a broken migration succeeded")
	}
	var leftover bool
	if err := db.QueryRow(t.Context(), `SELECT to_regclass('b') IS NOT NULL`).Scan(&leftover); err != nil {
		t.Fatal(err)
	}
	if version, dirty := schemaVersion(t, db); leftover || version != 2 || !dirty {
		t.Fatalf("leftover table: %t, version %d, dirty %t; want false, 2, true", leftover, version, dirty)
	}

	files["000002_b.up.sql"] = `CREATE TABLE b (id INT);`
	var dirtyErr migrate.ErrDirty
	if err := migrateUp(t.Context(), url, migrations(files)); !errors.As(err, &dirtyErr) {
		t.Fatalf("migrating a dirty database: %v, want ErrDirty", err)
	}
	// The recovery from docs/operations/orders-migrations.md.
	if _, err := db.Exec(t.Context(), `UPDATE schema_migrations SET version = 1, dirty = false`); err != nil {
		t.Fatal(err)
	}
	if err := migrateUp(t.Context(), url, migrations(files)); err != nil {
		t.Fatal(err)
	}
}

func TestRollbackKeepsNewerSchema(t *testing.T) {
	db := newEmptyDB(t)
	url := db.Config().ConnString()
	v1 := map[string]string{"000001_a.up.sql": `CREATE TABLE a (id INT);`}
	v2 := map[string]string{"000001_a.up.sql": v1["000001_a.up.sql"], "000002_b.up.sql": `CREATE TABLE b (id INT);`}
	if err := migrateUp(t.Context(), url, migrations(v2)); err != nil {
		t.Fatal(err)
	}
	// Dirty: the newer migration failed, so the old version is deployed again.
	for _, dirty := range []bool{false, true} {
		if _, err := db.Exec(t.Context(), `UPDATE schema_migrations SET dirty = $1`, dirty); err != nil {
			t.Fatal(err)
		}
		if err := migrateUp(t.Context(), url, migrations(v1)); err != nil {
			t.Errorf("rollback to v1, dirty %t: %v", dirty, err)
		}
		if version, got := schemaVersion(t, db); version != 2 || got != dirty {
			t.Errorf("schema after the rollback: version %d, dirty %t, want 2, %t", version, got, dirty)
		}
	}
}

func TestSchemaCheck(t *testing.T) {
	db := newEmptyDB(t)
	if err := checkSchema(t.Context(), db); err == nil {
		t.Fatal("a database without migrations passed")
	}
	if err := migrateUp(t.Context(), db.Config().ConnString(), embedded); err != nil {
		t.Fatal(err)
	}
	want, err := latestMigration(embedded)
	if err != nil {
		t.Fatal(err)
	}
	for _, tc := range []struct {
		version uint
		dirty   bool
		ok      bool
	}{
		{want - 1, false, false}, {want, true, false}, {want, false, true},
		{want + 1, false, true}, {want + 1, true, true},
	} {
		if _, err := db.Exec(t.Context(), `UPDATE schema_migrations SET version = $1, dirty = $2`, tc.version, tc.dirty); err != nil {
			t.Fatal(err)
		}
		if err := checkSchema(t.Context(), db); (err == nil) != tc.ok {
			t.Errorf("version %d, dirty %t: %v, want ok = %t", tc.version, tc.dirty, err, tc.ok)
		}
	}
}
