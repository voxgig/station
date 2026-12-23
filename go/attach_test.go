package station_test

import (
	"context"
	"crypto/hmac"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"math"
	"net"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"path/filepath"
	"reflect"
	"sort"
	"strconv"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/voxgig/station/go/station"
)

// station-attach.md §8: a fake proxy that speaks the wire and records what
// it is sent, so each test can read the wire back. typescript/test/attach.test.ts
// is the suite this one ports.

const (
	attachToken = "token-attach-5f1e2d3c4b5a6978"
	attachValue = "sk_live_attach_1"
)

type seenCall struct {
	method  string
	path    string
	query   string
	headers http.Header
	body    string
}

type proxyAnswer struct {
	status  int
	headers [][2]string
	body    string
}

type fakeOpts struct {
	// good (the default), none, wrong or latin1.
	proof   string
	binding func(n int) map[string]any
	forward func(env map[string]any, headers http.Header, n int) proxyAnswer
	// Paths answered with headers and a body that never ends.
	stall []string
	// Forwards, counted from 1, never answered at all.
	hold []int
	// Each answer closes its connection, so the library holds none when the
	// proxy stops and its next request dials, as it would long after.
	closes bool
	// The milliseconds to wait before answering a request, given its path,
	// its body and its count on that path from 1. A stop cuts the wait short.
	delay func(path string, body string, n int) int
	// A long-poll's answer, given its instance, the version it holds from
	// and its count from 1: nil holds it until it is cut.
	policy func(instance string, version float64, n int) *policyAnswer
}

type policyAnswer struct {
	version float64
	status  int
	cut     bool
}

type fakeProxy struct {
	url    string
	server *httptest.Server
	opts   fakeOpts

	mu       sync.Mutex
	seen     []seenCall
	cut      []string
	sessions int
	forwards int
	polls    int
	counts   map[string]int
	stopping chan struct{}
	stopOnce sync.Once
}

func startFake(t *testing.T, opts fakeOpts, port int) *fakeProxy {
	t.Helper()
	fake := &fakeProxy{opts: opts, counts: map[string]int{}, stopping: make(chan struct{})}
	fake.server = httptest.NewUnstartedServer(http.HandlerFunc(fake.handle))
	fake.server.Config.SetKeepAlivesEnabled(!opts.closes)
	if 0 != port {
		listener, err := net.Listen("tcp", "127.0.0.1:"+strconv.Itoa(port))
		if nil != err {
			t.Fatalf("fake proxy: %v", err)
		}
		fake.server.Listener.Close()
		fake.server.Listener = listener
	}
	fake.server.Start()
	fake.url = fake.server.URL
	t.Cleanup(fake.stop)
	return fake
}

func (fake *fakeProxy) stop() {
	fake.stopOnce.Do(func() { close(fake.stopping) })
	fake.server.CloseClientConnections()
	fake.server.Close()
}

func (fake *fakeProxy) port() int {
	at, _ := url.Parse(fake.url)
	port, _ := strconv.Atoi(at.Port())
	return port
}

func (fake *fakeProxy) calls(path string) []seenCall {
	fake.mu.Lock()
	defer fake.mu.Unlock()
	out := []seenCall{}
	for _, call := range fake.seen {
		if path == call.path {
			out = append(out, call)
		}
	}
	return out
}

func (fake *fakeProxy) all() []seenCall {
	fake.mu.Lock()
	defer fake.mu.Unlock()
	return append([]seenCall(nil), fake.seen...)
}

func (fake *fakeProxy) cuts() []string {
	fake.mu.Lock()
	defer fake.mu.Unlock()
	return append([]string{}, fake.cut...)
}

func (fake *fakeProxy) wasCut(path string) bool {
	fake.mu.Lock()
	defer fake.mu.Unlock()
	for _, one := range fake.cut {
		if path == one {
			return true
		}
	}
	return false
}

// The paths of the http events posted to /v1/events, in the order posted.
func (fake *fakeProxy) postedPaths() []string {
	out := []string{}
	for _, call := range fake.calls("/v1/events") {
		for _, line := range strings.Split(call.body, "\n") {
			var ev struct {
				Kind string `json:"kind"`
				HTTP struct {
					Path string `json:"path"`
				} `json:"http"`
			}
			if nil == json.Unmarshal([]byte(line), &ev) && "http" == ev.Kind {
				out = append(out, ev.HTTP.Path)
			}
		}
	}
	return out
}

func hmacHex(key string, text string) string {
	mac := hmac.New(sha256.New, []byte(key))
	mac.Write([]byte(text))
	return hex.EncodeToString(mac.Sum(nil))
}

func wireFailure(code string, message string) map[string]any {
	return map[string]any{"error": map[string]any{"code": code, "message": message}}
}

func (fake *fakeProxy) handle(w http.ResponseWriter, r *http.Request) {
	raw, _ := io.ReadAll(r.Body)
	path := r.URL.Path
	fake.mu.Lock()
	fake.seen = append(fake.seen, seenCall{
		method: r.Method, path: path, query: r.URL.RawQuery, headers: r.Header.Clone(), body: string(raw)})
	stalls := false
	for _, one := range fake.opts.stall {
		stalls = stalls || path == one
	}
	fake.counts[path]++
	n := fake.counts[path]
	fake.mu.Unlock()

	if nil != fake.opts.delay {
		if ms := fake.opts.delay(path, string(raw), n); 0 < ms {
			select {
			case <-time.After(time.Duration(ms) * time.Millisecond):
			case <-r.Context().Done():
				return
			case <-fake.stopping:
				return
			}
		}
	}

	answer := func(status int, value any, extra ...[2]string) {
		w.Header().Set("Content-Type", "application/json")
		for _, pair := range extra {
			w.Header().Add(pair[0], pair[1])
		}
		text, _ := json.Marshal(value)
		w.WriteHeader(status)
		if stalls {
			_, _ = w.Write(text[:4])
			w.(http.Flusher).Flush()
			<-r.Context().Done()
			fake.mu.Lock()
			fake.cut = append(fake.cut, path)
			fake.mu.Unlock()
			return
		}
		_, _ = w.Write(text)
	}

	if "/v1/health" == path {
		nonce := r.URL.Query().Get("nonce")
		extra := [][2]string{}
		switch fake.opts.proof {
		case "none":
		case "latin1":
			extra = append(extra, [2]string{"Station-Proof", strings.Repeat("é", 64)})
		case "wrong":
			extra = append(extra, [2]string{"Station-Proof", hmacHex("not-the-token", nonce)})
		default:
			extra = append(extra, [2]string{"Station-Proof", hmacHex(attachToken, nonce)})
		}
		answer(200, map[string]any{"ok": true, "protocol": 1}, extra...)
		return
	}
	if "Bearer "+attachToken != r.Header.Get("Authorization") || "1" != r.Header.Get("Station-Protocol") {
		answer(401, wireFailure("station_token_allow", "no"))
		return
	}

	if strings.HasPrefix(path, "/v1/policy/") {
		instance, _ := url.PathUnescape(strings.TrimPrefix(r.URL.EscapedPath(), "/v1/policy/"))
		version, _ := strconv.ParseFloat(r.URL.Query().Get("version"), 64)
		fake.mu.Lock()
		fake.polls++
		n := fake.polls
		fake.mu.Unlock()
		var got *policyAnswer
		if nil != fake.opts.policy {
			got = fake.opts.policy(instance, version, n)
		}
		switch {
		case nil == got:
			<-r.Context().Done()
			fake.mu.Lock()
			fake.cut = append(fake.cut, path)
			fake.mu.Unlock()
		// Cut after its headers: a transport retries a request cut before them.
		case got.cut:
			w.Header().Set("Content-Length", "64")
			w.WriteHeader(200)
			_, _ = io.WriteString(w, `{"version":`)
			if conn, _, err := w.(http.Hijacker).Hijack(); nil == err {
				conn.Close()
			}
		case 0 != got.status:
			answer(got.status, wireFailure("station_no_route", "no"))
		default:
			answer(200, map[string]any{"ref": instance, "version": got.version, "state": "approved"})
		}
		return
	}

	switch path {
	case "/v1/register":
		fake.mu.Lock()
		fake.sessions++
		n := fake.sessions
		fake.mu.Unlock()
		binding := map[string]any{"state": "approved", "resolve": "library", "ttlSeconds": 300}
		if nil != fake.opts.binding {
			binding = fake.opts.binding(n)
		}
		answer(200, map[string]any{"session": "s" + strconv.Itoa(n), "binding": binding})
	case "/v1/events":
		lines := 0
		for _, line := range strings.Split(string(raw), "\n") {
			if "" != line {
				lines++
			}
		}
		answer(200, map[string]any{"accepted": lines})
	case "/v1/session":
		answer(200, map[string]any{"ok": true, "removed": true})
	case "/v1/forward":
		fake.mu.Lock()
		fake.forwards++
		n := fake.forwards
		fake.mu.Unlock()
		for _, held := range fake.opts.hold {
			if n == held {
				<-r.Context().Done()
				return
			}
		}
		var env map[string]any
		_ = json.Unmarshal(raw, &env)
		sent := proxyAnswer{
			status: 200,
			headers: [][2]string{{"Station-Status", "201"}, {"Station-Up-Content-Type", "application/json"},
				{"Station-Up-X-Rep", "a"}, {"Station-Up-X-Rep", "b"}},
		}
		echo, _ := json.Marshal(map[string]any{"echo": env["url"]})
		sent.body = string(echo)
		if nil != fake.opts.forward {
			sent = fake.opts.forward(env, r.Header, n)
		}
		for _, pair := range sent.headers {
			w.Header().Add(pair[0], pair[1])
		}
		w.WriteHeader(sent.status)
		_, _ = io.WriteString(w, sent.body)
	default:
		answer(404, wireFailure("station_no_route", path))
	}
}

