package control

import (
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"sync"
	"time"

	_ "github.com/jackc/pgx/v5/stdlib"
	"remotedesktop/control/migrations"
)

// Store commits the callback atomically. A returned error rolls back every write.
type Store interface {
	Update(context.Context, func(Records) error) error
	Close() error
}
type Records interface {
	Get(string, string) ([]byte, error)
	Set(string, string, []byte, int64) error
	Delete(string, string) error
	Keys(string) ([]string, error)
	Prune(int64) error
}
type rowKey struct{ bucket, id string }
type row struct {
	value   []byte
	expires int64
}
type Memory struct {
	mu   sync.Mutex
	rows map[rowKey]row
}

func NewMemory() *Memory       { return &Memory{rows: make(map[rowKey]row)} }
func (m *Memory) Close() error { return nil }

type memoryTx struct {
	base    map[rowKey]row
	changes map[rowKey]row
}

func (m *Memory) Update(ctx context.Context, f func(Records) error) error {
	m.mu.Lock()
	defer m.mu.Unlock()
	t := &memoryTx{m.rows, make(map[rowKey]row)}
	if err := f(t); err != nil {
		return err
	}
	if err := ctx.Err(); err != nil {
		return err
	}
	for k, v := range t.changes {
		if v.value == nil {
			delete(m.rows, k)
		} else {
			m.rows[k] = v
		}
	}
	return nil
}
func (t *memoryTx) Get(b, id string) ([]byte, error) {
	k := rowKey{b, id}
	r, ok := t.changes[k]
	if !ok {
		r = t.base[k]
	}
	return r.value, nil
}
func (t *memoryTx) Set(b, id string, v []byte, exp int64) error {
	t.changes[rowKey{b, id}] = row{v, exp}
	return nil
}
func (t *memoryTx) Delete(b, id string) error { t.changes[rowKey{b, id}] = row{}; return nil }
func (t *memoryTx) Keys(b string) ([]string, error) {
	ids := map[string]bool{}
	for k := range t.base {
		if k.bucket == b {
			ids[k.id] = true
		}
	}
	for k, r := range t.changes {
		if k.bucket == b {
			ids[k.id] = r.value != nil
		}
	}
	var out []string
	for k, ok := range ids {
		if ok {
			out = append(out, k)
		}
	}
	return out, nil
}
func (t *memoryTx) Prune(now int64) error {
	for k, r := range t.base {
		if r.expires > 0 && r.expires <= now {
			// A spent refresh digest must still identify a family whose
			// lifetime has slid past this credential's original expiry.
			if k.bucket == "refresh" {
				var c credential
				if err := json.Unmarshal(r.value, &c); err != nil {
					return err
				}
				if f := t.base[rowKey{"family", c.Family}]; c.Spent && f.expires > now {
					r.expires = f.expires
					t.changes[k] = r
					continue
				}
			}
			t.changes[k] = row{}
		}
	}
	return nil
}

type Postgres struct{ db *sql.DB }

func OpenPostgres(ctx context.Context, url string) (*Postgres, error) {
	db, e := sql.Open("pgx", url)
	if e != nil {
		return nil, e
	}
	if _, e = db.ExecContext(ctx, migrations.Initial); e != nil {
		db.Close()
		return nil, e
	}
	return &Postgres{db}, nil
}
func (p *Postgres) Close() error { return p.db.Close() }
func (p *Postgres) Update(ctx context.Context, f func(Records) error) error {
	t, e := p.db.BeginTx(ctx, nil)
	if e != nil {
		return e
	}
	defer t.Rollback()
	if _, e = t.ExecContext(ctx, "SELECT pg_advisory_xact_lock(69840123)"); e != nil {
		return e
	}
	if e = f(pgTx{ctx, t}); e != nil {
		return e
	}
	return t.Commit()
}

type pgTx struct {
	ctx context.Context
	t   *sql.Tx
}

func (p pgTx) Get(b, id string) ([]byte, error) {
	var v []byte
	e := p.t.QueryRowContext(p.ctx, "SELECT value FROM control_records WHERE bucket=$1 AND id=$2", b, id).Scan(&v)
	if errors.Is(e, sql.ErrNoRows) {
		return nil, nil
	}
	return v, e
}
func (p pgTx) Set(b, id string, v []byte, exp int64) error {
	_, e := p.t.ExecContext(p.ctx, "INSERT INTO control_records(bucket,id,value,expires) VALUES($1,$2,$3,$4) ON CONFLICT(bucket,id) DO UPDATE SET value=EXCLUDED.value,expires=EXCLUDED.expires", b, id, string(v), exp)
	return e
}
func (p pgTx) Delete(b, id string) error {
	_, e := p.t.ExecContext(p.ctx, "DELETE FROM control_records WHERE bucket=$1 AND id=$2", b, id)
	return e
}
func (p pgTx) Keys(b string) ([]string, error) {
	r, e := p.t.QueryContext(p.ctx, "SELECT id FROM control_records WHERE bucket=$1", b)
	if e != nil {
		return nil, e
	}
	defer r.Close()
	var keys []string
	for r.Next() {
		var k string
		if e = r.Scan(&k); e != nil {
			return nil, e
		}
		keys = append(keys, k)
	}
	return keys, r.Err()
}
func (p pgTx) Prune(now int64) error {
	// Keep replay detection intact for sliding families without extending
	// the lifetime of unused bearer credentials.
	_, err := p.t.ExecContext(p.ctx, `UPDATE control_records AS r SET expires=f.expires
        FROM control_records AS f
        WHERE r.bucket='refresh' AND r.expires>0 AND r.expires<=$1
          AND r.value->>'Spent'='true' AND f.bucket='family'
          AND f.id=r.value->>'Family' AND f.expires>$1`, now)
	if err != nil {
		return err
	}
	_, e := p.t.ExecContext(p.ctx, "DELETE FROM control_records WHERE expires>0 AND expires<=$1", now)
	return e
}

// unit retains the first storage error; callers never publish events before commit.
type unit struct {
	adminActor string
	auditedEnd map[string]bool
	r          Records
	err        error
	now        time.Time
	after      []func()
}

func (u *unit) get(b, key string, dst any) bool {
	if u.err != nil {
		return false
	}
	var raw []byte
	raw, u.err = u.r.Get(b, key)
	if len(raw) == 0 || u.err != nil {
		return false
	}
	u.err = json.Unmarshal(raw, dst)
	return u.err == nil
}
func (u *unit) put(b, key string, value any, until int64) {
	if u.err != nil {
		return
	}
	raw, e := json.Marshal(value)
	if e == nil {
		e = u.r.Set(b, key, raw, until)
	}
	u.err = e
}
func (u *unit) del(b, key string) {
	if u.err == nil {
		u.err = u.r.Delete(b, key)
	}
}
func (u *unit) keys(b string) []string {
	if u.err != nil {
		return nil
	}
	var k []string
	k, u.err = u.r.Keys(b)
	return k
}
func (u *unit) onCommit(f func()) { u.after = append(u.after, f) }
