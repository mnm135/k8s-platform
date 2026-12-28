//go:build integration

package main

import (
	"crypto/rand"
	"errors"
	"fmt"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"testing"

	"github.com/jackc/pgx/v5/pgconn"
	"github.com/jackc/pgx/v5/pgxpool"
)

const masterUser = "test_master"

type roleSetup struct{ database, migratorPassword, appPassword string }

func (s roleSetup) url(user, password string) string {
	return (&url.URL{Scheme: "postgres", User: url.UserPassword(user, password), Host: postgresAddr, Path: s.database}).String()
}

func (s roleSetup) master() string   { return s.url(masterUser, password) }
func (s roleSetup) migrator() string { return s.url(migratorUser, s.migratorPassword) }
func (s roleSetup) app() string      { return s.url(appUser, s.appPassword) }

func (s roleSetup) roles(t *testing.T) {
	t.Helper()
	if err := setupRoles(t.Context(), s.master(), s.migratorPassword, s.appPassword); err != nil {
		t.Fatal(err)
	}
}

func (s roleSetup) migrate(t *testing.T) {
	t.Helper()
	if err := migrateUp(t.Context(), s.migrator(), embedded); err != nil {
		t.Fatal(err)
	}
	if err := grantAppAccess(t.Context(), s.migrator()); err != nil {
		t.Fatal(err)
	}
}

// newRoleSetup returns an empty database owned by a master user like the one of RDS: it may
// create roles and databases, but it is not a superuser. Roles are shared by all databases.
func newRoleSetup(t *testing.T) roleSetup {
	t.Helper()
	s := roleSetup{
		database: fmt.Sprintf("roles_%d", testID.Add(1)),
		// Characters that need quoting in SQL and escaping in a URL.
		migratorPassword: `a'b"c\d/e@f%` + rand.Text(),
		appPassword:      rand.Text(),
	}
	admin := pool(t, "postgres://postgres:"+password+"@"+postgresAddr+"/postgres")
	if count(t, admin, `SELECT count(*) FROM pg_roles WHERE rolname = '`+masterUser+`'`) == 0 {
		exec(t, admin, `CREATE ROLE `+masterUser+` LOGIN CREATEROLE CREATEDB PASSWORD '`+password+`'`)
	}
	exec(t, admin, `CREATE DATABASE `+s.database+` OWNER `+masterUser)
	// CloudNativePG does the same; a new database otherwise lets everyone connect.
	exec(t, admin, `REVOKE CONNECT ON DATABASE `+s.database+` FROM PUBLIC`)
	return s
}

func pool(t *testing.T, url string) *pgxpool.Pool {
	t.Helper()
	db, err := pgxpool.New(t.Context(), url)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(db.Close)
	return db
}

func exec(t *testing.T, db *pgxpool.Pool, sql string) {
	t.Helper()
	if _, err := db.Exec(t.Context(), sql); err != nil {
		t.Fatalf("%s: %v", sql, err)
	}
}

func sqlState(err error) string {
	var pgErr *pgconn.PgError
	if errors.As(err, &pgErr) {
		return pgErr.Code
	}
	return fmt.Sprint(err)
}

func TestAppRoleRunsOrdersWithoutAdminRights(t *testing.T) {
	s := newRoleSetup(t)
	s.roles(t)
	s.migrate(t)
	checkAppRole(t, s)

	// The next sync also takes back rights granted by hand.
	exec(t, pool(t, s.master()), `GRANT CREATE ON SCHEMA public TO orders_app`)
	exec(t, pool(t, s.migrator()), `GRANT ALL ON orders, schema_migrations TO orders_app`)
	s.roles(t)
	s.migrate(t)
	checkAppRole(t, s)
}