// --- the library side ---

type directCall struct {
	url string
	def map[string]any
}

type directLog struct {
	mu    sync.Mutex
	calls []directCall
}

func (log *directLog) count() int {
	log.mu.Lock()
	defer log.mu.Unlock()
	return len(log.calls)
}

func (log *directLog) at(i int) directCall {
	log.mu.Lock()
	defer log.mu.Unlock()
	return log.calls[i]
}

// One SDK named acme bound to the station, as the generated adapter binds it;
// what goes around the proxy answers "direct".
func boundAcme(t *testing.T, st *station.Station) (*harness, *directLog) {
	t.Helper()
	return boundNamed(t, st, "acme")
}

func boundNamed(t *testing.T, st *station.Station, slug string, streams ...func(any) bool) (*harness, *directLog) {
	t.Helper()
	log := &directLog{}
	base := func(opctx any, fullurl string, fetchdef map[string]any) (any, error) {
		log.mu.Lock()
		log.calls = append(log.calls, directCall{url: fullurl, def: fetchdef})
		log.mu.Unlock()
		return map[string]any{"status": 200, "headers": map[string]any{}, "body": "direct"}, nil
	}
	return bindOne(t, st, slug, []string{"station"}, base, "", streams...), log
}

// acme again, with every operation taking its success body raw.
func boundRawAcme(t *testing.T, st *station.Station) (*harness, *directLog) {
	t.Helper()
	return boundNamed(t, st, "acme", func(any) bool { return true })
}

func (h *harness) send(opctx any, fullurl string, def map[string]any) (any, error) {
	headers := map[string]any{"authorization": "Bearer " + h.options["apikey"].(string)}
	fetchdef := map[string]any{"method": "GET"}
	for key, value := range def {
		if "headers" == key {
			for name, one := range value.(map[string]any) {
				headers[name] = one
			}
			continue
		}
		fetchdef[key] = value
	}
	fetchdef["headers"] = headers
	return h.client.fetcher(opctx, fullurl, fetchdef)
}

func mustSend(t *testing.T, h *harness, fullurl string, def map[string]any) map[string]any {
	t.Helper()
	res, err := h.send(nil, fullurl, def)
	if nil != err {
		t.Fatalf("send %s: %v", fullurl, err)
	}
	return res.(map[string]any)
}

func sendCode(t *testing.T, h *harness, fullurl string, def map[string]any) *station.Error {
	t.Helper()
	_, err := h.send(nil, fullurl, def)
	serr, is := err.(*station.Error)
	if !is {
		t.Fatalf("send %s: expected a station error, got %v", fullurl, err)
	}
	return serr
}

func bodyText(t *testing.T, res map[string]any) string {
	t.Helper()
	switch body := res["body"].(type) {
	case string:
		return body
	case io.Reader:
		text, err := io.ReadAll(body)
		if nil != err {
			t.Fatalf("body: %v", err)
		}
		return string(text)
	}
	t.Fatalf("body: %T", res["body"])
	return ""
}

func until(t *testing.T, what string, ms int, check func() bool) {
	t.Helper()
	end := time.Now().Add(time.Duration(ms) * time.Millisecond)
	for !check() {
		if time.Now().After(end) {
			t.Fatalf("%s: not met in %dms", what, ms)
		}
		time.Sleep(10 * time.Millisecond)
	}
}

func warns(st *station.Station) []string {
	out := []string{}
	for _, ev := range filterEvents(st.Events(), "station") {
		if warn, is := ev.Meta["warn"].(string); is {
			out = append(out, warn)
		}
	}
	return out
}

func warnsWith(st *station.Station, part string) int {
	n := 0
	for _, warn := range warns(st) {
		if strings.Contains(warn, part) {
			n++
		}
	}
	return n
}

// A home of the test's own, holding the token when one is given, so no proxy
// on this machine takes part.
func withToken(t *testing.T, token string) string {
	t.Helper()
	home := t.TempDir()
	if "" != token {
		dir := filepath.Join(home, ".voxgig", "station")
		if err := os.MkdirAll(dir, 0o700); nil != err {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(dir, "token"), []byte(token+"\n"), 0o600); nil != err {
			t.Fatal(err)
		}
	}
	t.Setenv("HOME", home)
	t.Setenv("VOXGIG_STATION_URL", "")
	return home
}

func writeToken(t *testing.T, home string) {
	t.Helper()
	dir := filepath.Join(home, ".voxgig", "station")
	if err := os.MkdirAll(dir, 0o700); nil != err {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dir, "token"), []byte(attachToken+"\n"), 0o600); nil != err {
		t.Fatal(err)
	}
}

type attachSetup struct {
	proxy  string
	folder string
	value  string
	sdk    map[string]any
}

func attachStation(t *testing.T, setup attachSetup) *station.Station {
	t.Helper()
	value := setup.value
	if "" == value {
		value = attachValue
	}
	profile := map[string]any{
		"secrets": map[string]any{"providers": []any{
			map[string]any{"kind": "memory", "values": map[string]string{"ACME_APIKEY": value}},
		}},
	}
	if nil != setup.sdk {
		profile["sdk"] = setup.sdk
	}
	st, err := station.New(&station.Options{
		NoConfig: true,
		Proxy:    setup.proxy,
		Folder:   setup.folder,
		Config: map[string]any{
			"station":  1,
			"profiles": map[string]any{"default": profile},
		},
	})
	if nil != err {
		t.Fatalf("station: %v", err)
	}
	t.Cleanup(st.Close)
	return st
}

var viaProxy = map[string]any{"acme": map[string]any{"resolve": "proxy"}}

func carriesBinding() map[string]any {
	return map[string]any{"state": "approved", "resolve": "library", "ttlSeconds": 300,
		"carries": []any{"body", "url"}}
}

func always(binding map[string]any) func(int) map[string]any {
	return func(int) map[string]any { return binding }
}

func attachedOf(st *station.Station) func() bool {
	return func() bool { return "attached" == st.Status().Mode }
}

func soloOf(st *station.Station) func() bool {
	return func() bool { return "solo" == st.Status().Proxy.State }
}

func sessionsOf(st *station.Station) func() bool {
	return func() bool { return 0 < len(st.Status().Proxy.Sessions) }
}

func sessionStates(st *station.Station) string {
	states := []string{}
	for _, s := range st.Status().Proxy.Sessions {
		states = append(states, s.State)
	}
	return strings.Join(states, ",")
}

func endedSession(fake *fakeProxy, id string) func() bool {
	return func() bool {
		for _, call := range fake.calls("/v1/session") {
			if "DELETE" == call.method && id == call.headers.Get("Station-Session") {
				return true
			}
		}
		return false
	}
}

func envOf(t *testing.T, call seenCall) map[string]any {
	t.Helper()
	var env map[string]any
	if err := json.Unmarshal([]byte(call.body), &env); nil != err {
		t.Fatalf("envelope: %v", err)
	}
	return env
}

func eventsHold(st *station.Station, text string) bool {
	dump, _ := json.Marshal(st.Events())
	return strings.Contains(string(dump), text)
}

