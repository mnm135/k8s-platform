package main

import (
	"context"
	"database/sql"
	"embed"
	"errors"
	"fmt"
	"io/fs"
	"log/slog"

	"github.com/golang-migrate/migrate/v4"
	migratepgx "github.com/golang-migrate/migrate/v4/database/pgx/v5"
	"github.com/golang-migrate/migrate/v4/source/iofs"
	"github.com/jackc/pgx/v5/pgxpool"
	_ "github.com/jackc/pgx/v5/stdlib"
)

//go:embed migrations/*.sql
var embedded embed.FS

// runMigrations is MODE=migrate.
func runMigrations(ctx context.Context) error {
	cfg, err := dbConfig("DATABASE_URL")
	if err != nil {
		return err
	}
	if err := migrateUp(ctx, cfg.ConnString(), embedded); err != nil {
		return err
	}
	return grantAppAccess(ctx, cfg.ConnString())
}

// migrateUp applies the missing migrations. Concurrent runs wait for each other on a
// PostgreSQL advisory lock taken by the library.
func migrateUp(ctx context.Context, databaseURL string, files fs.FS) (err error) {
	src, err := iofs.New(files, "migrations")
	if err != nil {
		return err
	}
	db, err := sql.Open("pgx", databaseURL)
	if err != nil {
		return err
	}
	defer func() { err = errors.Join(err, db.Close()) }()
	driver, err := migratepgx.WithInstance(db, &migratepgx.Config{})
	if err != nil {
		return err
	}
	m, err := migrate.NewWithInstance("embedded", src, "orders", driver)
	if err != nil {
		return err
	}
	defer func() {
		srcErr, dbErr := m.Close()
		err = errors.Join(err, srcErr, dbErr)
	}()
	// After SIGTERM the migration in progress is finished and the next one is not started.
	defer context.AfterFunc(ctx, func() { m.GracefulStop <- true })()

	// After a rollback the database is ahead of the files in this image. Up would fail on the
	// version it does not know, but there is nothing to do: the schema only grows.
	latest, err := latestMigration(files)
	if err != nil {
		return err
	}
	version, dirty, err := m.Version()
	if err != nil && !errors.Is(err, migrate.ErrNilVersion) {
		return err
	}
	if version > latest {
		slog.Warn("schema is newer than this version, nothing to migrate", "version", version, "dirty", dirty, "latest", latest)
		return nil
	}

	if err := m.Up(); err != nil && !errors.Is(err, migrate.ErrNoChange) {
		return err
	}
	if version, _, err = m.Version(); err != nil {
		return err
	}
	slog.Info("schema migrated", "version", version)
	return ctx.Err()
}

// checkSchema fails until the database has every migration this binary was built with. A
// newer schema is fine: an older version has to keep working during a rollout or a rollback.
func checkSchema(ctx context.Context, db *pgxpool.Pool) error {
	want, err := latestMigration(embedded)
	if err != nil {
		return err
	}
	var version uint
	var dirty bool
	if err := db.QueryRow(ctx, `SELECT version, dirty FROM schema_migrations`).Scan(&version, &dirty); err != nil {
		return fmt.Errorf("schema version: %w", err)
	}
	if version < want || (version == want && dirty) {
		return fmt.Errorf("schema version %d (dirty: %t), want %d", version, dirty, want)
	}
	return nil
}

func latestMigration(files fs.FS) (uint, error) {
	src, err := iofs.New(files, "migrations")
	if err != nil {
		return 0, err
	}
	defer func() { _ = src.Close() }()
	latest, err := src.First()
	if err != nil {
		return 0, err
	}
	for {
		next, err := src.Next(latest)
		if errors.Is(err, fs.ErrNotExist) {
			return latest, nil
		}
		if err != nil {
			return 0, err
		}
		latest = next
	}
}
