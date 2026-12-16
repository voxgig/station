package station_test

import (
	"bufio"
	"encoding/json"
	"errors"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"reflect"
	"strconv"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/voxgig/station/go/station"
)

// station-attach.md §8: the library against the real daemon from proxy/,
// built with `make -C proxy build`. It skips, naming why, when absent.

const daemonValue = "sk_live_daemon_7"

func daemonBin(t *testing.T) string {
	t.Helper()
	bin := os.Getenv("STATION_PROXY_BIN")
	if "" == bin {
		bin, _ = filepath.Abs(filepath.Join("..", "proxy", "voxgig-station"))
	}
	if _, err := os.Stat(bin); nil != err {
		t.Skipf("no daemon at %s (make -C proxy build)", bin)
	}
	return bin
}

var loopback = &http.Client{Transport: &http.Transport{Proxy: nil}}

type wireClient struct {
	url   string
	token string
}

func (wire wireClient) call(t *testing.T, method string, path string, body any) map[string]any {
	t.Helper()
	var reader io.Reader
	if nil != body {
		text, _ := json.Marshal(body)
		reader = strings.NewReader(string(text))
	}
	req, _ := http.NewRequest(method, wire.url+path, reader)
	req.Header.Set("Authorization", "Bearer "+wire.token)
	req.Header.Set("Station-Protocol", "1")
	res, err := loopback.Do(req)
	if nil != err {
		t.Fatalf("%s %s: %v", method, path, err)
	}
	defer res.Body.Close()
	var out map[string]any
	if err := json.NewDecoder(res.Body).Decode(&out); nil != err {
		t.Fatalf("%s %s: %v", method, path, err)
	}
	return out
}

func writeJSON(t *testing.T, file string, value any) {
	t.Helper()
	text, _ := json.Marshal(value)
	if err := os.WriteFile(file, text, 0o600); nil != err {
		t.Fatal(err)
	}
}

func readTrimmed(t *testing.T, file string) string {
	t.Helper()
	text, err := os.ReadFile(file)
	if nil != err {
		t.Fatal(err)
	}
	return strings.TrimSpace(string(text))
}

func spawn(t *testing.T, cmd *exec.Cmd) {
	t.Helper()
	if err := cmd.Start(); nil != err {
		t.Fatalf("daemon: %v", err)
	}
	t.Cleanup(func() {
		_ = cmd.Process.Kill()
		_ = cmd.Wait()
	})
}

type daemon struct {
	url  string
	api  string
	wire wireClient
}

// A daemon whose config declares `sdk`, in front of an API served by `api`.
func withDaemon(t *testing.T, sdk map[string]any, api http.HandlerFunc) daemon {
	t.Helper()
	bin := daemonBin(t)
	home := t.TempDir()
	config := filepath.Join(home, "station.json")
	writeJSON(t, config, map[string]any{"station": 1, "profiles": map[string]any{
		"default": map[string]any{"sdk": sdk}}})

	upstream := httptest.NewServer(api)
	t.Cleanup(upstream.Close)

	free, err := net.Listen("tcp", "127.0.0.1:0")
	if nil != err {
		t.Fatal(err)
	}
	addr := "127.0.0.1:" + strconv.Itoa(free.Addr().(*net.TCPAddr).Port)
	free.Close()

	cmd := exec.Command(bin, "run", "--listen", addr, "--config", config)
	cmd.Env = append(os.Environ(), "HOME="+home)
	spawn(t, cmd)

	base := "http://" + addr
	tokenFile := filepath.Join(home, ".voxgig", "station", "token")
	until(t, "the daemon", 10000, func() bool {
		if _, err := os.Stat(tokenFile); nil != err {
			return false
		}
		res, err := loopback.Get(base + "/v1/health")
		if nil != err {
			return false
		}
		res.Body.Close()
		return 200 == res.StatusCode
	})
	wire := wireClient{url: base, token: readTrimmed(t, tokenFile)}

	t.Setenv("HOME", home)
	t.Setenv("VOXGIG_STATION_URL", "")
	t.Setenv("ACME_APIKEY", daemonValue)
	return daemon{url: base, api: upstream.URL, wire: wire}
}