func TestAttachCarriesTheOperationAsAnEnvelope(t *testing.T) {
	home := withToken(t, attachToken)
	app := filepath.Join(home, "app")
	if err := os.MkdirAll(app, 0o755); nil != err {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(app, "go.mod"), []byte("module example.com/attach-app\n"), 0o644); nil != err {
		t.Fatal(err)
	}
	fake := startFake(t, fakeOpts{}, 0)
	st := attachStation(t, attachSetup{proxy: fake.url, folder: app})
	until(t, "attached", 3000, attachedOf(st))
	h, direct := boundAcme(t, st)

	type opKey struct{ n int }
	opctx := &opKey{1}
	h.binding.PrePoint(opctx)
	got, err := h.send(opctx, "http://api.test/notes?q=1", nil)
	if nil != err {
		t.Fatal(err)
	}
	res := got.(map[string]any)
	if 201 != res["status"] {
		t.Fatalf("status %v", res["status"])
	}
	headers := res["headers"].(map[string]any)
	if "a, b" != headers["x-rep"] || "application/json" != headers["content-type"] {
		t.Fatalf("headers %v", headers)
	}
	if `{"echo":"http://api.test/notes?q=1"}` != bodyText(t, res) {
		t.Fatalf("body %q", res["body"])
	}
	if echo := res["json"].(func() any)(); !reflect.DeepEqual(
		map[string]any{"echo": "http://api.test/notes?q=1"}, echo) {
		t.Fatalf("json %v", echo)
	}
	if 0 != direct.count() {
		t.Fatal("nothing goes direct")
	}
	h.binding.PreDone(opctx, station.OpInfo{Entity: "note", Op: "list", Outcome: "ok"})

	var reg map[string]any
	_ = json.Unmarshal([]byte(fake.calls("/v1/register")[0].body), &reg)
	process := reg["process"].(map[string]any)
	if "acme" != reg["instance"] || "go" != process["lang"] ||
		"example.com/attach-app" != process["app"] ||
		"acme" != reg["descriptor"].(map[string]any)["slug"] {
		t.Fatalf("registration %v", reg)
	}

	fwd := fake.calls("/v1/forward")[0]
	https := filterEvents(st.Events(), "http")
	if 1 != len(https) || 201 != https[0].HTTP.Status {
		t.Fatalf("http events %+v", https)
	}
	if "s1" != fwd.headers.Get("Station-Session") || "acme" != fwd.headers.Get("Station-Plugin") ||
		"" == https[0].Corr || https[0].Corr != fwd.headers.Get("Station-Corr") ||
		"authorization" != fwd.headers.Get("Station-Redact") ||
		nil != fwd.headers.Values("Station-Grant") {
		t.Fatalf("forward headers %v", fwd.headers)
	}
	if !reflect.DeepEqual(map[string]any{
		"url": "http://api.test/notes?q=1", "method": "GET",
		"headers": map[string]any{"authorization": "Bearer " + attachValue}, "body": "",
	}, envOf(t, fwd)) {
		t.Fatalf("envelope %s", fwd.body)
	}
	for _, call := range fake.all() {
		if nil != call.headers.Values("User-Agent") {
			t.Fatalf("the wire carries no agent of its own: %s %v", call.path, call.headers.Values("User-Agent"))
		}
	}
	if eventsHold(st, attachValue) {
		t.Fatal("no event carries the value")
	}

	st.Close()
	ended := fake.calls("/v1/session")
	if 1 != len(ended) || "DELETE" != ended[0].method || "s1" != ended[0].headers.Get("Station-Session") {
		t.Fatalf("sessions ended %v", ended)
	}
	reached := false
	for _, call := range fake.calls("/v1/events") {
		for _, line := range strings.Split(call.body, "\n") {
			var ev map[string]any
			if nil == json.Unmarshal([]byte(line), &ev) && "http" == ev["kind"] && "acme" == ev["plugin"] {
				reached = true
			}
		}
	}
	if !reached {
		t.Fatal("the events reached the proxy")
	}
	for _, call := range fake.all() {
		if strings.Contains(call.body, attachValue) && "/v1/forward" != call.path {
			t.Fatalf("only the envelope carries the value, and Station-Redact names it: %s", call.path)
		}
		if strings.HasPrefix(call.path, "/v1/policy/") {
			t.Fatal("a binding without a version starts no poll")
		}
	}
}

func TestAttachWithoutATokenIsSoloAtOnce(t *testing.T) {
	withToken(t, "")
	st := attachStation(t, attachSetup{})
	if got := warns(st); !reflect.DeepEqual([]string{"proxy absent (not found); running solo"}, got) {
		t.Fatalf("warns %v", got)
	}
	if "solo" != st.Status().Mode || "solo" != st.Status().Proxy.State {
		t.Fatalf("status %+v", st.Status())
	}
}

func TestAttachAProxyThatCannotProveTheTokenReadsAsAbsence(t *testing.T) {
	for _, proof := range []string{"wrong", "none", "latin1"} {
		t.Run(proof, func(t *testing.T) {
			withToken(t, attachToken)
			fake := startFake(t, fakeOpts{proof: proof}, 0)
			st := attachStation(t, attachSetup{proxy: fake.url})
			until(t, "solo", 3000, soloOf(st))
			if got := warns(st); !reflect.DeepEqual(
				[]string{"proxy absent (proof-of-token failed); running solo"}, got) {
				t.Fatalf("warns %v", got)
			}
			h, direct := boundAcme(t, st)
			if "direct" != bodyText(t, mustSend(t, h, "http://api.test/x", nil)) || 1 != direct.count() {
				t.Fatal("expected one direct send")
			}
			sent := direct.at(0).def["headers"].(map[string]any)
			if "Bearer "+attachValue != sent["authorization"] {
				t.Fatalf("direct headers %v", sent)
			}
			for _, call := range fake.all() {
				if "/v1/health" != call.path {
					t.Fatalf("nothing but the probe reaches it: %s", call.path)
				}
			}
		})
	}
}

func TestAttachRequireFailsEachOperationNamingTheCause(t *testing.T) {
	withToken(t, attachToken)
	fake := startFake(t, fakeOpts{}, 0)
	fake.stop()
	t.Setenv("VOXGIG_STATION_URL", fake.url)
	st := attachStation(t, attachSetup{proxy: "require"})
	h, direct := boundAcme(t, st)
	serr := sendCode(t, h, "http://api.test/x", nil)
	if "station_no_proxy" != serr.Code || !strings.Contains(serr.Message, "(not found)") {
		t.Fatalf("error %v", serr)
	}
	if 0 != direct.count() {
		t.Fatal("no request leaves the process unproxied")
	}
}

func TestAttachRequireWaitsForTheProbeThenSendsThroughTheProxy(t *testing.T) {
	withToken(t, attachToken)
	fake := startFake(t, fakeOpts{}, 0)
	t.Setenv("VOXGIG_STATION_URL", fake.url)
	st := attachStation(t, attachSetup{proxy: "require"})
	h, direct := boundAcme(t, st)
	if 201 != mustSend(t, h, "http://api.test/x", nil)["status"] || 0 != direct.count() {
		t.Fatal("expected the operation through the proxy")
	}
}

func TestAttachR2NeverResolvesInProcess(t *testing.T) {
	withToken(t, attachToken)
	fake := startFake(t, fakeOpts{binding: always(map[string]any{
		"state": "approved", "resolve": "proxy", "ttlSeconds": 300, "grant": "g1", "grantTtlSeconds": 900,
	})}, 0)
	st := attachStation(t, attachSetup{proxy: fake.url, sdk: viaProxy})
	h, _ := boundAcme(t, st)
	if 201 != mustSend(t, h, "http://api.test/x", nil)["status"] {
		t.Fatal("expected 201")
	}
	fwd := fake.calls("/v1/forward")[0]
	if "g1" != fwd.headers.Get("Station-Grant") || nil != fwd.headers.Values("Station-Redact") {
		t.Fatalf("forward headers %v", fwd.headers)
	}
	if "Bearer [station:acme]" != envOf(t, fwd)["headers"].(map[string]any)["authorization"] {
		t.Fatalf("envelope %s", fwd.body)
	}
	if "R2" != st.Plugins()[0].Rung {
		t.Fatalf("rung %s", st.Plugins()[0].Rung)
	}
}

func TestAttachR2WithoutAProxyFailsClosed(t *testing.T) {
	withToken(t, "")
	st := attachStation(t, attachSetup{sdk: viaProxy})
	h, direct := boundAcme(t, st)
	serr := sendCode(t, h, "http://api.test/x", nil)
	if "station_no_proxy" != serr.Code || !strings.Contains(serr.Message, "resolve: proxy") {
		t.Fatalf("error %v", serr)
	}
	if 0 != direct.count() {
		t.Fatal("never falls back to the chain")
	}
}

