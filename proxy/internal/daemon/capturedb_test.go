package daemon

import (
	"context"
	"database/sql"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"
	"time"
)

// --- §8.5: the optional SQLite capture store ---------------------------

func fileProxy(t *testing.T, cfgPath string, file string) (*httptest.Server, *Server) {
	t.Helper()
	ts, srv := newTestProxyServer(t, func(c *Config) {
		c.StationConfigPath = cfgPath
		c.CaptureFile = file
	})
	if resp := call(t, ts, http.MethodPost, "/v1/approve/voxgig-solardemo", "", nil, ""); resp.StatusCode != http.StatusOK {
		t.Fatalf("approve: %d", resp.StatusCode)
	}
	return ts, srv
}

func stopProxy(ts *httptest.Server, srv *Server) {
	ts.Close()
	srv.Close()
}

func entryIDs(entries []*CaptureEntry) []uint64 {
	ids := []uint64{}
	for _, e := range entries {
		ids = append(ids, e.ID)
	}
	return ids
}

func fileIDs(t *testing.T, cs *CaptureStore) []uint64 {
	t.Helper()
	cs.mu.Lock()
	defer cs.mu.Unlock()
	rows, err := cs.file.conn.QueryContext(context.Background(), "SELECT id FROM captures ORDER BY id")
	if err != nil {
		t.Fatal(err)
	}
	defer rows.Close()
	ids := []uint64{}
	for rows.Next() {
		var id uint64
		if err := rows.Scan(&id); err != nil {
			t.Fatal(err)
		}
		ids = append(ids, id)
	}
	return ids
}

func fileBytes(t *testing.T, file string) string {
	t.Helper()
	var all []byte
	for _, name := range []string{file, file + "-wal", file + "-journal"} {
		data, err := os.ReadFile(name)
		if err != nil && !os.IsNotExist(err) {
			t.Fatal(err)
		}
		all = append(all, data...)
	}
	return string(all)
}

func TestCaptureFileOutlivesARestart(t *testing.T) {
	up := newUpstream(t)
	up.respond = func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("X-Echo", "seen: "+testSecret)
		fmt.Fprintf(w, `{"planet":"mercury","echo":%q}`, testSecret)
	}
	cfgPath := stationJSONFor(t, `"127.0.0.1"`, "proxy", "full")
	file := filepath.Join(t.TempDir(), "state", "captures.db")

	ts, srv := fileProxy(t, cfgPath, file)
	session, binding := registerInstance(t, ts, "voxgig-solardemo", up.ts.URL)
	for _, path := range []string{"/planet/p1", "/planet/p2"} {
		resp := forward(t, ts, session, map[string]string{"Station-Grant": binding["grant"].(string)},
			envelope(t, up.ts.URL+path, "GET", map[string]any{
				"Authorization": "Bearer [station:voxgig-solardemo]",
			}, ""))
		if resp.StatusCode != http.StatusOK {
			t.Fatalf("forward status = %d", resp.StatusCode)
		}
	}
	before := srv.captures.Snapshot()

	running := fileBytes(t, file)
	if !strings.Contains(running, "mercury") {
		t.Fatal("the file holds no capture while the daemon runs")
	}
	if strings.Contains(running, testSecret) {
		t.Fatal("the secret reached the capture file")
	}
	stopProxy(ts, srv)
	if stopped := fileBytes(t, file); !strings.Contains(stopped, "mercury") || strings.Contains(stopped, testSecret) {
		t.Fatal("the file, once closed, lacks its captures or holds the secret")
	}

	ts, srv = fileProxy(t, cfgPath, file)
	after := srv.captures.Snapshot()
	if !reflect.DeepEqual(entryIDs(after), []uint64{1, 2}) {
		t.Fatalf("restored ids = %v, want [1 2]", entryIDs(after))
	}
	for i := range before {
		was, _ := json.Marshal(before[i])
		is, _ := json.Marshal(after[i])
		if string(was) != string(is) {
			t.Errorf("capture %d changed across the restart:\n%s\n%s", before[i].ID, was, is)
		}
	}
	if !after[0].Injected {
		t.Error("injected did not outlive the restart")
	}

	st := decode(t, call(t, ts, http.MethodGet, "/v1/status", "", nil, ""))["captures"].(map[string]any)
	if st["store"] != "sqlite" || st["file"] != file || st["restored"] != float64(2) {
		t.Errorf("status captures = %v, want the sqlite store at %s with 2 restored", st, file)
	}

	t.Run("a replay after the restart places the credential again", func(t *testing.T) {
		registerInstance(t, ts, "voxgig-solardemo", up.ts.URL)
		payload, isErr := agentTool(t, ts, "station_replay", map[string]any{"id": 1})
		if isErr || payload["status"] != float64(200) || payload["capture"] != float64(3) {
			t.Fatalf("replay = %v, want status 200 as capture 3", payload)
		}
		if got := up.last(t).Headers.Get("Authorization"); got != "Bearer "+testSecret {
			t.Errorf("upstream Authorization = %q", got)
		}
	})

	t.Run("ids go on from where the file left them", func(t *testing.T) {
		stopProxy(ts, srv)
		ts, srv = fileProxy(t, cfgPath, file)
		session, binding := registerInstance(t, ts, "voxgig-solardemo", up.ts.URL)
		resp := forward(t, ts, session, map[string]string{"Station-Grant": binding["grant"].(string)},
			envelope(t, up.ts.URL+"/planet/p3", "GET", nil, ""))
		if resp.StatusCode != http.StatusOK {
			t.Fatalf("forward status = %d", resp.StatusCode)
		}
		if got := entryIDs(srv.captures.Snapshot()); !reflect.DeepEqual(got, []uint64{1, 2, 3, 4}) {
			t.Errorf("ids = %v, want [1 2 3 4]", got)
		}
	})
}

