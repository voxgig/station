package daemon

import (
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strconv"
	"strings"

	"github.com/ncruces/go-sqlite3"
	_ "github.com/ncruces/go-sqlite3/driver"
	_ "github.com/ncruces/go-sqlite3/embed"
)

// captureSchema is the layout this daemon writes; a file from a later one
// is refused rather than read wrong.
const captureSchema = 1

// captureDB mirrors the capture store into a SQLite file, so captures
// outlive a restart. One connection holds the file for the daemon's life.
type captureDB struct {
	path string
	db   *sql.DB
	conn *sql.Conn
}

func openCaptureDB(path string) (*captureDB, error) {
	fail := func(err error) error { return fmt.Errorf("capture store %s: %w", path, err) }
	uri, err := captureURI(path)
	if err != nil {
		return nil, fail(err)
	}
	if err := os.MkdirAll(filepath.Dir(path), 0o700); err != nil {
		return nil, fail(err)
	}
	f, err := os.OpenFile(path, os.O_RDWR|os.O_CREATE, 0o600)
	if err != nil {
		return nil, fail(err)
	}
	f.Close()

	db, err := sql.Open("sqlite3", uri)
	if err != nil {
		return nil, fail(err)
	}
	ctx := context.Background()
	conn, err := db.Conn(ctx)
	if err != nil {
		db.Close()
		return nil, fail(err)
	}
	d := &captureDB{path: path, db: db, conn: conn}
	if err := d.prepare(ctx); err != nil {
		d.close()
		if isBusy(err) {
			return nil, fail(errors.New("another daemon holds it"))
		}
		return nil, fail(err)
	}
	return d, nil
}

// prepare takes the file's lock for good, by locking_mode, before its
// first write, so a second daemon on the same file is refused.
func (d *captureDB) prepare(ctx context.Context) error {
	for _, pragma := range []string{
		"PRAGMA locking_mode = EXCLUSIVE",
		"PRAGMA busy_timeout = 0",
		"PRAGMA journal_mode = WAL",
		"PRAGMA synchronous = NORMAL",
	} {
		if _, err := d.conn.ExecContext(ctx, pragma); err != nil {
			return err
		}
	}
	tx, err := d.conn.BeginTx(ctx, nil)
	if err != nil {
		return err
	}
	defer tx.Rollback()
	for _, stmt := range []string{
		"CREATE TABLE IF NOT EXISTS meta (key TEXT PRIMARY KEY, value TEXT NOT NULL)",
		"CREATE TABLE IF NOT EXISTS captures (id INTEGER PRIMARY KEY, entry TEXT NOT NULL)",
	} {
		if _, err := tx.ExecContext(ctx, stmt); err != nil {
			return err
		}
	}
	var schema string
	err = tx.QueryRowContext(ctx, "SELECT value FROM meta WHERE key = 'schema'").Scan(&schema)
	switch {
	case errors.Is(err, sql.ErrNoRows):
		if _, err := tx.ExecContext(ctx, "INSERT INTO meta (key, value) VALUES ('schema', ?)",
			strconv.Itoa(captureSchema)); err != nil {
			return err
		}
	case err != nil:
		return err
	case schema != strconv.Itoa(captureSchema):
		return fmt.Errorf("it has schema %s, and this daemon reads schema %d", schema, captureSchema)
	}
	return tx.Commit()
}

// load reads every capture back, oldest first, with the next id to give.
func (d *captureDB) load() ([]*CaptureEntry, uint64, error) {
	ctx := context.Background()
	var next uint64
	var text string
	err := d.conn.QueryRowContext(ctx, "SELECT value FROM meta WHERE key = 'next'").Scan(&text)
	switch {
	case errors.Is(err, sql.ErrNoRows):
	case err != nil:
		return nil, 0, err
	default:
		if next, err = strconv.ParseUint(text, 10, 64); err != nil {
			return nil, 0, fmt.Errorf("its next capture id %q is not a number", text)
		}
	}

	rows, err := d.conn.QueryContext(ctx, "SELECT id, entry FROM captures ORDER BY id")
	if err != nil {
		return nil, 0, err
	}
	defer rows.Close()
	var entries []*CaptureEntry
	for rows.Next() {
		var id int64
		if err := rows.Scan(&id, &text); err != nil {
			return nil, 0, err
		}
		e := &CaptureEntry{}
		if err := json.Unmarshal([]byte(text), e); err != nil {
			return nil, 0, fmt.Errorf("capture %d does not decode: %v", id, err)
		}
		e.ID = uint64(id)
		entries = append(entries, e)
		if e.ID > next {
			next = e.ID
		}
	}
	return entries, next, rows.Err()
}

// add writes e, unless the bounds evicted it at once, records next, and
// deletes every capture through gone, the newest the bounds evicted.
func (d *captureDB) add(e *CaptureEntry, next uint64, gone uint64) error {
	ctx := context.Background()
	tx, err := d.conn.BeginTx(ctx, nil)
	if err != nil {
		return err
	}
	defer tx.Rollback()
	if e.ID > gone {
		text, err := json.Marshal(e)
		if err != nil {
			return err
		}
		if _, err := tx.ExecContext(ctx, "INSERT INTO captures (id, entry) VALUES (?, ?)",
			int64(e.ID), string(text)); err != nil {
			return err
		}
	}
	if _, err := tx.ExecContext(ctx, "INSERT OR REPLACE INTO meta (key, value) VALUES ('next', ?)",
		strconv.FormatUint(next, 10)); err != nil {
		return err
	}
	if gone > 0 {
		if _, err := tx.ExecContext(ctx, "DELETE FROM captures WHERE id <= ?", int64(gone)); err != nil {
			return err
		}
	}
	return tx.Commit()
}

// drop deletes every capture through gone.
func (d *captureDB) drop(gone uint64) error {
	_, err := d.conn.ExecContext(context.Background(), "DELETE FROM captures WHERE id <= ?", int64(gone))
	return err
}

func (d *captureDB) close() error {
	err := d.conn.Close()
	if cerr := d.db.Close(); err == nil {
		err = cerr
	}
	return err
}

// captureURI names the file by a URI, so no character of its path reads
// as a query, and modeof gives the write-ahead log the file's own mode.
func captureURI(path string) (string, error) {
	abs, err := filepath.Abs(path)
	if err != nil {
		return "", err
	}
	var b strings.Builder
	for _, c := range []byte(abs) {
		if c == '/' || c == '\\' || c == ':' || c == '.' || c == '-' || c == '_' ||
			'a' <= c && c <= 'z' || 'A' <= c && c <= 'Z' || '0' <= c && c <= '9' {
			b.WriteByte(c)
		} else {
			fmt.Fprintf(&b, "%%%02X", c)
		}
	}
	return "file:" + b.String() + "?modeof=" + b.String(), nil
}

func isBusy(err error) bool {
	return errors.Is(err, sqlite3.BUSY)
}