func TestAttachR2PendingApprovalFailsClosedNamingTheApproval(t *testing.T) {
	withToken(t, attachToken)
	fake := startFake(t, fakeOpts{binding: always(map[string]any{
		"state": "pending", "resolve": "library", "ttlSeconds": 300,
	})}, 0)
	st := attachStation(t, attachSetup{proxy: fake.url, sdk: viaProxy})
	h, _ := boundAcme(t, st)
	serr := sendCode(t, h, "http://api.test/x", nil)
	if "station_no_proxy" != serr.Code || !strings.Contains(serr.Message, "voxgig-station approve acme") {
		t.Fatalf("error %v", serr)
	}
	if 0 != len(fake.calls("/v1/forward")) {
		t.Fatal("nothing is forwarded")
	}
}

func TestAttachTheProxysRefusalsMapOntoTheCatalog(t *testing.T) {
	withToken(t, attachToken)
	answers := map[string]proxyAnswer{
		"host":     {status: 403, body: `{"error":{"code":"station_host_allow","message":"egress denied"}}`},
		"invalid":  {status: 400, body: `{"error":{"code":"station_forward_invalid","message":"bad envelope"}}`},
		"upstream": {status: 502, body: `{"error":{"code":"station_upstream","message":"upstream request failed: refused"}}`},
	}
	var mu sync.Mutex
	next := "host"
	fake := startFake(t, fakeOpts{forward: func(map[string]any, http.Header, int) proxyAnswer {
		mu.Lock()
		defer mu.Unlock()
		return answers[next]
	}}, 0)
	st := attachStation(t, attachSetup{proxy: fake.url})
	until(t, "attached", 3000, attachedOf(st))
	h, _ := boundAcme(t, st)

	host := sendCode(t, h, "http://api.test/x", nil)
	if "station_host_allow" != host.Code || "station_host_allow: egress denied" != host.Error() {
		t.Fatalf("host %v", host)
	}

	mu.Lock()
	next = "invalid"
	mu.Unlock()
	if invalid := sendCode(t, h, "http://api.test/x", nil); "station_protocol" != invalid.Code {
		t.Fatalf("invalid %v", invalid)
	}

	mu.Lock()
	next = "upstream"
	mu.Unlock()
	_, err := h.send(nil, "http://api.test/x", nil)
	var serr *station.Error
	if nil == err || errors.As(err, &serr) || !strings.Contains(err.Error(), "upstream request failed") {
		t.Fatalf("upstream %v", err)
	}
	if "attached" != st.Status().Mode {
		t.Fatal("a refusal is not a lost proxy")
	}
}

func TestAttachAnExpiredGrantReRegistersOnce(t *testing.T) {
	withToken(t, attachToken)
	fake := startFake(t, fakeOpts{
		binding: always(map[string]any{
			"state": "approved", "resolve": "proxy", "ttlSeconds": 300, "grant": "g", "grantTtlSeconds": 900,
			"version": 1,
		}),
		forward: func(_ map[string]any, _ http.Header, n int) proxyAnswer {
			if 1 == n {
				return proxyAnswer{status: 403, body: `{"error":{"code":"station_grant_expired","message":"expired"}}`}
			}
			return proxyAnswer{status: 200, headers: [][2]string{{"Station-Status", "200"}}, body: "ok"}
		},
		policy: func(string, float64, int) *policyAnswer { return nil },
	}, 0)
	st := attachStation(t, attachSetup{proxy: fake.url, sdk: viaProxy})
	h, _ := boundAcme(t, st)
	until(t, "a poll", 3000, func() bool { return 1 == len(fake.calls("/v1/policy/acme")) })
	if "ok" != bodyText(t, mustSend(t, h, "http://api.test/x", nil)) {
		t.Fatal("expected ok")
	}
	used := []string{}
	for _, call := range fake.calls("/v1/forward") {
		used = append(used, call.headers.Get("Station-Session"))
	}
	if !reflect.DeepEqual([]string{"s1", "s2"}, used) {
		t.Fatalf("sessions %v", used)
	}
	until(t, "the old session is ended", 3000, endedSession(fake, "s1"))
	until(t, "and its poll, while the new one holds", 3000, func() bool {
		return 2 == len(fake.calls("/v1/policy/acme")) && 1 == len(fake.cuts())
	})
	if !reflect.DeepEqual([]string{"/v1/policy/acme"}, fake.cuts()) {
		t.Fatalf("cut %v", fake.cuts())
	}
}

func TestAttachALostProxyDegradesR1ToDirect(t *testing.T) {
	withToken(t, attachToken)
	fake := startFake(t, fakeOpts{closes: true}, 0)
	st := attachStation(t, attachSetup{proxy: fake.url})
	until(t, "attached", 3000, attachedOf(st))
	h, direct := boundAcme(t, st)
	until(t, "a session", 3000, sessionsOf(st))
	fake.stop()

	if "direct" != bodyText(t, mustSend(t, h, "http://api.test/x", nil)) || 1 != direct.count() {
		t.Fatal("expected one direct send")
	}
	if "solo" != st.Status().Mode {
		t.Fatal("expected solo")
	}
	lost := false
	for _, warn := range warns(st) {
		lost = lost || strings.HasPrefix(warn, "proxy absent (lost: ECONNREFUSED)")
	}
	if !lost {
		t.Fatalf("warns %v", warns(st))
	}
}

func TestAttachACredentialInTheURLGoesDirectlyWithOneWarning(t *testing.T) {
	withToken(t, attachToken)
	fake := startFake(t, fakeOpts{}, 0)
	st := attachStation(t, attachSetup{proxy: fake.url})
	until(t, "attached", 3000, attachedOf(st))
	h, direct := boundAcme(t, st)
	fullurl := "http://api.test/x?key=" + url.QueryEscape(h.options["apikey"].(string))
	mustSend(t, h, fullurl, nil)
	mustSend(t, h, fullurl, nil)
	if 2 != direct.count() || 0 != len(fake.calls("/v1/forward")) {
		t.Fatal("the proxy never sees it")
	}
	if 1 != warnsWith(st, "goes in the URL") {
		t.Fatalf("warns %v", warns(st))
	}
}

func TestAttachAnR2PlaceholderInTheURLFailsClosed(t *testing.T) {
	withToken(t, attachToken)
	fake := startFake(t, fakeOpts{binding: always(map[string]any{
		"state": "approved", "resolve": "proxy", "ttlSeconds": 300, "grant": "g1", "grantTtlSeconds": 900,
	})}, 0)
	st := attachStation(t, attachSetup{proxy: fake.url, sdk: viaProxy})
	h, direct := boundAcme(t, st)
	serr := sendCode(t, h, "http://api.test/x?key="+url.QueryEscape(h.options["apikey"].(string)), nil)
	if "station_no_proxy" != serr.Code || !strings.Contains(serr.Message, "goes in the URL") {
		t.Fatalf("error %v", serr)
	}
	if 0 != direct.count() || 0 != len(fake.calls("/v1/forward")) {
		t.Fatal("nothing is sent")
	}
}

func TestAttachACredentialInTheURLRidesAsStationCredential(t *testing.T) {
	withToken(t, attachToken)
	value := "sk live/1&é"
	fake := startFake(t, fakeOpts{binding: always(carriesBinding())}, 0)
	st := attachStation(t, attachSetup{proxy: fake.url, value: value})
	until(t, "attached", 3000, attachedOf(st))
	h, direct := boundAcme(t, st)
	fullurl := "http://api.test/x?key=" + url.QueryEscape(h.options["apikey"].(string)) + "&q=1"
	if 201 != mustSend(t, h, fullurl, nil)["status"] || 0 != direct.count() {
		t.Fatal("expected the operation through the proxy")
	}
	fwd := fake.calls("/v1/forward")[0]
	if "sk%20live%2F1%26%C3%A9" != fwd.headers.Get("Station-Credential") ||
		"authorization" != fwd.headers.Get("Station-Redact") {
		t.Fatalf("forward headers %v", fwd.headers)
	}
	env := envOf(t, fwd)
	if fullurl != env["url"] || "Bearer "+value != env["headers"].(map[string]any)["authorization"] {
		t.Fatalf("envelope %s", fwd.body)
	}
	if 0 != warnsWith(st, "goes in the URL") || eventsHold(st, "sk%20live") {
		t.Fatal("no warning, and no event carries the value")
	}
}