func TestCaptureFileRetention(t *testing.T) {
	top := t
	clock := &fakeClock{t: time.Date(2026, 12, 16, 9, 0, 0, 0, time.UTC)}
	file := filepath.Join(t.TempDir(), "captures.db")
	open := func(t *testing.T, entries int, age time.Duration) *CaptureStore {
		t.Helper()
		cs, err := openCaptureStore(Config{CaptureFile: file, CaptureMaxEntries: entries,
			CaptureMaxBytes: 1 << 30, CaptureMaxAge: age, Now: clock.Now})
		if err != nil {
			t.Fatal(err)
		}
		top.Cleanup(func() { cs.Close() })
		return cs
	}
	add := func(cs *CaptureStore) uint64 {
		return cs.Add(&CaptureEntry{Plugin: "p",
			ReqMethod: "GET", ReqURL: "http://127.0.0.1/planet", Replayable: true})
	}
	same := func(t *testing.T, cs *CaptureStore, want ...uint64) {
		t.Helper()
		if want == nil {
			want = []uint64{}
		}
		if got := entryIDs(cs.Snapshot()); !reflect.DeepEqual(got, want) {
			t.Errorf("held = %v, want %v", got, want)
		}
		if got := fileIDs(t, cs); !reflect.DeepEqual(got, want) {
			t.Errorf("in the file = %v, want %v", got, want)
		}
	}

	cs := open(t, 3, 0)
	for i := 0; i < 5; i++ {
		add(cs)
	}
	same(t, cs, 3, 4, 5)

	t.Run("a restart takes the file back, and ids go on", func(t *testing.T) {
		cs.Close()
		cs = open(t, 3, 0)
		same(t, cs, 3, 4, 5)
		if st := cs.Stats(); st.Restored != 3 || st.Store != "sqlite" || st.File != file {
			t.Errorf("stats = %+v", st)
		}
		if id := add(cs); id != 6 {
			t.Errorf("next id = %d, want 6", id)
		}
		same(t, cs, 4, 5, 6)
	})

	t.Run("a smaller bound at restart evicts at once", func(t *testing.T) {
		cs.Close()
		cs = open(t, 2, 0)
		same(t, cs, 5, 6)
		if st := cs.Stats(); st.Restored != 3 || st.Evicted != 1 {
			t.Errorf("restored %d, evicted %d, want 3 and 1", st.Restored, st.Evicted)
		}
	})

	t.Run("the age bound evicts on a read, from the file too", func(t *testing.T) {
		cs.Close()
		cs = open(t, 10, time.Hour)
		clock.Advance(30 * time.Minute)
		add(cs)
		clock.Advance(45 * time.Minute)
		same(t, cs, 7)
		if st := cs.Stats(); st.Expired != 2 || st.MaxAgeSeconds != 3600 {
			t.Errorf("expired %d, maxAgeSeconds %d, want 2 and 3600", st.Expired, st.MaxAgeSeconds)
		}
	})

	t.Run("a restart drops what expired while the daemon was down", func(t *testing.T) {
		cs.Close()
		clock.Advance(2 * time.Hour)
		cs = open(t, 10, time.Hour)
		if n := held(cs); n != 0 {
			t.Errorf("restore holds %d captures, want none: it holds what its bounds keep", n)
		}
		same(t, cs)
		if st := cs.Stats(); st.Restored != 1 || st.Expired != 1 {
			t.Errorf("restored %d, expired %d, want 1 and 1", st.Restored, st.Expired)
		}
		if id := add(cs); id != 8 {
			t.Errorf("next id = %d, want 8: an id never names two captures", id)
		}
	})

	t.Run("the sweep drops an expired capture from an idle store", func(t *testing.T) {
		cs.Close()
		cs = open(t, 10, 2*time.Second)
		add(cs)
		clock.Advance(time.Minute)
		deadline := time.Now().Add(5 * time.Second)
		for len(fileIDs(t, cs)) > 0 && time.Now().Before(deadline) {
			time.Sleep(50 * time.Millisecond)
		}
		if got := fileIDs(t, cs); len(got) != 0 {
			t.Errorf("in the file = %v after the sweep, want none", got)
		}
	})

	t.Run("ids go on from a file that holds no capture", func(t *testing.T) {
		cs.Close()
		cs = open(t, 10, 0)
		same(t, cs)
		if id := add(cs); id != 10 {
			t.Errorf("next id = %d, want 10: an id never names two captures", id)
		}
	})

	t.Run("a smaller size bound at restart keeps the newest that fit, and nothing older", func(t *testing.T) {
		add(cs)
		cs.Add(&CaptureEntry{Plugin: "p", ReqMethod: "GET", ReqURL: "http://127.0.0.1/planet",
			ReqBody: strings.Repeat("b", 1000)})
		newest := add(cs)
		size := cs.Snapshot()[0].size
		cs.Close()
		var err error
		cs, err = openCaptureStore(Config{CaptureFile: file, CaptureMaxEntries: 10,
			CaptureMaxBytes: 3 * size, Now: clock.Now})
		if err != nil {
			t.Fatal(err)
		}
		top.Cleanup(func() { cs.Close() })
		if n := held(cs); n != 1 {
			t.Errorf("restore holds %d captures, want 1", n)
		}
		same(t, cs, newest)
		if st := cs.Stats(); st.Restored != 4 || st.Evicted != 3 || st.Bytes != size {
			t.Errorf("restored %d, evicted %d, bytes %d, want 4, 3 and %d: the captures older than one evicted go too",
				st.Restored, st.Evicted, st.Bytes, size)
		}
	})
}