// The daemon in testkit mode: its clock moves only when told, and the
// transcript answers for the API, so nothing here reaches a network.
func withTestkit(t *testing.T, config any, transcript any) wireClient {
	t.Helper()
	bin := daemonBin(t)
	home := t.TempDir()
	configFile := filepath.Join(home, "station.json")
	transcriptFile := filepath.Join(home, "transcript.json")
	writeJSON(t, configFile, config)
	writeJSON(t, transcriptFile, transcript)

	cmd := exec.Command(bin, "testkit", "--config", configFile,
		"--transcript", transcriptFile, "--session-ttl", "1h")
	cmd.Env = append(os.Environ(), "HOME="+home)
	stdout, err := cmd.StdoutPipe()
	if nil != err {
		t.Fatal(err)
	}
	spawn(t, cmd)

	lines := make(chan string, 1)
	go func() {
		reader := bufio.NewReader(stdout)
		line, _ := reader.ReadString('\n')
		lines <- line
		_, _ = io.Copy(io.Discard, reader)
	}()
	var announced struct {
		URL       string `json:"url"`
		TokenFile string `json:"tokenFile"`
	}
	select {
	case line := <-lines:
		if err := json.Unmarshal([]byte(line), &announced); nil != err {
			t.Fatalf("testkit printed %q: %v", line, err)
		}
	case <-time.After(10 * time.Second):
		t.Fatal("testkit printed nothing in 10s")
	}

	t.Setenv("HOME", home)
	t.Setenv("VOXGIG_STATION_URL", "")
	return wireClient{url: announced.URL, token: readTrimmed(t, announced.TokenFile)}
}

func daemonStation(t *testing.T, proxy string, config map[string]any) *station.Station {
	t.Helper()
	st, err := station.New(&station.Options{NoConfig: true, Proxy: proxy, Config: config})
	if nil != err {
		t.Fatalf("station: %v", err)
	}
	t.Cleanup(st.Close)
	until(t, "attached", 5000, attachedOf(st))
	return st
}

func boundToDaemon(t *testing.T, st *station.Station) *harness {
	t.Helper()
	return bindOne(t, st, "acme", []string{"station"}, func(any, string, map[string]any) (any, error) {
		t.Errorf("nothing may go direct")
		return nil, errors.New("nothing may go direct")
	}, "")
}

func holdsNone(t *testing.T, what string, value any) {
	t.Helper()
	text, _ := json.Marshal(value)
	if strings.Contains(string(text), daemonValue) {
		t.Fatalf("%s holds the value: %s", what, text)
	}
}

func sessionIDs(t *testing.T, wire wireClient) []string {
	t.Helper()
	out := []string{}
	sessions, _ := wire.call(t, "GET", "/v1/status", nil)["sessions"].([]any)
	for _, one := range sessions {
		out = append(out, one.(map[string]any)["session"].(string))
	}
	return out
}

