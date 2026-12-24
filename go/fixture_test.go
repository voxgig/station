package station_test

// The quickstarts against a REAL generated go SDK (taskpad, from
// tools/fixtures.sh) and the taskpad test server. A go SDK cannot be
// imported here, so each case runs testdata/fixture in a process of its
// own, built against the SDK and this checkout. Without an SDK the suite
// skips, unless STATION_REQUIRE_SDKS is set.

import (
	"bytes"
	"encoding/json"
	"fmt"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

const (
	fixtureKey         = "taskpad-key-101"
	fixturePort        = "8938"
	fixtureBase        = "http://localhost:" + fixturePort
	fixturePlaceholder = "[station:taskpad]"
)

func TestFixture(t *testing.T) {
	sdk := fixtureSDK(t)
	app := buildFixtureApp(t, sdk)
	serveTaskpad(t)

	t.Run("two lines: the generated constructor on the station's options", func(t *testing.T) {
		got := runFixture(t, app, "list", true)
		if count(got) < 1 {
			t.Fatalf("no todos: %v", got)
		}
		wire, op := kinds(got, "http"), kinds(got, "op")
		if 1 != len(wire) || 1 != len(op) {
			t.Fatalf("want one http and one op event, got %v", got["events"])
		}
		if nil == wire[0]["corr"] || wire[0]["corr"] != op[0]["corr"] {
			t.Fatalf("http and op events do not share a corr: %v", got["events"])
		}
		if 200.0 != at(wire[0], "http", "status") {
			t.Fatalf("status: %v", wire[0])
		}
		if "todo" != at(op[0], "op", "entity") || "list" != at(op[0], "op", "op") ||
			"ok" != at(op[0], "op", "outcome") {
			t.Fatalf("op event: %v", op[0])
		}
		if 1 != len(kinds(got, "construct")) || 1.0 != got["plugins"] {
			t.Fatalf("want one construction and one plugin: %v", got)
		}
	})

	t.Run("options and prepare never hold the key", func(t *testing.T) {
		got := runFixture(t, app, "prepare", true)
		if strings.Contains(jsonOf(got["apikey"]), fixtureKey) {
			t.Fatalf("apikey option: %v", got["apikey"])
		}
		if strings.Contains(got["fetchdef"].(string), fixtureKey) {
			t.Fatalf("the prepared request holds the key: %v", got["fetchdef"])
		}
		// And the wire still gets the real value, which the transport places.
		if count(got) < 1 {
			t.Fatalf("no todos: %v", got)
		}
		if raw, _ := json.Marshal(got["events"]); bytes.Contains(raw, []byte(fixtureKey)) {
			t.Fatalf("an event holds the key: %s", raw)
		}
	})

	t.Run("a named instance is constructed with the placeholder", func(t *testing.T) {
		got := runFixture(t, app, "named", true)
		if fixturePlaceholder != got["apikey"] {
			t.Fatalf("apikey option: %v", got["apikey"])
		}
		if !strings.Contains(got["headers"].(string), fixturePlaceholder) {
			t.Fatalf("prepared headers: %v", got["headers"])
		}
		if strings.Contains(got["fetchdef"].(string), fixtureKey) {
			t.Fatalf("the prepared request holds the key: %v", got["fetchdef"])
		}
		if count(got) < 1 {
			t.Fatalf("no todos: %v", got)
		}
	})

	t.Run("a resident credential is hoisted", func(t *testing.T) {
		got := runFixture(t, app, "hoist", false, fixtureKey)
		if strings.Contains(jsonOf(got["apikey"]), fixtureKey) {
			t.Fatalf("the SDK holds the key: %v", got["apikey"])
		}
		if count(got) < 1 {
			t.Fatalf("no todos: %v", got)
		}
		warns := 0
		for _, e := range kinds(got, "station") {
			if strings.Contains(fmt.Sprint(at(e, "meta", "warn")), "hoisted") {
				warns++
			}
		}
		if 1 != warns {
			t.Fatalf("want one hoisting warning: %v", got["events"])
		}
	})

	t.Run("a missing secret is station_secret_no_value on the op path", func(t *testing.T) {
		got := runFixture(t, app, "nosecret", false)
		if !strings.Contains(fmt.Sprint(got["err"]), "station_secret_no_value") {
			t.Fatalf("err: %v", got["err"])
		}
		errs := kinds(got, "error")
		if 1 != len(errs) || "station_secret_no_value" != at(errs[0], "err", "code") {
			t.Fatalf("want one station_secret_no_value event: %v", got["events"])
		}
	})

	t.Run("a list as the station feature's secret option names the credentials", func(t *testing.T) {
		t.Setenv("A_B", fixtureKey)
		got := runFixture(t, app, "listsecret", false)
		if "a.b" != got["secretname"] || count(got) < 1 {
			t.Fatalf("the list's first name did not reach resolution: %v", got)
		}
	})

	t.Run("the descriptor comes from the embedded config", func(t *testing.T) {
		got := runFixture(t, app, "descriptor", true)
		d, _ := got["descriptor"].(map[string]any)
		for k, want := range map[string]any{
			"slug": "taskpad", "envtoken": "TASKPAD", "target": "go", "version": "0.0.1",
		} {
			if want != d[k] {
				t.Fatalf("descriptor %s: %v", k, d[k])
			}
		}
		if "taskpad.apikey" != at(d, "auth", "secretname") {
			t.Fatalf("descriptor auth: %v", d["auth"])
		}
		entities, _ := d["entities"].(map[string]any)
		if 1 != len(entities) || nil == at(entities, "todo", "ops", "list") {
			t.Fatalf("descriptor entities: %v", entities)
		}
		if !strings.HasPrefix(fmt.Sprint(got["canonical"]), `{"auth":`) {
			t.Fatalf("canonical descriptor: %v", got["canonical"])
		}
	})

	t.Run("the test feature stays mocked", func(t *testing.T) {
		got := runFixture(t, app, "mock", true)
		if "mock" != got["title"] {
			t.Fatalf("title: %v", got)
		}
		if 1 != len(kinds(got, "http")) {
			t.Fatalf("want one http event: %v", got["events"])
		}
		if raw, _ := json.Marshal(got["events"]); bytes.Contains(raw, []byte(fixtureKey)) {
			t.Fatalf("an event holds the key: %s", raw)
		}
	})

	t.Run("a failed operation emits one op event", func(t *testing.T) {
		got := runFixture(t, app, "failedop", true)
		if nil == got["err"] {
			t.Fatalf("the load of a missing todo succeeded: %v", got)
		}
		op := kinds(got, "op")
		if 1 != len(op) || "load" != at(op[0], "op", "op") || "err" != at(op[0], "op", "outcome") {
			t.Fatalf("want one failed load: %v", got["events"])
		}
	})

	t.Run("a tap sees the traffic, and status names the plugin", func(t *testing.T) {
		got := runFixture(t, app, "tap", true)
		seen := fmt.Sprint(got["seen"])
		if !strings.Contains(seen, "http") || !strings.Contains(seen, "op") {
			t.Fatalf("the tap saw %v", seen)
		}
		status, _ := got["status"].(map[string]any)
		if "solo" != status["mode"] {
			t.Fatalf("mode: %v", status["mode"])
		}
		want := `[{"api":"taskpad","name":"taskpad","rung":"R1","slug":"taskpad"}]`
		if raw, _ := json.Marshal(status["plugins"]); want != string(raw) {
			t.Fatalf("plugins: %s", raw)
		}
	})

	t.Run("the options hold no secret after a live request", func(t *testing.T) {
		got := runFixture(t, app, "list", true)
		for _, printed := range got["options"].([]any) {
			if strings.Contains(printed.(string), fixtureKey) {
				t.Fatalf("the printed options hold the key: %v", printed)
			}
		}
	})

	t.Run("an import registers the SDK, so sdk() builds it by name", func(t *testing.T) {
		got := runFixture(t, app, "byname", true)
		if `["taskpad"]` != jsonOf(got["before"]) || `["taskpad"]` != jsonOf(got["after"]) {
			t.Fatalf("provided: %v then %v", got["before"], got["after"])
		}
		if count(got) < 1 {
			t.Fatalf("no todos: %v", got)
		}
		if `[200]` != jsonOf(statuses(got)) {
			t.Fatalf("http statuses: %v", statuses(got))
		}
	})

	t.Run("an operation the allowlist does not admit is refused before its request", func(t *testing.T) {
		got := runFixture(t, app, "refused", true)
		if !strings.Contains(fmt.Sprint(got["err"]), "station_op_allow") {
			t.Fatalf("err: %v", got["err"])
		}
		if 0 != len(kinds(got, "http")) {
			t.Fatalf("the refused operation reached the wire: %v", got["events"])
		}
		// One refusal: the operation ends at PrePoint, so the transport,
		// which would refuse it again, never sees it.
		errs := kinds(got, "error")
		if 1 != len(errs) || "station_op_allow" != at(errs[0], "err", "code") {
			t.Fatalf("want one station_op_allow event: %v", got["events"])
		}
	})

	t.Run("a package key is not honoured: one warning, and the import still serves", func(t *testing.T) {
		got := runFixture(t, app, "bypackage", true)
		warns := 0
		for _, e := range kinds(got, "station") {
			if strings.Contains(fmt.Sprint(at(e, "meta", "warn")), "`package` is not honoured") {
				warns++
			}
		}
		if 1 != warns {
			t.Fatalf("want one warning about the package key: %v", got["events"])
		}
		if count(got) < 1 || `[200]` != jsonOf(statuses(got)) {
			t.Fatalf("the SDK did not serve: %v", got)
		}
	})
}

func fixtureSDK(t *testing.T) string {
	root := os.Getenv("STATION_TEST_SDKS")
	if "" == root {
		root = "/home/user/voxgig-sdk"
	}
	dir, _ := filepath.Abs(filepath.Join(root, "taskpad-sdk", "go"))
	_, sdkErr := os.Stat(filepath.Join(dir, "taskpad_station.go"))
	_, nodeErr := exec.LookPath("node")
	if nil == sdkErr && nil == nodeErr {
		return dir
	}
	if "" != os.Getenv("STATION_REQUIRE_SDKS") {
		t.Fatalf("STATION_REQUIRE_SDKS is set but there is no generated go SDK "+
			"at %s, or no node for its server - run `make fixtures`", dir)
	}
	t.Skip("no generated go SDK (set STATION_TEST_SDKS)")
	return ""
}

// The app's module replaces every module this test was built from with its
// directory, so it builds against the same station, sekreto, plugin and
// struct, and reaches the network for nothing they provide.
func buildFixtureApp(t *testing.T, sdk string) string {
	list := exec.Command("go", "list", "-m", "-f", "{{.Path}} {{.Dir}}")
	mods, err := list.Output()
	if nil != err {
		t.Fatalf("go list -m: %v", err)
	}

	dir := t.TempDir()
	src, err := os.ReadFile(filepath.Join("testdata", "fixture", "main.go"))
	if nil != err {
		t.Fatal(err)
	}
	gomod := "module stationfixture\n\ngo 1.23\n\nrequire (\n" +
		"\tgithub.com/voxgig-sdk/taskpad-sdk/go v0.0.0\n" +
		"\tgithub.com/voxgig/station/go v0.0.0\n)\n\n" +
		"replace github.com/voxgig-sdk/taskpad-sdk/go => " + sdk + "\n"
	for _, line := range strings.Split(strings.TrimSpace(string(mods)), "\n") {
		if path, moddir, ok := strings.Cut(line, " "); ok && "" != moddir {
			gomod += "replace " + path + " => " + moddir + "\n"
		}
	}
	for name, body := range map[string][]byte{"main.go": src, "go.mod": []byte(gomod)} {
		if err := os.WriteFile(filepath.Join(dir, name), body, 0o644); nil != err {
			t.Fatal(err)
		}
	}

	bin := filepath.Join(dir, "fixture")
	build := exec.Command("go", "build", "-o", bin, ".")
	build.Dir = dir
	build.Env = append(os.Environ(), "GOWORK=off", "GOFLAGS=-mod=mod")
	if out, err := build.CombinedOutput(); nil != err {
		t.Fatalf("building the fixture app: %v\n%s\n%s", err, out, gomod)
	}
	return bin
}

func serveTaskpad(t *testing.T) {
	server := exec.Command("node", filepath.Join("..", "test", "api", "taskpad", "server.js"))
	server.Env = append(os.Environ(), "TASKPAD_APIKEY="+fixtureKey, "TASKPAD_PORT="+fixturePort)
	if err := server.Start(); nil != err {
		t.Fatal(err)
	}
	t.Cleanup(func() {
		_ = server.Process.Kill()
		_ = server.Wait()
	})
	for i := 0; i < 50; i++ {
		if res, err := http.Get(fixtureBase + "/api/todo"); nil == err {
			res.Body.Close()
			return
		}
		time.Sleep(100 * time.Millisecond)
	}
	t.Fatal("the taskpad server did not start")
}

func runFixture(t *testing.T, app, scenario string, withKey bool, args ...string) map[string]any {
	t.Helper()
	env := []string{}
	for _, kv := range os.Environ() {
		if !strings.HasPrefix(kv, "TASKPAD_APIKEY=") {
			env = append(env, kv)
		}
	}
	if withKey {
		env = append(env, "TASKPAD_APIKEY="+fixtureKey)
	}
	run := exec.Command(app, append([]string{scenario, fixtureBase}, args...)...)
	run.Dir = filepath.Dir(app)
	run.Env = env
	var stderr bytes.Buffer
	run.Stderr = &stderr
	out, err := run.Output()
	if nil != err {
		t.Fatalf("%s: %v\n%s", scenario, err, stderr.String())
	}
	got := map[string]any{}
	if err := json.Unmarshal(out, &got); nil != err {
		t.Fatalf("%s: %v\n%s", scenario, err, out)
	}
	return got
}

func kinds(got map[string]any, kind string) []map[string]any {
	out := []map[string]any{}
	events, _ := got["events"].([]any)
	for _, e := range events {
		if ev, _ := e.(map[string]any); kind == ev["kind"] {
			out = append(out, ev)
		}
	}
	return out
}

func statuses(got map[string]any) []any {
	out := []any{}
	for _, e := range kinds(got, "http") {
		out = append(out, at(e, "http", "status"))
	}
	return out
}

func at(m map[string]any, path ...string) any {
	var cur any = m
	for _, key := range path {
		next, _ := cur.(map[string]any)
		cur = next[key]
	}
	return cur
}

func count(got map[string]any) float64 {
	n, _ := got["count"].(float64)
	return n
}

func jsonOf(v any) string {
	raw, _ := json.Marshal(v)
	return string(raw)
}