func held(cs *CaptureStore) int {
	cs.mu.Lock()
	defer cs.mu.Unlock()
	return len(cs.entries)
}

func TestCaptureTime(t *testing.T) {
	top := t
	clock := &fakeClock{t: time.Date(2026, 12, 16, 9, 0, 0, int(900*time.Millisecond), time.UTC)}
	file := filepath.Join(t.TempDir(), "captures.db")
	open := func(t *testing.T) *CaptureStore {
		t.Helper()
		cs, err := openCaptureStore(Config{CaptureFile: file, CaptureMaxEntries: 10,
			CaptureMaxBytes: 1 << 30, CaptureMaxAge: 500 * time.Millisecond, Now: clock.Now})
		if err != nil {
			t.Fatal(err)
		}
		top.Cleanup(func() { cs.Close() })
		return cs
	}
	cs := open(t)
	id := cs.Add(&CaptureEntry{T: "2026-12-16T07:00:00Z", Plugin: "p", ReqMethod: "GET", ReqURL: "http://h/x"})

	t.Run("a capture takes the store's time as it is added", func(t *testing.T) {
		if got := cs.Snapshot(); len(got) != 1 || got[0].T != "2026-12-16T09:00:00.900Z" {
			t.Errorf("held = %+v, want capture %d at the clock's time, to the millisecond", got, id)
		}
	})

	t.Run("the age bound counts milliseconds, across a restart", func(t *testing.T) {
		clock.Advance(400 * time.Millisecond)
		cs.Close()
		cs = open(t)
		if got := entryIDs(cs.Snapshot()); !reflect.DeepEqual(got, []uint64{id}) {
			t.Errorf("held = %v at 400ms old, under a 500ms bound, want [%d]", got, id)
		}
		clock.Advance(200 * time.Millisecond)
		if got := entryIDs(cs.Snapshot()); len(got) != 0 {
			t.Errorf("held = %v at 600ms old, want none", got)
		}
	})
}