func TestAttachAnR2PlaceholderInTheURLGoesToAProxyThatCarriesURL(t *testing.T) {
	withToken(t, attachToken)
	binding := carriesBinding()
	binding["resolve"], binding["grant"], binding["grantTtlSeconds"] = "proxy", "g1", 900
	fake := startFake(t, fakeOpts{binding: always(binding)}, 0)
	st := attachStation(t, attachSetup{proxy: fake.url, sdk: viaProxy})
	h, direct := boundAcme(t, st)
	fullurl := "http://api.test/x?key=" + url.QueryEscape(h.options["apikey"].(string))
	if 201 != mustSend(t, h, fullurl, nil)["status"] || 0 != direct.count() {
		t.Fatal("expected the operation through the proxy")
	}
	fwd := fake.calls("/v1/forward")[0]
	if "g1" != fwd.headers.Get("Station-Grant") || nil != fwd.headers.Values("Station-Credential") {
		t.Fatalf("the library holds no value to send: %v", fwd.headers)
	}
	if fullurl != envOf(t, fwd)["url"] {
		t.Fatalf("envelope %s", fwd.body)
	}
}

func TestAttachBytesGoAsBase64ToAProxyThatCarriesBody(t *testing.T) {
	withToken(t, attachToken)
	fake := startFake(t, fakeOpts{binding: always(carriesBinding())}, 0)
	st := attachStation(t, attachSetup{proxy: fake.url})
	until(t, "attached", 3000, attachedOf(st))
	h, direct := boundAcme(t, st)
	sent := func(def map[string]any) map[string]any {
		before := len(fake.calls("/v1/forward"))
		def["method"] = "PUT"
		if 201 != mustSend(t, h, "http://api.test/up", def)["status"] {
			t.Fatal("expected 201")
		}
		return envOf(t, fake.calls("/v1/forward")[before])
	}

	bytes := sent(map[string]any{"body": []byte{0, 1, 0xfe, 0xff},
		"headers": map[string]any{"content-type": "application/octet-stream"}})
	if !reflect.DeepEqual(map[string]any{"base64": "AAH+/w=="}, bytes["body"]) ||
		"application/octet-stream" != bytes["headers"].(map[string]any)["content-type"] {
		t.Fatalf("bytes %v", bytes)
	}
	if text := sent(map[string]any{"body": []byte(`{"a":1}`)}); `{"a":1}` != text["body"] {
		t.Fatalf("bytes that are UTF-8 stay text: %v", text)
	}
	if 0 != direct.count() {
		t.Fatal("nothing goes direct")
	}
}

func TestAttachBytesGoDirectlyPastAProxyThatDoesNotCarryBody(t *testing.T) {
	withToken(t, attachToken)
	fake := startFake(t, fakeOpts{}, 0)
	st := attachStation(t, attachSetup{proxy: fake.url})
	until(t, "attached", 3000, attachedOf(st))
	h, direct := boundAcme(t, st)
	body := []byte{0xff, 0xfe}
	mustSend(t, h, "http://api.test/up", map[string]any{"method": "PUT", "body": body})
	mustSend(t, h, "http://api.test/up", map[string]any{"method": "PUT", "body": body})
	if 2 != direct.count() || 0 != len(fake.calls("/v1/forward")) {
		t.Fatal("the proxy never sees it")
	}
	if sent, _ := direct.at(0).def["body"].([]byte); 2 != len(sent) || &sent[0] != &body[0] {
		t.Fatal("the SDK's body goes as it was")
	}
	if 1 != warnsWith(st, "is not text") {
		t.Fatalf("warns %v", warns(st))
	}
}

func TestAttachAStreamIsCarriedByNoProxy(t *testing.T) {
	withToken(t, attachToken)
	fake := startFake(t, fakeOpts{binding: always(carriesBinding())}, 0)
	st := attachStation(t, attachSetup{proxy: fake.url})
	until(t, "attached", 3000, attachedOf(st))
	h, direct := boundAcme(t, st)
	body := strings.NewReader("\x01")
	mustSend(t, h, "http://api.test/up", map[string]any{"method": "PUT", "body": body})
	if 1 != direct.count() || 0 != len(fake.calls("/v1/forward")) {
		t.Fatal("expected one direct send")
	}
	if 1 != body.Len() {
		t.Fatal("the stream goes unread")
	}
	if 1 != warnsWith(st, "neither text nor bytes") {
		t.Fatalf("warns %v", warns(st))
	}
}

func TestAttachWhatAForwardCarriesFollowsTheRenewedBinding(t *testing.T) {
	withToken(t, attachToken)
	fake := startFake(t, fakeOpts{
		binding: func(n int) map[string]any {
			if 1 == n {
				return carriesBinding()
			}
			return map[string]any{"state": "approved", "resolve": "library", "ttlSeconds": 300}
		},
		forward: func(map[string]any, http.Header, int) proxyAnswer {
			return proxyAnswer{status: 404, body: `{"error":{"code":"station_no_session","message":"gone"}}`}
		},
	}, 0)
	st := attachStation(t, attachSetup{proxy: fake.url})
	until(t, "attached", 3000, attachedOf(st))
	h, direct := boundAcme(t, st)
	until(t, "a session", 3000, sessionsOf(st))
	res := mustSend(t, h, "http://api.test/x?key="+url.QueryEscape(h.options["apikey"].(string)), nil)
	if "direct" != bodyText(t, res) {
		t.Fatal("expected direct")
	}
	if 1 != len(fake.calls("/v1/forward")) {
		t.Fatal("the renewed proxy does not carry url, so the second attempt never reaches it")
	}
	if 1 != direct.count() || "http://api.test/x?key="+attachValue != direct.at(0).url {
		t.Fatalf("direct %v", direct.calls)
	}
	if 1 != warnsWith(st, "goes in the URL") {
		t.Fatalf("warns %v", warns(st))
	}
}

func TestAttachAStatusWithNoBodyGetsAnEmptyOne(t *testing.T) {
	withToken(t, attachToken)
	fake := startFake(t, fakeOpts{forward: func(map[string]any, http.Header, int) proxyAnswer {
		return proxyAnswer{status: 200, headers: [][2]string{{"Station-Status", "204"}}}
	}}, 0)
	st := attachStation(t, attachSetup{proxy: fake.url})
	until(t, "attached", 3000, attachedOf(st))
	h, _ := boundAcme(t, st)
	res := mustSend(t, h, "http://api.test/x", map[string]any{"method": "DELETE"})
	parsed, read := res["json"].(func() any)
	if 204 != res["status"] || "" != res["body"] || !read || nil != parsed() {
		t.Fatalf("read whole, as the fetcher reads an answer that is not raw: %v", res)
	}
}

func TestAttachARawSuccessReachesTheSDKUnread(t *testing.T) {
	withToken(t, attachToken)
	fake := startFake(t, fakeOpts{}, 0)
	st := attachStation(t, attachSetup{proxy: fake.url})
	until(t, "attached", 3000, attachedOf(st))
	h, _ := boundRawAcme(t, st)
	res := mustSend(t, h, "http://api.test/x", nil)
	if _, is := res["body"].(io.Reader); !is || 201 != res["status"] {
		t.Fatalf("a raw success is left unread, as the fetcher leaves it: %v", res)
	}
	if _, has := res["json"]; has {
		t.Fatalf("with no json: %v", res)
	}
	if `{"echo":"http://api.test/x"}` != bodyText(t, res) {
		t.Fatalf("body %v", res)
	}
}

func TestAttachARawSuccessWithNoBodyIsAnEmptyStream(t *testing.T) {
	withToken(t, attachToken)
	fake := startFake(t, fakeOpts{forward: func(env map[string]any, _ http.Header, _ int) proxyAnswer {
		status := env["url"].(string)[len("http://api.test/raw/"):]
		return proxyAnswer{status: 200, headers: [][2]string{{"Station-Status", status}}}
	}}, 0)
	st := attachStation(t, attachSetup{proxy: fake.url})
	until(t, "attached", 3000, attachedOf(st))
	h, direct := boundRawAcme(t, st)
	for _, status := range []int{204, 205, 304} {
		res := mustSend(t, h, "http://api.test/raw/"+strconv.Itoa(status), nil)
		if _, is := res["body"].(io.Reader); !is || status != res["status"] {
			t.Fatalf("an empty raw success is left unread, as the fetcher leaves it: %v", res)
		}
		if _, has := res["json"]; has {
			t.Fatalf("with no json: %v", res)
		}
		if "" != bodyText(t, res) {
			t.Fatalf("body %v", res)
		}
	}
	want := [][2]int64{{204, 0}, {205, 0}, {304, 0}}
	if got := sizes(st); !reflect.DeepEqual(want, got) {
		t.Fatalf("http events %v, want %v", got, want)
	}
	if 0 != direct.count() {
		t.Fatal("nothing goes direct")
	}
}