func TestAttachDaemonForwardsCapturesWithoutTheCredentialAndEndsTheSession(t *testing.T) {
	// The API echoes the credential back: design §15's capture case.
	d := withDaemon(t, map[string]any{"acme": map[string]any{"capture": "full"}},
		func(w http.ResponseWriter, r *http.Request) {
			w.Header().Set("Content-Type", "text/plain")
			w.Header().Add("X-Rep", "a")
			w.Header().Add("X-Rep", "b")
			_, _ = io.WriteString(w, "you sent "+r.Header.Get("Authorization"))
		})
	st := daemonStation(t, d.url, nil)
	h := boundToDaemon(t, st)

	type opKey struct{ n int }
	opctx := &opKey{1}
	h.binding.PrePoint(opctx)
	got, err := h.send(opctx, d.api+"/echo", nil)
	if nil != err {
		t.Fatal(err)
	}
	res := got.(map[string]any)
	if 200 != res["status"] || "a, b" != res["headers"].(map[string]any)["x-rep"] {
		t.Fatalf("response %v", res)
	}
	if "you sent Bearer "+daemonValue != bodyText(t, res) {
		t.Fatalf("the API got the real value: %v", res["body"])
	}

	captures := d.wire.call(t, "GET", "/v1/traffic?plugin=acme", nil)["captures"].([]any)
	if 1 != len(captures) {
		t.Fatalf("captures %v", captures)
	}
	capture := captures[0].(map[string]any)
	corr := filterEvents(st.Events(), "http")[0].Corr
	if "" == corr || corr != capture["corr"] || 200.0 != capture["status"] {
		t.Fatalf("capture %v, corr %q", capture, corr)
	}
	if "full" != capture["depth"] {
		t.Fatalf("Station-Redact let the daemon keep the bodies: %v", capture)
	}
	holdsNone(t, "the capture", capture)

	status, _ := json.Marshal(d.wire.call(t, "GET", "/v1/status", nil))
	if !strings.Contains(string(status), "acme") {
		t.Fatalf("the session is live in the daemon's status: %s", status)
	}
	st.Close()
	after, _ := json.Marshal(d.wire.call(t, "GET", "/v1/status", nil)["sessions"])
	if strings.Contains(string(after), "acme") {
		t.Fatalf("close ended the session: %s", after)
	}
}

func TestAttachDaemonPlacesACredentialInTheQueryAndCarriesBytesCapturingNeither(t *testing.T) {
	var mu sync.Mutex
	got := [][]byte{}
	d := withDaemon(t, map[string]any{"acme": map[string]any{"capture": "full"}},
		func(w http.ResponseWriter, r *http.Request) {
			body, _ := io.ReadAll(r.Body)
			mu.Lock()
			got = append(got, body)
			mu.Unlock()
			w.Header().Set("Content-Type", "text/plain")
			_, _ = io.WriteString(w, "you sent "+r.URL.RequestURI())
		})
	st := daemonStation(t, d.url, nil)
	h := boundToDaemon(t, st)

	target := d.api + "/up?key=" + url.QueryEscape(h.options["apikey"].(string))
	sent := []byte{0, 0xff, 0xfe, 1}
	res := mustSend(t, h, target, map[string]any{"method": "PUT", "body": sent,
		"headers": map[string]any{"content-type": "application/octet-stream"}})
	if 200 != res["status"] || "you sent /up?key="+daemonValue != bodyText(t, res) {
		t.Fatalf("the API got the value in its query: %v", res)
	}
	mu.Lock()
	if 1 != len(got) || !reflect.DeepEqual(sent, got[0]) {
		t.Fatalf("and the bytes as the SDK sent them: %v", got)
	}
	mu.Unlock()

	capture := d.wire.call(t, "GET", "/v1/traffic?plugin=acme", nil)["captures"].([]any)[0].(map[string]any)
	if target != capture["reqUrl"] {
		t.Fatalf("the capture keeps the placeholder: %v", capture["reqUrl"])
	}
	if true != capture["reqBinary"] || 4.0 != capture["reqBodyBytes"] || false != capture["replayable"] {
		t.Fatalf("capture %v", capture)
	}
	if _, has := capture["reqBody"]; has {
		t.Fatalf("bytes are recorded by their size alone: %v", capture)
	}
	if "you sent /up?key=[redacted]" != capture["resBody"] {
		t.Fatalf("capture %v", capture)
	}
	holdsNone(t, "the capture", capture)
}