func TestCaptureFileRefusals(t *testing.T) {
	dir := t.TempDir()
	open := func(file string) (*CaptureStore, error) {
		return openCaptureStore(Config{CaptureFile: file, CaptureMaxEntries: 10, CaptureMaxBytes: 1 << 20, Now: time.Now})
	}
	refused := func(t *testing.T, file string, says string) {
		t.Helper()
		cs, err := open(file)
		if err == nil {
			cs.Close()
			t.Fatalf("opened, want a refusal that says %q", says)
		}
		if !strings.Contains(err.Error(), file) || !strings.Contains(err.Error(), says) {
			t.Errorf("error = %q, want it to name %s and say %q", err, file, says)
		}
	}
	tamper := func(t *testing.T, file string, stmt string) {
		t.Helper()
		cs, err := open(file)
		if err != nil {
			t.Fatal(err)
		}
		cs.Close()
		db, err := sql.Open("sqlite3", file)
		if err != nil {
			t.Fatal(err)
		}
		defer db.Close()
		if _, err := db.Exec(stmt); err != nil {
			t.Fatal(err)
		}
	}

	t.Run("a second daemon on the same file", func(t *testing.T) {
		file := filepath.Join(dir, "held.db")
		cs, err := open(file)
		if err != nil {
			t.Fatal(err)
		}
		defer cs.Close()
		refused(t, file, "another daemon holds it")
	})
	t.Run("a file that is not SQLite", func(t *testing.T) {
		file := filepath.Join(dir, "garbage.db")
		if err := os.WriteFile(file, []byte(strings.Repeat("not a database ", 400)), 0o600); err != nil {
			t.Fatal(err)
		}
		refused(t, file, "not a database")
	})
	t.Run("a file from a later daemon", func(t *testing.T) {
		file := filepath.Join(dir, "later.db")
		tamper(t, file, "UPDATE meta SET value = '2' WHERE key = 'schema'")
		refused(t, file, "it has schema 2, and this daemon reads schema 1")
	})
	t.Run("a capture that does not decode", func(t *testing.T) {
		file := filepath.Join(dir, "torn.db")
		tamper(t, file, "INSERT INTO captures (id, entry) VALUES (5, 'not json')")
		refused(t, file, "capture 5 does not decode")
	})
	t.Run("a path that reads as a URI names that file", func(t *testing.T) {
		sub := filepath.Join(dir, "odd")
		file := filepath.Join(sub, "x 1;%41#y?mode=memory&cache=shared.db")
		cs, err := open(file)
		if err != nil {
			t.Fatal(err)
		}
		cs.Add(&CaptureEntry{ReqMethod: "GET", ReqURL: "http://h/x"})
		cs.Close()
		names, err := os.ReadDir(sub)
		if err != nil {
			t.Fatal(err)
		}
		if len(names) != 1 || names[0].Name() != filepath.Base(file) {
			var got []string
			for _, n := range names {
				got = append(got, n.Name())
			}
			t.Fatalf("files = %q, want only %q", got, filepath.Base(file))
		}
		again, err := open(file)
		if err != nil {
			t.Fatal(err)
		}
		defer again.Close()
		if st := again.Stats(); st.Restored != 1 {
			t.Errorf("restored %d, want 1", st.Restored)
		}
	})

	t.Run("the file and its directory are the user's alone", func(t *testing.T) {
		file := filepath.Join(dir, "fresh", "captures.db")
		cs, err := open(file)
		if err != nil {
			t.Fatal(err)
		}
		defer cs.Close()
		cs.Add(&CaptureEntry{ReqMethod: "GET", ReqURL: "http://h/x"})
		for name, want := range map[string]os.FileMode{
			filepath.Dir(file): 0o700, file: 0o600, file + "-wal": 0o600,
		} {
			info, err := os.Stat(name)
			if err != nil {
				t.Fatal(err)
			}
			if got := info.Mode().Perm(); got != want {
				t.Errorf("%s mode = %o, want %o", filepath.Base(name), got, want)
			}
		}
	})
}