func TestAttachWarmNeverResolvesAnR2SecretInProcess(t *testing.T) {
	withToken(t, "")
	st := attachStation(t, attachSetup{sdk: map[string]any{
		"acme": map[string]any{"resolve": "proxy"}, "acme$later": map[string]any{"resolve": "proxy"},
	}})
	boundAcme(t, st)
	got := st.Warm([]string{"acme", "acme$later"})
	if 0 != len(got.Warmed) || !reflect.DeepEqual([]string{"acme", "acme$later"}, got.Missed) {
		t.Fatalf("the memory store holds ACME_APIKEY, so a local resolution would have warmed it: %+v", got)
	}
}

func TestAttachAnAutoStationReattachesOnceTheProxyIsBack(t *testing.T) {
	withToken(t, attachToken)
	fake := startFake(t, fakeOpts{closes: true}, 0)
	port := fake.port()
	st := attachStation(t, attachSetup{proxy: fake.url})
	until(t, "attached", 3000, attachedOf(st))
	h, direct := boundAcme(t, st)
	until(t, "a session", 3000, sessionsOf(st))
	fake.stop()
	mustSend(t, h, "http://api.test/x", nil)
	if "solo" != st.Status().Mode {
		t.Fatal("expected solo")
	}

	back := startFake(t, fakeOpts{}, port)
	time.Sleep(1100 * time.Millisecond)
	mustSend(t, h, "http://api.test/x", nil)
	until(t, "attached again", 3000, attachedOf(st))
	until(t, "a session again", 3000, sessionsOf(st))
	if 201 != mustSend(t, h, "http://api.test/x", nil)["status"] {
		t.Fatal("expected 201")
	}
	if 2 != direct.count() || 0 == len(back.calls("/v1/forward")) {
		t.Fatal("only the operations before reattaching go direct")
	}
}

func TestAttachAFailedReprobeWaitsOutTheNextBackoff(t *testing.T) {
	withToken(t, attachToken)
	fake := startFake(t, fakeOpts{closes: true}, 0)
	port := fake.port()
	st := attachStation(t, attachSetup{proxy: fake.url})
	until(t, "attached", 3000, attachedOf(st))
	h, _ := boundAcme(t, st)
	until(t, "a session", 3000, sessionsOf(st))
	fake.stop()
	mustSend(t, h, "http://api.test/x", nil)
	if "solo" != st.Status().Mode {
		t.Fatal("expected solo")
	}

	back := startFake(t, fakeOpts{proof: "wrong"}, port)
	probes := func() int { return len(back.calls("/v1/health")) }
	time.Sleep(1100 * time.Millisecond)
	mustSend(t, h, "http://api.test/x", nil)
	until(t, "one failed reprobe", 3000, func() bool {
		return 1 == probes() && "solo" == st.Status().Proxy.State
	})
	for i := 0; i < 5; i++ {
		mustSend(t, h, "http://api.test/x", nil)
	}
	time.Sleep(100 * time.Millisecond)
	if 1 != probes() {
		t.Fatalf("the next probe waits for the doubled backoff: %d probes", probes())
	}
}

func TestAttachRequireReadsTheTokenFileAgainBeforeEachReprobe(t *testing.T) {
	home := withToken(t, "")
	fake := startFake(t, fakeOpts{}, 0)
	t.Setenv("VOXGIG_STATION_URL", fake.url)
	st := attachStation(t, attachSetup{proxy: "require"})
	h, direct := boundAcme(t, st)
	if serr := sendCode(t, h, "http://api.test/x", nil); "station_no_proxy" != serr.Code {
		t.Fatalf("error %v", serr)
	}

	writeToken(t, home)
	time.Sleep(1100 * time.Millisecond)
	if 201 != mustSend(t, h, "http://api.test/x", nil)["status"] || 0 != direct.count() {
		t.Fatal("expected the operation through the proxy")
	}
}

func TestAttachHeartbeatsKeepAnIdleSessionInsideAShortTTL(t *testing.T) {
	withToken(t, attachToken)
	fake := startFake(t, fakeOpts{binding: always(map[string]any{
		"state": "approved", "resolve": "library", "ttlSeconds": 0.3,
	})}, 0)
	st := attachStation(t, attachSetup{proxy: fake.url})
	boundAcme(t, st)
	until(t, "a session", 3000, sessionsOf(st))
	until(t, "two heartbeats", 2000, func() bool {
		beats := 0
		for _, call := range fake.calls("/v1/events") {
			if "" == call.body && "s1" == call.headers.Get("Station-Session") {
				beats++
			}
		}
		return 2 <= beats
	})
}

func TestAttachCloseSendsTheEventsQueuedBehindABatchInFlight(t *testing.T) {
	withToken(t, attachToken)
	fake := startFake(t, fakeOpts{delay: func(path string, body string, _ int) int {
		if "/v1/events" == path && strings.Contains(body, "/one") {
			return 400
		}
		return 0
	}}, 0)
	st := attachStation(t, attachSetup{proxy: fake.url})
	until(t, "attached", 3000, attachedOf(st))
	h, _ := boundAcme(t, st)
	until(t, "a session", 3000, sessionsOf(st))
	mustSend(t, h, "http://api.test/one", nil)
	until(t, "the first batch", 3000, func() bool {
		for _, path := range fake.postedPaths() {
			if "/one" == path {
				return true
			}
		}
		return false
	})
	mustSend(t, h, "http://api.test/two", nil)
	st.Close()
	if got := fake.postedPaths(); !reflect.DeepEqual([]string{"/one", "/two"}, got) {
		t.Fatalf("posted %v", got)
	}
}

func TestAttachASessionThatRegistersWhileTheLinkClosesIsEnded(t *testing.T) {
	withToken(t, attachToken)
	fake := startFake(t, fakeOpts{delay: func(path string, _ string, n int) int {
		if "/v1/register" == path && 2 == n {
			return 200
		}
		return 0
	}}, 0)
	st := attachStation(t, attachSetup{proxy: fake.url})
	until(t, "attached", 3000, attachedOf(st))
	boundAcme(t, st)
	until(t, "a session", 3000, sessionsOf(st))
	boundNamed(t, st, "beta")
	until(t, "the second registration", 3000, func() bool { return 2 == len(fake.calls("/v1/register")) })
	st.Close()
	ended := []string{}
	for _, call := range fake.calls("/v1/session") {
		ended = append(ended, call.method+" "+call.headers.Get("Station-Session"))
	}
	sort.Strings(ended)
	if !reflect.DeepEqual([]string{"DELETE s1", "DELETE s2"}, ended) {
		t.Fatalf("sessions ended %v", ended)
	}
}

func TestAttachARegistrationThatSettlesWhileTheLinkClosesPostsItsInstancesEventsThenEnds(t *testing.T) {
	withToken(t, attachToken)
	fake := startFake(t, fakeOpts{delay: func(path string, _ string, n int) int {
		if "/v1/register" == path && 2 == n {
			return 300
		}
		return 0
	}}, 0)
	st := attachStation(t, attachSetup{proxy: fake.url})
	until(t, "attached", 3000, attachedOf(st))
	boundAcme(t, st)
	until(t, "a session", 3000, sessionsOf(st))
	boundNamed(t, st, "beta")
	until(t, "the second registration", 3000, func() bool { return 2 == len(fake.calls("/v1/register")) })
	started := time.Now()
	st.Close()
	if took := time.Since(started); took >= time.Second {
		t.Fatalf("close took %v", took)
	}
	posted, ended := -1, -1
	seen := fake.all()
	for i, call := range seen {
		if "s2" != call.headers.Get("Station-Session") {
			continue
		}
		if "/v1/events" == call.path && -1 == posted {
			posted = i
		}
		if "/v1/session" == call.path && -1 == ended {
			ended = i
		}
	}
	if -1 == posted || ended < posted {
		t.Fatalf("posted at %d, ended at %d", posted, ended)
	}
	got := []string{}
	for _, line := range strings.Split(strings.TrimSpace(seen[posted].body), "\n") {
		var ev map[string]any
		if err := json.Unmarshal([]byte(line), &ev); nil != err {
			t.Fatal(err)
		}
		kind, _ := ev["kind"].(string)
		plugin, _ := ev["plugin"].(string)
		got = append(got, kind+" "+plugin)
	}
	if !reflect.DeepEqual([]string{"construct beta"}, got) {
		t.Fatalf("posted under s2: %v", got)
	}
}