func TestAttachDaemonRenewsAGrantTheTestkitClockExpiresAndSendsOnceMore(t *testing.T) {
	exchanges := []any{}
	for _, name := range []string{"first", "second"} {
		exchanges = append(exchanges, map[string]any{
			"name": name,
			"request": map[string]any{
				"method": "GET", "url": "https://api.acme.test/item",
				"headers": map[string]any{"authorization": "Bearer " + daemonValue},
			},
			"response": map[string]any{"headers": map[string]any{"content-type": "text/plain"}, "body": name},
		})
	}
	wire := withTestkit(t, map[string]any{"station": 1, "profiles": map[string]any{"default": map[string]any{
		"secrets": map[string]any{"providers": []any{
			map[string]any{"kind": "memory", "values": map[string]any{"ACME_APIKEY": daemonValue}},
		}},
		"sdk": map[string]any{"acme": map[string]any{
			"resolve": "proxy", "capture": "full", "policy": map[string]any{"hosts": []any{"api.acme.test"}},
		}},
	}}}, map[string]any{"transcript": 1, "exchanges": exchanges})

	wire.call(t, "POST", "/v1/approve/acme", nil)
	st := daemonStation(t, wire.url, map[string]any{"station": 1, "profiles": map[string]any{
		"default": map[string]any{"sdk": map[string]any{"acme": map[string]any{"resolve": "proxy"}}}}})
	h := boundToDaemon(t, st)
	if strings.Contains(h.options["apikey"].(string), daemonValue) {
		t.Fatal("the application never holds the value")
	}

	if "first" != bodyText(t, mustSend(t, h, "https://api.acme.test/item", nil)) {
		t.Fatal("expected first")
	}
	before := sessionIDs(t, wire)

	if clock := wire.call(t, "POST", "/v1/testkit/clock", map[string]any{"advance": "16m"})["clock"]; "2026-01-01T00:16:00Z" != clock {
		t.Fatalf("clock %v", clock)
	}
	if "second" != bodyText(t, mustSend(t, h, "https://api.acme.test/item", nil)) {
		t.Fatal("the daemon refused the expired grant, and the library renewed it and sent once more")
	}

	renewed := false
	for _, id := range sessionIDs(t, wire) {
		renewed = renewed || !contains(before, id)
	}
	if !renewed {
		t.Fatal("renewal registered a new session")
	}
	kit := wire.call(t, "GET", "/v1/testkit", nil)
	used := []any{}
	for _, one := range kit["exchanges"].([]any) {
		used = append(used, one.(map[string]any)["used"])
	}
	if !reflect.DeepEqual([]any{true, true}, used) || 0.0 != kit["unmatched"] {
		t.Fatalf("every request the daemon sent was one the transcript expected: %v", kit)
	}
	traffic := wire.call(t, "GET", "/v1/traffic?plugin=acme", nil)
	if 2 != len(traffic["captures"].([]any)) {
		t.Fatalf("traffic %v", traffic)
	}
	holdsNone(t, "the traffic", traffic)
}