// A daemon that dies leaves its last writes in the write-ahead log, which
// the next daemon reads back.
func TestCaptureFileOutlivesACrash(t *testing.T) {
	dir := t.TempDir()
	file := filepath.Join(dir, "captures.db")
	cs, err := openCaptureStore(Config{CaptureFile: file, CaptureMaxEntries: 10, CaptureMaxBytes: 1 << 20, Now: time.Now})
	if err != nil {
		t.Fatal(err)
	}
	defer cs.Close()
	for i := 0; i < 3; i++ {
		cs.Add(&CaptureEntry{ReqMethod: "GET",
			ReqURL: fmt.Sprintf("http://h/planet/p%d", i)})
	}
	crashed := filepath.Join(dir, "crashed.db")
	for _, suffix := range []string{"", "-wal"} {
		data, err := os.ReadFile(file + suffix)
		if err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(crashed+suffix, data, 0o600); err != nil {
			t.Fatal(err)
		}
	}

	after, err := openCaptureStore(Config{CaptureFile: crashed, CaptureMaxEntries: 10, CaptureMaxBytes: 1 << 20, Now: time.Now})
	if err != nil {
		t.Fatal(err)
	}
	defer after.Close()
	if got := entryIDs(after.Snapshot()); !reflect.DeepEqual(got, []uint64{1, 2, 3}) {
		t.Fatalf("read back %v, want [1 2 3]", got)
	}
	if last := after.Find(3); last == nil || last.ReqURL != "http://h/planet/p2" {
		t.Errorf("capture 3 = %+v", last)
	}
}

func TestCaptureFileFailureKeepsTheExchange(t *testing.T) {
	cs, err := openCaptureStore(Config{CaptureFile: filepath.Join(t.TempDir(), "captures.db"),
		CaptureMaxEntries: 10, CaptureMaxBytes: 1 << 20, Now: time.Now})
	if err != nil {
		t.Fatal(err)
	}
	defer cs.Close()
	cs.file.conn.Close()
	id := cs.Add(&CaptureEntry{ReqMethod: "GET", ReqURL: "http://h/x"})
	if cs.Find(id) == nil {
		t.Fatal("a failed write lost the capture from memory")
	}
	if st := cs.Stats(); st.FileFailures != 1 || st.LastFileFailure == "" {
		t.Errorf("fileFailures %d, lastFileFailure %q, want the failure counted and named",
			st.FileFailures, st.LastFileFailure)
	}
}
