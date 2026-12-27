package main

import (
	"context"
	"fmt"
	"os"
	"strings"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"
)

// dbConfig parses the variable or, when <name>_FILE is set, the content of that file. Its
// errors never contain the value, because they end up in the logs.
func dbConfig(name string) (*pgxpool.Config, error) {
	s := os.Getenv(name)
	if path := os.Getenv(name + "_FILE"); path != "" {
		b, err := os.ReadFile(path)
		if err != nil {
			return nil, err
		}
		s = strings.TrimSpace(string(b))
	}
	if s == "" {
		return nil, fmt.Errorf("%s is empty", name)
	}
	cfg, err := pgxpool.ParseConfig(s)
	if err != nil {
		return nil, fmt.Errorf("%s is not a valid connection string, or a file it points to cannot be read", name)
	}
	return cfg, nil
}

// newPool reads the credentials again for every new connection, so a rotated password in
// DATABASE_URL_FILE needs no restart. Open connections stay valid after a rotation.
func newPool(ctx context.Context) (*pgxpool.Pool, error) {
	cfg, err := dbConfig("DATABASE_URL")
	if err != nil {
		return nil, err
	}
	cfg.BeforeConnect = func(_ context.Context, cc *pgx.ConnConfig) error {
		fresh, err := dbConfig("DATABASE_URL")
		if err != nil {
			return err
		}
		cc.User, cc.Password = fresh.ConnConfig.User, fresh.ConnConfig.Password
		return nil
	}
	return pgxpool.NewWithConfig(ctx, cfg)
}