func TestAttachDaemonAnApprovalAndARevocationReachARunningStationThroughItsPolicyPoll(t *testing.T) {
	wire := withTestkit(t, map[string]any{"station": 1, "profiles": map[string]any{"default": map[string]any{
		"secrets": map[string]any{"providers": []any{
			map[string]any{"kind": "memory", "values": map[string]any{"ACME_APIKEY": daemonValue}},
		}},
		"sdk": map[string]any{"acme": map[string]any{
			"resolve": "proxy", "capture": "full", "policy": map[string]any{"hosts": []any{"api.acme.test"}},
		}},
	}}}, map[string]any{"transcript": 1, "exchanges": []any{map[string]any{
		"name": "item",
		"request": map[string]any{
			"method": "GET", "url": "https://api.acme.test/item",
			"headers": map[string]any{"authorization": "Bearer " + daemonValue},
		},
		"response": map[string]any{"headers": map[string]any{"content-type": "text/plain"}, "body": "item"},
	}}})

	st := daemonStation(t, wire.url, map[string]any{"station": 1, "profiles": map[string]any{
		"default": map[string]any{"sdk": map[string]any{"acme": map[string]any{"resolve": "proxy"}}}}})
	h := boundToDaemon(t, st)
	until(t, "pending", 5000, func() bool { return "pending" == sessionStates(st) })
	pending := sessionIDs(t, wire)

	wire.call(t, "POST", "/v1/approve/acme", nil)
	until(t, "approved", 5000, func() bool { return "approved" == sessionStates(st) })
	until(t, "the session the pending policy bound is ended", 5000, func() bool { return 1 == len(sessionIDs(t, wire)) })
	approved := sessionIDs(t, wire)
	if contains(pending, approved[0]) {
		t.Fatalf("the approval registered the instance again, before any call: %v then %v", pending, approved)
	}

	if "item" != bodyText(t, mustSend(t, h, "https://api.acme.test/item", nil)) {
		t.Fatal("expected item")
	}
	if now := sessionIDs(t, wire); !reflect.DeepEqual(approved, now) {
		t.Fatalf("the call went with the grant that registration brought: %v then %v", approved, now)
	}

	wire.call(t, "DELETE", "/v1/grants/acme", nil)
	until(t, "registered again", 5000, func() bool {
		now := sessionIDs(t, wire)
		return 1 == len(now) && !contains(approved, now[0])
	})
	if "approved" != sessionStates(st) {
		t.Fatalf("a revocation ends the grant, and the instance registers again under its approval: %q",
			sessionStates(st))
	}
}

func contains(list []string, one string) bool {
	for _, item := range list {
		if one == item {
			return true
		}
	}
	return false
}

// cutShort answers /short with part of the body it declares, and /gzip with
// a body that does not decode.
func cutShort(w http.ResponseWriter, r *http.Request) {
	switch r.URL.Path {
	case "/gzip":
		w.Header().Set("Content-Encoding", "gzip")
		_, _ = io.WriteString(w, "this is not gzip")
	case "/short":
		conn, buf, err := http.NewResponseController(w).Hijack()
		if nil != err {
			panic(err)
		}
		_, _ = buf.WriteString("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n" +
			"Content-Length: 100\r\n\r\n{\"partial\":\"seven")
		_ = buf.Flush()
		_ = conn.Close()
	default:
		_, _ = io.WriteString(w, "whole")
	}
}

func TestAttachDaemonFailsTheReadOfABodyTheAPICutsShortAndStaysAttached(t *testing.T) {
	d := withDaemon(t, map[string]any{"acme": map[string]any{}}, cutShort)
	for _, path := range []string{"/short", "/gzip"} {
		res, err := loopback.Get(d.api + path)
		if nil == err {
			_, err = io.ReadAll(res.Body)
			res.Body.Close()
		}
		if nil == err {
			t.Fatalf("a direct read of %s fails", path)
		}
	}

	st := daemonStation(t, d.url, nil)
	h := boundToDaemon(t, st)
	for _, path := range []string{"/short", "/gzip"} {
		if res, err := h.send(nil, d.api+path, nil); nil == err {
			t.Fatalf("the read of %s through the proxy fails too, not %v", path, res)
		}
	}
	if !attachedOf(st)() {
		t.Fatalf("a body that failed is not a lost proxy: %v", st.Status())
	}
	if "whole" != bodyText(t, mustSend(t, h, d.api+"/whole", nil)) {
		t.Fatal("the next call reads whole")
	}
	failed := 0
	for _, one := range d.wire.call(t, "GET", "/v1/traffic?plugin=acme", nil)["captures"].([]any) {
		if reason, _ := one.(map[string]any)["reason"].(string); strings.Contains(reason, "upstream body failed") {
			failed++
		}
	}
	if 2 != failed {
		t.Fatalf("the daemon recorded both failures, not %d", failed)
	}
}