func TestAttachAnEventQueuedWhileTheLinkClosesStartsNoFlush(t *testing.T) {
	withToken(t, attachToken)
	fake := startFake(t, fakeOpts{delay: func(path string, _ string, _ int) int {
		if "/v1/session" == path {
			return 600
		}
		return 0
	}}, 0)
	st := attachStation(t, attachSetup{proxy: fake.url})
	until(t, "attached", 3000, attachedOf(st))
	h, _ := boundAcme(t, st)
	until(t, "a session", 3000, sessionsOf(st))
	closed := make(chan struct{})
	go func() {
		st.Close()
		close(closed)
	}()
	until(t, "the close's end of the session", 3000, func() bool { return 0 < len(fake.calls("/v1/session")) })
	mustSend(t, h, "http://api.test/late", nil)
	<-closed
	for _, path := range fake.postedPaths() {
		if "/late" == path {
			t.Fatalf("posted %v", fake.postedPaths())
		}
	}
}

func TestAttachACreateCloneRegistersAsTheDeclaredInstance(t *testing.T) {
	withToken(t, attachToken)
	fake := startFake(t, fakeOpts{binding: always(map[string]any{
		"state": "approved", "resolve": "proxy", "ttlSeconds": 300, "grant": "g1", "grantTtlSeconds": 900,
	})}, 0)
	provideFake(t, "acme", nil)
	st := attachStation(t, attachSetup{proxy: fake.url, sdk: map[string]any{
		"acme$prod": map[string]any{"resolve": "proxy"},
	}})
	built, err := st.Create("acme$prod", nil)
	if nil != err {
		t.Fatal(err)
	}
	client := built.(*fakeClient)
	res, err := client.fetcher(nil, "http://api.test/x", map[string]any{"method": "GET",
		"headers": map[string]any{"authorization": "Bearer " + client.options["apikey"].(string)}})
	if nil != err || 201 != res.(map[string]any)["status"] {
		t.Fatalf("send: %v %v", res, err)
	}
	var reg map[string]any
	_ = json.Unmarshal([]byte(fake.calls("/v1/register")[0].body), &reg)
	if "acme$prod" != reg["instance"] ||
		"acme$prod" != fake.calls("/v1/forward")[0].headers.Get("Station-Plugin") {
		t.Fatalf("registration %v", reg)
	}
	if 1 != len(st.Plugins()) || "acme$1" != st.Plugins()[0].Name {
		t.Fatalf("plugins %v", st.Plugins())
	}
}

func TestAttachAProbeThatStallsAfterItsHeadersFailsAtItsDeadline(t *testing.T) {
	withToken(t, attachToken)
	fake := startFake(t, fakeOpts{stall: []string{"/v1/health"}}, 0)
	st := attachStation(t, attachSetup{proxy: fake.url})
	until(t, "solo", 3000, soloOf(st))
	if got := warns(st); !reflect.DeepEqual(
		[]string{"proxy absent (not found: timed out); running solo"}, got) {
		t.Fatalf("warns %v", got)
	}
	until(t, "the probe cut", 3000, func() bool { return fake.wasCut("/v1/health") })
}

func TestAttachAProbeStalledOnAClosingConnectionFailsAtItsDeadline(t *testing.T) {
	withToken(t, attachToken)
	fake := startFake(t, fakeOpts{stall: []string{"/v1/health"}, closes: true}, 0)
	st := attachStation(t, attachSetup{proxy: fake.url})
	until(t, "solo", 3000, soloOf(st))
	if got := warns(st); !reflect.DeepEqual(
		[]string{"proxy absent (not found: timed out); running solo"}, got) {
		t.Fatalf("warns %v", got)
	}
	until(t, "the probe cut", 3000, func() bool { return fake.wasCut("/v1/health") })
}

func TestAttachARegistrationThatStallsDetachesAtItsDeadline(t *testing.T) {
	withToken(t, attachToken)
	fake := startFake(t, fakeOpts{stall: []string{"/v1/register"}}, 0)
	st := attachStation(t, attachSetup{proxy: fake.url})
	until(t, "attached", 3000, attachedOf(st))
	boundAcme(t, st)
	until(t, "solo", 7000, soloOf(st))
	lost := false
	for _, warn := range warns(st) {
		lost = lost || "proxy absent (lost: timed out); running solo" == warn
	}
	if !lost {
		t.Fatalf("warns %v", warns(st))
	}
	until(t, "the registration cut", 3000, func() bool { return fake.wasCut("/v1/register") })
}

func TestAttachACallersCancellationLeavesTheLinkAttached(t *testing.T) {
	withToken(t, attachToken)
	fake := startFake(t, fakeOpts{hold: []int{1}}, 0)
	st := attachStation(t, attachSetup{proxy: fake.url})
	until(t, "attached", 3000, attachedOf(st))
	h, direct := boundAcme(t, st)
	until(t, "a session", 3000, sessionsOf(st))

	ctx, cancel := context.WithCancelCause(context.Background())
	reason := errors.New("the caller stopped")
	done := make(chan error, 1)
	go func() {
		_, err := h.send(nil, "http://api.test/x", map[string]any{"signal": ctx})
		done <- err
	}()
	until(t, "the forward", 3000, func() bool { return 0 < len(fake.calls("/v1/forward")) })
	cancel(reason)
	if err := <-done; err != reason {
		t.Fatalf("expected the caller's reason, got %v", err)
	}
	if "attached" != st.Status().Mode || 1 != len(st.Status().Proxy.Sessions) {
		t.Fatalf("status %+v", st.Status())
	}
	if 201 != mustSend(t, h, "http://api.test/x", nil)["status"] || 0 != direct.count() {
		t.Fatal("nothing goes around the proxy")
	}
	for _, warn := range warns(st) {
		if strings.HasPrefix(warn, "proxy absent") {
			t.Fatalf("warns %v", warns(st))
		}
	}
}

// A form body travels as a direct send by go's own client would: encoded,
// with no content type it did not name.
func TestAttachAFormBodyTravelsEncoded(t *testing.T) {
	withToken(t, attachToken)
	fake := startFake(t, fakeOpts{}, 0)
	st := attachStation(t, attachSetup{proxy: fake.url})
	until(t, "attached", 3000, attachedOf(st))
	h, _ := boundAcme(t, st)
	mustSend(t, h, "http://api.test/form", map[string]any{"method": "POST", "body": url.Values{"a": {"1"}}})
	env := envOf(t, fake.calls("/v1/forward")[0])
	if "a=1" != env["body"] {
		t.Fatalf("envelope %v", env)
	}
	if _, has := env["headers"].(map[string]any)["content-type"]; has {
		t.Fatalf("envelope %v", env)
	}
}

func TestAttachAnApprovalGivenAfterRegisteringTakesEffectAtTheNextOperation(t *testing.T) {
	withToken(t, attachToken)
	fake := startFake(t, fakeOpts{binding: func(n int) map[string]any {
		if 1 == n {
			return map[string]any{"state": "pending", "resolve": "library", "ttlSeconds": 300}
		}
		return map[string]any{"state": "approved", "resolve": "proxy", "ttlSeconds": 300,
			"grant": "g2", "grantTtlSeconds": 900}
	}}, 0)
	st := attachStation(t, attachSetup{proxy: fake.url, sdk: viaProxy})
	h, _ := boundAcme(t, st)
	until(t, "a session", 3000, sessionsOf(st))
	if 201 != mustSend(t, h, "http://api.test/x", nil)["status"] {
		t.Fatal("expected 201")
	}
	if "g2" != fake.calls("/v1/forward")[0].headers.Get("Station-Grant") {
		t.Fatalf("forward headers %v", fake.calls("/v1/forward")[0].headers)
	}
}