func checkAppRole(t *testing.T, s roleSetup) {
	t.Helper()
	db, q := pool(t, s.app()), newTestQueue(t)
	if err := checkSchema(t.Context(), db); err != nil {
		t.Fatal(err)
	}
	createPublishedOrder(t, db, q)
	id := int64(count(t, db, `SELECT max(id) FROM orders`))
	if err := measureOutbox(t.Context(), db); err != nil {
		t.Fatal(err)
	}
	if err := processOrder(db, 0, logEvent)(t.Context(), id); err != nil {
		t.Fatal(err)
	}
	if got := orderStatus(t, db, id); got != "done" {
		t.Fatalf("status = %q, want done", got)
	}

	const insufficientPrivilege = "42501"
	for _, sql := range []string{
		`CREATE TABLE evil (id INT)`,
		`CREATE SCHEMA evil`,
		`CREATE ROLE evil`,
		`ALTER TABLE orders ADD COLUMN evil INT`,
		`DROP TABLE orders`,
		`TRUNCATE orders`,
		`DELETE FROM orders`,
		`INSERT INTO schema_migrations VALUES (999, false)`,
		`UPDATE schema_migrations SET version = 1`,
		`DELETE FROM schema_migrations`,
		`SET ROLE orders_migrator`,
	} {
		if _, err := db.Exec(t.Context(), sql); sqlState(err) != insufficientPrivilege {
			t.Errorf("%s as the app: %v, want insufficient_privilege", sql, err)
		}
	}
	if _, err := pool(t, s.migrator()).Exec(t.Context(), `CREATE ROLE evil`); sqlState(err) != insufficientPrivilege {
		t.Errorf("CREATE ROLE as the migrator: %v, want insufficient_privilege", err)
	}
}

func TestRollbackKeepsNewerTablePrivileges(t *testing.T) {
	s := newRoleSetup(t)
	s.roles(t)
	s.migrate(t)
	migrator := pool(t, s.migrator())
	exec(t, migrator, `CREATE TABLE payments (id INT)`)
	exec(t, migrator, `GRANT SELECT, INSERT ON payments TO orders_app`)
	exec(t, migrator, `UPDATE schema_migrations SET version = version + 1`)

	s.roles(t)
	s.migrate(t)
	exec(t, pool(t, s.app()), `INSERT INTO payments VALUES (1)`)
	checkAppRole(t, s)
}

func TestAppThatCanCreateSchemasIsRejected(t *testing.T) {
	s := newRoleSetup(t)
	s.roles(t)
	exec(t, pool(t, s.master()), `GRANT CREATE ON DATABASE `+s.database+` TO orders_app`)
	if err := setupRoles(t.Context(), s.master(), s.migratorPassword, s.appPassword); err == nil {
		t.Fatal("orders_app with CREATE on the database was accepted")
	}
}

func TestAppInTheMigratorRoleIsRejected(t *testing.T) {
	s := newRoleSetup(t)
	s.roles(t)
	master := pool(t, s.master())
	exec(t, master, `GRANT orders_migrator TO orders_app`)
	defer exec(t, master, `REVOKE orders_migrator FROM orders_app`)
	if err := setupRoles(t.Context(), s.master(), s.migratorPassword, s.appPassword); err == nil {
		t.Fatal("orders_app as a member of orders_migrator was accepted")
	}
}

func TestPasswordRotationNeedsNoRestart(t *testing.T) {
	s := newRoleSetup(t)
	s.roles(t)
	s.migrate(t)
	file := filepath.Join(t.TempDir(), "uri")
	write := func() {
		if err := os.WriteFile(file, []byte(s.app()), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	write()
	t.Setenv("DATABASE_URL_FILE", file)
	db, err := newPool(t.Context())
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(db.Close)
	order := func() int { return createOrder(db, nil).Code }
	if code := order(); code != http.StatusCreated {
		t.Fatalf("before the rotation: %d", code)
	}

	s.appPassword = rand.Text()
	s.roles(t)
	if code := order(); code != http.StatusCreated {
		t.Fatalf("open connection after the rotation: %d", code)
	}
	// New connections fail until the kubelet has updated the file.
	db.Reset()
	const invalidPassword = "28P01"
	if err := db.Ping(t.Context()); sqlState(err) != invalidPassword {
		t.Fatalf("new connection with the old password: %v, want invalid_password", err)
	}
	write()
	if code := order(); code != http.StatusCreated {
		t.Fatalf("new connection after the file changed: %d", code)
	}
}
