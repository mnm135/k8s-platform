package main

import (
	"context"
	"errors"
	"fmt"
	"log/slog"

	"github.com/jackc/pgx/v5"
)

const (
	migratorUser = "orders_migrator"
	appUser      = "orders_app"
)

// passwordOf takes the password of one user from its connection string. Another user in it
// means that the Secrets are swapped.
func passwordOf(name, user string) (string, error) {
	cfg, err := dbConfig(name)
	if err != nil {
		return "", err
	}
	if cfg.ConnConfig.User != user || cfg.ConnConfig.Password == "" {
		return "", fmt.Errorf("%s needs the user %s and a password", name, user)
	}
	return cfg.ConnConfig.Password, nil
}

func runRoles(ctx context.Context) error {
	master, err := dbConfig("DATABASE_URL")
	if err != nil {
		return err
	}
	migrator, err := passwordOf("MIGRATOR_DATABASE_URL", migratorUser)
	if err != nil {
		return err
	}
	app, err := passwordOf("APP_DATABASE_URL", appUser)
	if err != nil {
		return err
	}
	return setupRoles(ctx, master.ConnString(), migrator, app)
}

// setupRoles creates the two users or sets their current passwords. It runs before the
// migrations as the master user, which on RDS is not a superuser. The database belongs to
// Orders alone.
func setupRoles(ctx context.Context, masterURL, migratorPassword, appPassword string) error {
	err := inTx(ctx, masterURL, func(tx pgx.Tx) error {
		if err := setLogin(ctx, tx, migratorUser, migratorPassword); err != nil {
			return err
		}
		if err := setLogin(ctx, tx, appUser, appPassword); err != nil {
			return err
		}
		database := pgx.Identifier{tx.Conn().Config().Database}.Sanitize()
		if _, err := tx.Exec(ctx, `
			GRANT CONNECT ON DATABASE `+database+` TO orders_migrator, orders_app;
			REVOKE ALL ON SCHEMA public FROM PUBLIC, orders_app;
			GRANT USAGE, CREATE ON SCHEMA public TO orders_migrator;
			GRANT USAGE ON SCHEMA public TO orders_app`); err != nil {
			return err
		}
		var tooMuch bool
		err := tx.QueryRow(ctx, `SELECT has_schema_privilege('orders_app', 'public', 'CREATE')
			OR has_database_privilege('orders_app', current_database(), 'CREATE')
			OR pg_has_role('orders_app', 'orders_migrator', 'MEMBER')`).Scan(&tooMuch)
		if err == nil && tooMuch {
			err = errors.New("orders_app can still create objects, check its grants and roles")
		}
		return err
	})
	if err == nil {
		slog.Info("database roles ready")
	}
	return err
}

func setLogin(ctx context.Context, tx pgx.Tx, user, password string) error {
	// CREATE and ALTER ROLE take no parameters, so the server quotes the values.
	var sql string
	err := tx.QueryRow(ctx, `SELECT format(
		CASE WHEN EXISTS (SELECT FROM pg_roles WHERE rolname = $1) THEN 'ALTER' ELSE 'CREATE' END
		|| ' ROLE %I LOGIN NOCREATEDB NOCREATEROLE PASSWORD %L', $1::text, $2::text)`, user, password).Scan(&sql)
	if err != nil {
		return err
	}
	if _, err := tx.Exec(ctx, sql); err != nil {
		return fmt.Errorf("role %s: %w", user, err)
	}
	return nil
}

// grantAppAccess is the full list of what the API and the worker may do. It runs after the
// migrations as the owner of the tables; a new table needs a line here. Without the role, as
// locally, the app owns its tables and there is nothing to grant. After a rollback the schema is
// newer than this list, and pods of the newer version may still need the rights it does not know.
func grantAppAccess(ctx context.Context, migratorURL string) error {
	latest, err := latestMigration(embedded)
	if err != nil {
		return err
	}
	return inTx(ctx, migratorURL, func(tx pgx.Tx) error {
		var exists bool
		if err := tx.QueryRow(ctx, `SELECT EXISTS (SELECT FROM pg_roles WHERE rolname = $1)`, appUser).Scan(&exists); err != nil || !exists {
			return err
		}
		var version uint
		if err := tx.QueryRow(ctx, `SELECT version FROM schema_migrations`).Scan(&version); err != nil {
			return err
		}
		if version > latest {
			slog.Warn("schema is newer than this version, rights of the app not changed", "version", version, "latest", latest)
			return nil
		}
		_, err := tx.Exec(ctx, `
			REVOKE ALL ON ALL TABLES IN SCHEMA public FROM orders_app;
			GRANT SELECT, INSERT, UPDATE ON orders TO orders_app;
			GRANT SELECT, INSERT, UPDATE, DELETE ON outbox TO orders_app;
			GRANT SELECT ON schema_migrations TO orders_app;
			GRANT USAGE ON ALL SEQUENCES IN SCHEMA public TO orders_app`)
		return err
	})
}

func inTx(ctx context.Context, url string, f func(pgx.Tx) error) error {
	conn, err := pgx.Connect(ctx, url)
	if err != nil {
		return err
	}
	defer func() { _ = conn.Close(context.WithoutCancel(ctx)) }()
	return pgx.BeginFunc(ctx, conn, f)
}