func TestAttachASessionPollsItsPolicyFromTheBindingsVersionAndRegistersAgainOnceItMoves(t *testing.T) {
	withToken(t, attachToken)
	var mu sync.Mutex
	polled := []string{}
	approved := make(chan struct{})
	fake := startFake(t, fakeOpts{
		binding: func(n int) map[string]any {
			state := "approved"
			if 1 == n {
				state = "pending"
			}
			return map[string]any{"state": state, "resolve": "library", "ttlSeconds": 300, "version": n}
		},
		policy: func(instance string, version float64, n int) *policyAnswer {
			mu.Lock()
			polled = append(polled, instance+"@"+strconv.FormatFloat(version, 'f', -1, 64))
			mu.Unlock()
			if 1 == n {
				select {
				case <-approved:
					return &policyAnswer{version: 2}
				case <-time.After(5 * time.Second):
				}
			}
			return nil
		},
	}, 0)
	st := attachStation(t, attachSetup{proxy: fake.url})
	boundAcme(t, st)
	polls := func(want int) func() bool {
		return func() bool {
			mu.Lock()
			defer mu.Unlock()
			return want == len(polled)
		}
	}
	until(t, "a poll", 3000, polls(1))
	if "pending" != sessionStates(st) {
		t.Fatalf("states %q", sessionStates(st))
	}
	close(approved)
	until(t, "a poll from the version that moved", 3000, polls(2))
	mu.Lock()
	if !reflect.DeepEqual([]string{"acme@1", "acme@2"}, polled) {
		t.Fatalf("polled %v", polled)
	}
	mu.Unlock()
	if "approved" != sessionStates(st) {
		t.Fatalf("states %q", sessionStates(st))
	}
	until(t, "the session the old policy bound is ended", 3000, endedSession(fake, "s1"))
	if 0 != len(fake.cuts()) {
		t.Fatalf("cut %v", fake.cuts())
	}
	started := time.Now()
	st.Close()
	if took := time.Since(started); took > time.Second {
		t.Fatalf("close took %v", took)
	}
	until(t, "close ended the held poll", 1000, func() bool { return 1 == len(fake.cuts()) })
	if !reflect.DeepEqual([]string{"/v1/policy/acme"}, fake.cuts()) {
		t.Fatalf("cut %v", fake.cuts())
	}
}

func TestAttachAPollAnsweredAtTheSameVersionIsHeldAgainAndOneThatFailsWaitsForTheHeartbeat(t *testing.T) {
	for _, failed := range []struct {
		how    string
		answer policyAnswer
	}{{"refused", policyAnswer{status: 500}}, {"cut short", policyAnswer{cut: true}}} {
		t.Run(failed.how, func(t *testing.T) {
			withToken(t, attachToken)
			var mu sync.Mutex
			polled := []float64{}
			fake := startFake(t, fakeOpts{
				binding: always(map[string]any{"state": "approved", "resolve": "library", "ttlSeconds": 300, "version": 4}),
				policy: func(_ string, version float64, n int) *policyAnswer {
					mu.Lock()
					polled = append(polled, version)
					mu.Unlock()
					if 3 > n {
						return &policyAnswer{version: version}
					}
					if 3 == n {
						answer := failed.answer
						return &answer
					}
					return nil
				},
			}, 0)
			st := attachStation(t, attachSetup{proxy: fake.url})
			boundAcme(t, st)
			until(t, "three polls", 3000, func() bool {
				mu.Lock()
				defer mu.Unlock()
				return 3 == len(polled)
			})
			time.Sleep(400 * time.Millisecond)
			mu.Lock()
			if !reflect.DeepEqual([]float64{4, 4, 4}, polled) {
				t.Fatalf("nothing polls again before the heartbeat: %v", polled)
			}
			mu.Unlock()
			if 1 != len(fake.calls("/v1/register")) {
				t.Fatal("an unmoved version registers nothing")
			}
			if "attached" != st.Status().Mode {
				t.Fatal("a failed poll is not a lost proxy")
			}
		})
	}
}

func TestAttachTheHeartbeatStartsARefusedPollAgain(t *testing.T) {
	withToken(t, attachToken)
	fake := startFake(t, fakeOpts{
		binding: always(map[string]any{"state": "approved", "resolve": "library", "ttlSeconds": 0.6, "version": 1}),
		policy:  func(string, float64, int) *policyAnswer { return &policyAnswer{status: 500} },
	}, 0)
	st := attachStation(t, attachSetup{proxy: fake.url})
	boundAcme(t, st)
	until(t, "three polls", 2000, func() bool { return 3 <= len(fake.calls("/v1/policy/acme")) })
}

func TestAttachLosingTheProxyEndsTheHeldPoll(t *testing.T) {
	withToken(t, attachToken)
	fake := startFake(t, fakeOpts{
		binding: always(map[string]any{"state": "approved", "resolve": "library", "ttlSeconds": 300, "version": 1}),
		forward: func(map[string]any, http.Header, int) proxyAnswer {
			return proxyAnswer{status: 401, body: `{"error":{"code":"station_token_allow","message":"no"}}`}
		},
	}, 0)
	st := attachStation(t, attachSetup{proxy: fake.url})
	h, _ := boundAcme(t, st)
	until(t, "a poll", 3000, func() bool { return 1 == len(fake.calls("/v1/policy/acme")) })
	mustSend(t, h, "http://api.test/x", nil)
	if "solo" != st.Status().Mode {
		t.Fatalf("mode %q", st.Status().Mode)
	}
	until(t, "the poll is cut", 1000, func() bool { return 1 == len(fake.cuts()) })
	if !reflect.DeepEqual([]string{"/v1/policy/acme"}, fake.cuts()) {
		t.Fatalf("cut %v", fake.cuts())
	}
}

func TestAttachARegistrationAndAPollCarryEachValueAsTheCanonicalWritesIt(t *testing.T) {
	withToken(t, attachToken)
	fake := startFake(t, fakeOpts{
		binding: always(map[string]any{"state": "approved", "resolve": "library", "ttlSeconds": 300, "version": 1e21}),
	}, 0)
	st := attachStation(t, attachSetup{proxy: fake.url})
	config := fakeConfig("acme", "FakeSDK", true)
	config["feature"].(map[string]any)["test"] = map[string]any{"options": map[string]any{
		"n": 100.0, "big": int64(math.MaxInt64), "tiny": 5e-324, "list": []any{1e21, 0.1},
		"none": math.NaN(), "over": math.Inf(-1), "typed": []float64{math.Copysign(0, -1), 1e-7},
		"text": "<a&b>\u2028\xff",
	}}
	bindConfig(t, st, config, []string{"station"}, okResponse(), "")
	until(t, "a poll", 3000, func() bool { return 1 == len(fake.calls("/v1/policy/acme")) })
	want := `"options":{"big":9223372036854776000,"list":[1e+21,0.1],"n":100,"none":null,` +
		`"over":null,"text":"<a&b>` + "\u2028\ufffd" + `","tiny":5e-324,"typed":[0,1e-7]}`
	if body := fake.calls("/v1/register")[0].body; !strings.Contains(body, want) {
		t.Fatalf("registration %s", body)
	}
	if query := fake.calls("/v1/policy/acme")[0].query; "version=1e+21" != query {
		t.Fatalf("poll %s", query)
	}
}

// --- AppName: the go.mod the canonical's package.json stands for ---

func TestAppName(t *testing.T) {
	top := t.TempDir()
	put := func(rel string, text string) {
		file := filepath.Join(top, rel)
		if err := os.MkdirAll(filepath.Dir(file), 0o755); nil != err {
			t.Fatal(err)
		}
		if err := os.WriteFile(file, []byte(text), 0o644); nil != err {
			t.Fatal(err)
		}
	}
	for _, dir := range []string{"repo/.git", "repo/a/b/c", "bare/.git", "bare/src"} {
		if err := os.MkdirAll(filepath.Join(top, dir), 0o755); nil != err {
			t.Fatal(err)
		}
	}
	put("repo/go.mod", "module example.com/outer\n\ngo 1.22\n")
	put("repo/a/go.mod", "// module example.com/commented\ngo 1.22\n")
	put("repo/a/b/go.mod", "go 1.22\n")
	put("repo/inner/go.mod", "module example.com/inner // the application\n")
	put("repo/quoted/go.mod", "module \"example.com/quoted\"\n")
	put("go.mod", "module beyond-the-repository\n")

	for _, c := range []struct {
		root, main, want string
	}{
		{"repo/inner", "/srv/main", "example.com/inner"},
		{"repo/quoted", "/srv/main", "example.com/quoted"},
		{"repo/a/b/c", "/srv/main", "example.com/outer"},
		{"bare/src", "/srv/main", "main"},
		{"bare/src", "", ""},
	} {
		if got := station.AppName(filepath.Join(top, c.root), c.main); c.want != got {
			t.Errorf("AppName(%s, %q) = %q, want %q", c.root, c.main, got, c.want)
		}
	}
}
