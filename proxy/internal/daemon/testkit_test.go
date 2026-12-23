package daemon

import (
	"bytes"
	"encoding/base64"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"
	"time"
)

var testkitStart = time.Date(2026, 1, 1, 0, 0, 0, 0, time.UTC)

func newTestkitProxy(t *testing.T, transcript string, mut func(*Config)) (*httptest.Server, *Server, *Testkit) {
	t.Helper()
	kit, err := NewTestkit(testkitStart, []byte(transcript))
	if err != nil {
		t.Fatalf("NewTestkit: %v", err)
	}
	ts, srv := newTestProxyServer(t, func(c *Config) {
		c.Testkit = kit
		if mut != nil {
			mut(c)
		}
	})
	return ts, srv, kit
}

func testkitStateOf(t *testing.T, ts *httptest.Server) map[string]any {
	t.Helper()
	resp := call(t, ts, http.MethodGet, "/v1/testkit", "", nil, "")
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("GET /v1/testkit: %d", resp.StatusCode)
	}
	return decode(t, resp)
}

func usedFlags(t *testing.T, state map[string]any) []bool {
	t.Helper()
	var used []bool
	for _, x := range state["exchanges"].([]any) {
		used = append(used, x.(map[string]any)["used"].(bool))
	}
	return used
}

func roundTrip(t *testing.T, kit *Testkit, method, target string, hdr http.Header, body []byte) (*http.Response, error) {
	t.Helper()
	req, err := http.NewRequest(method, target, bytes.NewReader(body))
	if err != nil {
		t.Fatal(err)
	}
	for k, vs := range hdr {
		req.Header[k] = vs
	}
	if host := hdr.Get("Host"); host != "" {
		req.Host = host
		req.Header.Del("Host")
	}
	return kit.RoundTrip(req)
}

func TestTranscriptIsReadStrictly(t *testing.T) {
	ex := func(request, response string) string {
		return fmt.Sprintf(`{"transcript":1,"exchanges":[{"request":%s,"response":%s}]}`, request, response)
	}
	get := `{"method":"GET","url":"https://api.acme.test/item"}`
	cases := []struct{ name, transcript, want string }{
		{"no version", `{"exchanges":[]}`, `"transcript" must be 1`},
		{"another version", `{"transcript":2,"exchanges":[]}`, `"transcript" must be 1`},
		{"an unknown field", `{"transcript":1,"exchange":[]}`, `unknown field "exchange"`},
		{"an unknown request field", ex(`{"method":"GET","url":"https://a.test/","hedaers":{}}`, `{}`), `unknown field "hedaers"`},
		{"a field in other letters", `{"Transcript":1,"exchanges":[]}`, `unknown field "Transcript"`},
		{"trailing data", `{"transcript":1} {}`, "trailing data"},
		{"no method", ex(`{"url":"https://a.test/"}`, `{}`), "exchange #0: request.method is required"},
		{"a relative url", ex(`{"method":"GET","url":"/item"}`, `{}`), "absolute http or https URL"},
		{"another scheme", ex(`{"method":"GET","url":"ftp://a.test/x"}`, `{}`), "absolute http or https URL"},
		{"a header named twice", ex(`{"method":"GET","url":"https://a.test/","headers":{"Authorization":"a","authorization":"b"}}`, `{}`), "names authorization twice"},
		{"a header that is a number", ex(`{"method":"GET","url":"https://a.test/","headers":{"x":5}}`, `{}`), "cannot unmarshal"},
		{"both request bodies", ex(`{"method":"POST","url":"https://a.test/","body":"a","body64":"YQ=="}`, `{}`), "request has both body and body64"},
		{"bad base64", ex(get, `{"body64":"%%%"}`), "response.body64 is not base64"},
		{"an error beside a status", ex(get, `{"error":"refused","status":500}`), "response.error stands alone"},
		{"a status out of range", ex(get, `{"status":700}`), "response.status 700 is not an HTTP status"},
		{"a null response header", ex(get, `{"headers":{"x":null}}`), "a string or a list of strings"},
		{"a null in a header list", ex(get, `{"headers":{"x":["a",null]}}`), "a string or a list of strings"},
		{"a named exchange", `{"transcript":1,"exchanges":[{"name":"first","request":{"url":"https://a.test/"},"response":{}}]}`, "exchange first: request.method"},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			_, err := NewTestkit(testkitStart, []byte(c.transcript))
			if err == nil {
				t.Fatalf("accepted %s", c.transcript)
			}
			if !strings.Contains(err.Error(), c.want) {
				t.Errorf("error = %q, want it to say %q", err, c.want)
			}
			if !strings.HasPrefix(err.Error(), "testkit transcript: ") {
				t.Errorf("error = %q, want it to name the transcript", err)
			}
		})
	}

	kit, err := NewTestkit(testkitStart, []byte(ex(get, `{"headers":{"set-cookie":["a=1","b=2"],"x-one":"1"}}`)))
	if err != nil {
		t.Fatalf("a valid transcript was refused: %v", err)
	}
	res, err := roundTrip(t, kit, "GET", "https://api.acme.test/item", nil, nil)
	if err != nil {
		t.Fatal(err)
	}
	if res.StatusCode != http.StatusOK || res.Status != "200 OK" {
		t.Errorf("status = %d %q, want 200 by default", res.StatusCode, res.Status)
	}
	if got := res.Header.Values("Set-Cookie"); len(got) != 2 || got[0] != "a=1" || got[1] != "b=2" {
		t.Errorf("Set-Cookie = %v, want both values in order", got)
	}
	if got := res.Header.Get("X-One"); got != "1" {
		t.Errorf("X-One = %q", got)
	}
}

func TestTestkitMatchesARequest(t *testing.T) {
	blob := []byte{0, 1, 2, 255}
	transcript := fmt.Sprintf(`{"transcript":1,"exchanges":[
	  {"name":"no key","request":{"method":"post","url":"https://api.acme.test/item?b=2&a=1",
	    "headers":{"authorization":null,"content-type":"application/json"},"body":"{\"a\":1}"},
	   "response":{"status":201,"body":"created"}},
	  {"name":"bytes","request":{"method":"PUT","url":"https://api.acme.test/blob","body64":%q},
	   "response":{"body64":%q}},
	  {"name":"host","request":{"method":"GET","url":"https://api.acme.test/h","headers":{"host":"other.acme.test"}},
	   "response":{"body":"host"}},
	  {"name":"joined","request":{"method":"GET","url":"https://api.acme.test/j","headers":{"accept":"a/b, c/d"}},
	   "response":{"body":"joined"}}]}`,
		base64.StdEncoding.EncodeToString(blob), base64.StdEncoding.EncodeToString([]byte{9, 8, 7}))
	kit, err := NewTestkit(testkitStart, []byte(transcript))
	if err != nil {
		t.Fatal(err)
	}
	json := http.Header{"Content-Type": {"application/json"}}
	body := func(res *http.Response) string {
		t.Helper()
		b, _ := io.ReadAll(res.Body)
		return string(b)
	}
	misses := []struct {
		name   string
		method string
		url    string
		hdr    http.Header
		body   []byte
	}{
		{"another body", "POST", "https://api.acme.test/item?b=2&a=1", json, []byte(`{"a":2}`)},
		{"a header that must be absent", "POST", "https://api.acme.test/item?b=2&a=1",
			http.Header{"Content-Type": {"application/json"}, "Authorization": {"Bearer x"}}, []byte(`{"a":1}`)},
		{"a header that differs", "POST", "https://api.acme.test/item?b=2&a=1",
			http.Header{"Content-Type": {"text/plain"}}, []byte(`{"a":1}`)},
		{"another query order", "POST", "https://api.acme.test/item?a=1&b=2", json, []byte(`{"a":1}`)},
		{"another method", "GET", "https://api.acme.test/item?b=2&a=1", json, []byte(`{"a":1}`)},
		{"other bytes", "PUT", "https://api.acme.test/blob", nil, []byte{0, 1, 2}},
		{"the URL's own host", "GET", "https://api.acme.test/h", nil, nil},
		{"one value of two", "GET", "https://api.acme.test/j", http.Header{"Accept": {"a/b"}}, nil},
	}
	for _, m := range misses {
		if res, err := roundTrip(t, kit, m.method, m.url, m.hdr, m.body); err == nil {
			t.Errorf("%s: matched, answering %d", m.name, res.StatusCode)
		} else if !strings.Contains(err.Error(), "no unused exchange") {
			t.Errorf("%s: error = %q", m.name, err)
		}
	}
	if kit.state().Unmatched != len(misses) {
		t.Errorf("unmatched = %d, want %d", kit.state().Unmatched, len(misses))
	}

	res, err := roundTrip(t, kit, "POST", "https://api.acme.test/item?b=2&a=1",
		http.Header{"content-type": {"application/json"}}, []byte(`{"a":1}`))
	if err != nil || res.StatusCode != http.StatusCreated || body(res) != "created" {
		t.Errorf("no key: %v %v", err, res)
	}
	res, err = roundTrip(t, kit, "PUT", "https://api.acme.test/blob", nil, blob)
	if err != nil || !bytes.Equal([]byte(body(res)), []byte{9, 8, 7}) {
		t.Errorf("bytes: %v", err)
	}
	res, err = roundTrip(t, kit, "GET", "https://api.acme.test/h", http.Header{"Host": {"other.acme.test"}}, nil)
	if err != nil || body(res) != "host" {
		t.Errorf("host: %v", err)
	}
	res, err = roundTrip(t, kit, "GET", "https://api.acme.test/j", http.Header{"Accept": {"a/b", "c/d"}}, nil)
	if err != nil || body(res) != "joined" {
		t.Errorf("joined: %v", err)
	}
	for i, used := range kit.state().Exchanges {
		if !used.Used {
			t.Errorf("exchange %d unused", i)
		}
	}
	if _, err := roundTrip(t, kit, "GET", "https://api.acme.test/h", http.Header{"Host": {"other.acme.test"}}, nil); err == nil {
		t.Error("an exchange answered twice")
	}
}

func TestTestkitAnswersTheFirstUnusedMatch(t *testing.T) {
	kit, err := NewTestkit(testkitStart, []byte(`{"transcript":1,"exchanges":[
	  {"name":"a","request":{"method":"GET","url":"https://api.acme.test/x"},"response":{"body":"a"}},
	  {"name":"other","request":{"method":"GET","url":"https://api.acme.test/y"},"response":{"body":"y"}},
	  {"name":"b","request":{"method":"GET","url":"https://api.acme.test/x"},"response":{"body":"b"}},
	  {"name":"down","request":{"method":"GET","url":"https://api.acme.test/x"},"response":{"error":"connection refused"}}]}`))
	if err != nil {
		t.Fatal(err)
	}
	for _, want := range []string{"a", "b"} {
		res, err := roundTrip(t, kit, "GET", "https://api.acme.test/x", nil, nil)
		if err != nil {
			t.Fatal(err)
		}
		if got, _ := io.ReadAll(res.Body); string(got) != want {
			t.Errorf("answer = %q, want %q", got, want)
		}
	}
	_, err = roundTrip(t, kit, "GET", "https://api.acme.test/x", nil, nil)
	if err == nil || err.Error() != "testkit: connection refused" {
		t.Errorf("error = %v, want the transcript's error", err)
	}
	if used := kit.state().Exchanges; used[1].Used {
		t.Error("the exchange for another URL was used")
	}
}

func TestTestkitAnswersForward(t *testing.T) {
	cfgPath := stationJSONFor(t, `"api.acme.test"`, "library", "full")
	ts, srv, _ := newTestkitProxy(t, `{"transcript":1,"exchanges":[
	  {"name":"list","request":{"method":"GET","url":"https://api.acme.test/item?page=1"},
	   "response":{"status":200,"headers":{"content-type":"application/json","set-cookie":["a=1","b=2"]},
	     "body":"{\"n\":1}"}}]}`, func(c *Config) { c.StationConfigPath = cfgPath })
	session, _ := registerInstance(t, ts, "voxgig-solardemo", "https://api.acme.test")
	env := envelope(t, "https://api.acme.test/item?page=1", "GET", nil, "")

	resp := forward(t, ts, session, nil, env)
	if resp.StatusCode != http.StatusOK || resp.Header.Get("Station-Status") != "200" {
		t.Fatalf("forward = %d, Station-Status %q", resp.StatusCode, resp.Header.Get("Station-Status"))
	}
	if got := resp.Header.Get("Station-Up-Content-Type"); got != "application/json" {
		t.Errorf("Station-Up-Content-Type = %q", got)
	}
	if got := resp.Header.Values("Station-Up-Set-Cookie"); len(got) != 2 {
		t.Errorf("Station-Up-Set-Cookie = %v, want both", got)
	}
	if got, _ := io.ReadAll(resp.Body); string(got) != `{"n":1}` {
		t.Errorf("body = %q", got)
	}

	resp = forward(t, ts, session, nil, env)
	if resp.StatusCode != http.StatusBadGateway {
		t.Fatalf("a second forward = %d, want 502: each exchange answers once", resp.StatusCode)
	}
	m := decode(t, resp)["error"].(map[string]any)
	if m["code"] != CodeUpstream || !strings.Contains(m["message"].(string), "testkit: no unused exchange") {
		t.Errorf("error = %v", m)
	}

	state := testkitStateOf(t, ts)
	if used := usedFlags(t, state); len(used) != 1 || !used[0] {
		t.Errorf("used = %v", used)
	}
	if state["unmatched"].(float64) != 1 {
		t.Errorf("unmatched = %v, want 1", state["unmatched"])
	}
	for _, c := range srv.captures.Snapshot() {
		if c.T != "2026-01-01T00:00:00.000Z" || c.DurationMs != 0 {
			t.Errorf("capture at %s lasting %dms, want the testkit clock's time and no duration", c.T, c.DurationMs)
		}
	}
}

func TestTestkitClockExpiresAGrant(t *testing.T) {
	cfgPath := stationJSONFor(t, `"api.acme.test"`, "proxy", "full")
	item := `{"method":"GET","url":"https://api.acme.test/item","headers":{"authorization":"Bearer ` + testSecret + `"}}`
	ts, srv, _ := newTestkitProxy(t, `{"transcript":1,"exchanges":[
	  {"name":"first","request":`+item+`,"response":{"body":"first"}},
	  {"name":"second","request":`+item+`,"response":{"body":"second"}}]}`, func(c *Config) {
		c.StationConfigPath = cfgPath
		c.SessionTTL = time.Hour
	})
	if resp := call(t, ts, http.MethodPost, "/v1/approve/voxgig-solardemo", "", nil, ""); resp.StatusCode != http.StatusOK {
		t.Fatalf("approve: %d", resp.StatusCode)
	}
	env := envelope(t, "https://api.acme.test/item", "GET",
		map[string]any{"Authorization": "Bearer [station:voxgig-solardemo]"}, "")
	send := func(session, grant string) *http.Response {
		return forward(t, ts, session, map[string]string{"Station-Grant": grant}, env)
	}

	session, binding := registerInstance(t, ts, "voxgig-solardemo", "https://api.acme.test")
	grant, _ := binding["grant"].(string)
	resp := send(session, grant)
	if got, _ := io.ReadAll(resp.Body); resp.StatusCode != http.StatusOK || string(got) != "first" {
		t.Fatalf("first send = %d %q", resp.StatusCode, got)
	}

	resp = call(t, ts, http.MethodPost, "/v1/testkit/clock", `{"advance":"16m"}`, nil, "")
	if clock := decode(t, resp)["clock"]; clock != "2026-01-01T00:16:00Z" {
		t.Fatalf("clock = %v", clock)
	}
	resp = send(session, grant)
	if resp.StatusCode != http.StatusForbidden || errCode(t, resp) != CodeGrantExpired {
		t.Fatalf("a send past the grant's TTL = %d, want 403 %s", resp.StatusCode, CodeGrantExpired)
	}

	session2, binding2 := registerInstance(t, ts, "voxgig-solardemo", "https://api.acme.test")
	grant2, _ := binding2["grant"].(string)
	if session2 == session || grant2 == grant || grant2 == "" {
		t.Fatal("re-registration must mint a new session and grant")
	}
	resp = send(session2, grant2)
	if got, _ := io.ReadAll(resp.Body); resp.StatusCode != http.StatusOK || string(got) != "second" {
		t.Fatalf("send after renewal = %d %q", resp.StatusCode, got)
	}

	state := testkitStateOf(t, ts)
	if used := usedFlags(t, state); len(used) != 2 || !used[0] || !used[1] || state["unmatched"].(float64) != 0 {
		t.Errorf("state = %v", state)
	}
	captures := srv.captures.Snapshot()
	if len(captures) != 2 || captures[0].T != "2026-01-01T00:00:00.000Z" || captures[1].T != "2026-01-01T00:16:00.000Z" {
		t.Errorf("captures are not stamped by the testkit clock: %+v", captures)
	}
	if strings.Contains(srv.captures.DumpForScan(), testSecret) {
		t.Fatal("the capture store holds the secret")
	}
}

func TestTestkitAnswersStationCall(t *testing.T) {
	cfgPath := stationJSONFor(t, `"api.acme.test"`, "proxy", "full")
	ts, srv, _ := newTestkitProxy(t, `{"transcript":1,"exchanges":[
	  {"name":"planets","request":{"method":"GET","url":"https://api.acme.test/planet",
	    "headers":{"authorization":"Bearer `+testSecret+`"}},
	   "response":{"headers":{"content-type":"application/json"},"body":"[{\"id\":\"p1\"}]"}}]}`,
		func(c *Config) { c.StationConfigPath = cfgPath })
	if resp := call(t, ts, http.MethodPost, "/v1/approve/voxgig-solardemo", "", nil, ""); resp.StatusCode != http.StatusOK {
		t.Fatalf("approve: %d", resp.StatusCode)
	}
	registerDescriptor(t, ts, "voxgig-solardemo", fullDescriptor("https://api.acme.test"))

	payload, isErr := agentTool(t, ts, "station_call", map[string]any{
		"plugin": "voxgig-solardemo", "entity": "planet", "op": "list",
	})
	if isErr {
		t.Fatalf("station_call errored: %v", payload)
	}
	if !strings.Contains(fmt.Sprint(payload), "p1") {
		t.Errorf("payload = %v, want the transcript's body", payload)
	}
	for _, c := range srv.captures.Snapshot() {
		if c.T != "2026-01-01T00:00:00.000Z" || c.DurationMs != 0 {
			t.Errorf("capture at %s lasting %dms, want the testkit clock's time and no duration", c.T, c.DurationMs)
		}
	}

	payload, isErr = agentTool(t, ts, "station_call", map[string]any{
		"plugin": "voxgig-solardemo", "entity": "planet", "op": "list",
	})
	if code, _ := toolErrCode(t, payload); !isErr || code != CodeUpstream {
		t.Errorf("a second call = %v, want %s: each exchange answers once", payload, CodeUpstream)
	}
}

func TestTestkitAnswersStationReplay(t *testing.T) {
	cfgPath := stationJSONFor(t, `"api.acme.test"`, "proxy", "full")
	exchange := func(name string, body string) string {
		return `{"name":"` + name + `","request":{"method":"GET","url":"https://api.acme.test/planet",
		    "headers":{"authorization":"Bearer ` + testSecret + `"}},"response":{"body":"` + body + `"}}`
	}
	ts, srv, _ := newTestkitProxy(t, `{"transcript":1,"exchanges":[`+
		exchange("call", "first")+`,`+exchange("replay", "second")+`]}`,
		func(c *Config) { c.StationConfigPath = cfgPath })
	if resp := call(t, ts, http.MethodPost, "/v1/approve/voxgig-solardemo", "", nil, ""); resp.StatusCode != http.StatusOK {
		t.Fatalf("approve: %d", resp.StatusCode)
	}
	registerDescriptor(t, ts, "voxgig-solardemo", fullDescriptor("https://api.acme.test"))
	if payload, isErr := agentTool(t, ts, "station_call", map[string]any{
		"plugin": "voxgig-solardemo", "entity": "planet", "op": "list",
	}); isErr {
		t.Fatalf("station_call errored: %v", payload)
	}
	captured := srv.captures.Snapshot()[0]

	payload, isErr := agentTool(t, ts, "station_replay", map[string]any{"id": captured.ID})
	if isErr || payload["body"] != "second" {
		t.Fatalf("replay = %v, want the transcript's second answer", payload)
	}
	if used := usedFlags(t, testkitStateOf(t, ts)); len(used) != 2 || !used[1] {
		t.Errorf("used = %v", used)
	}
}

func TestTestkitRoutes(t *testing.T) {
	t.Run("absent outside testkit mode", func(t *testing.T) {
		ts := newTestProxy(t, nil)
		for _, r := range []struct{ method, path string }{
			{http.MethodGet, "/v1/testkit"},
			{http.MethodPost, "/v1/testkit/clock"},
			{http.MethodPut, "/v1/testkit/transcript"},
		} {
			resp := call(t, ts, r.method, r.path, "{}", nil, "")
			if resp.StatusCode != http.StatusNotFound || errCode(t, resp) != CodeNoRoute {
				t.Errorf("%s %s = %d, want 404", r.method, r.path, resp.StatusCode)
			}
		}
		if _, present := decode(t, call(t, ts, http.MethodGet, "/v1/status", "", nil, ""))["testkit"]; present {
			t.Error("status reports a testkit outside testkit mode")
		}
	})

	ts, _, kit := newTestkitProxy(t, `{"transcript":1,"exchanges":[
	  {"name":"a","request":{"method":"GET","url":"https://api.acme.test/a"},"response":{}}]}`, nil)

	t.Run("token and method", func(t *testing.T) {
		resp := call(t, ts, http.MethodGet, "/v1/testkit", "", map[string]string{"Authorization": ""}, "")
		if resp.StatusCode != http.StatusUnauthorized {
			t.Errorf("no token = %d, want 401", resp.StatusCode)
		}
		resp = call(t, ts, http.MethodGet, "/v1/testkit/clock", "", nil, "")
		if resp.StatusCode != http.StatusMethodNotAllowed || errCode(t, resp) != CodeNoRoute {
			t.Errorf("GET clock = %d, want 405", resp.StatusCode)
		}
	})

	t.Run("clock", func(t *testing.T) {
		for _, body := range []string{``, `{}`, `{"advance":16}`, `{"advance":"soon"}`, `{"advance":"-1m"}`, `{"advance":"1m","by":"me"}`} {
			resp := call(t, ts, http.MethodPost, "/v1/testkit/clock", body, nil, "")
			if resp.StatusCode != http.StatusBadRequest || errCode(t, resp) != CodeTestkitInvalid {
				t.Errorf("clock %s = %d, want 400 %s", body, resp.StatusCode, CodeTestkitInvalid)
			}
		}
		resp := call(t, ts, http.MethodPost, "/v1/testkit/clock", `{"advance":"1.5s"}`, nil, "")
		if clock := decode(t, resp)["clock"]; clock != "2026-01-01T00:00:01.5Z" {
			t.Errorf("clock = %v", clock)
		}
		status := decode(t, call(t, ts, http.MethodGet, "/v1/status", "", nil, ""))
		if kit, _ := status["testkit"].(map[string]any); kit == nil || kit["clock"] != "2026-01-01T00:00:01.5Z" {
			t.Errorf("status testkit = %v", status["testkit"])
		}
		if status["uptimeSeconds"].(float64) != 1 {
			t.Errorf("uptime = %v, want the clock's 1s", status["uptimeSeconds"])
		}
	})

	t.Run("transcript", func(t *testing.T) {
		if _, err := roundTrip(t, kit, "GET", "https://api.acme.test/a", nil, nil); err != nil {
			t.Fatal(err)
		}
		if _, err := roundTrip(t, kit, "GET", "https://api.acme.test/b", nil, nil); err == nil {
			t.Fatal("an unknown URL matched")
		}
		resp := call(t, ts, http.MethodPut, "/v1/testkit/transcript", `{"transcript":1,"exchanges":[{}]}`, nil, "")
		if resp.StatusCode != http.StatusBadRequest || errCode(t, resp) != CodeTestkitInvalid {
			t.Errorf("an invalid transcript = %d, want 400", resp.StatusCode)
		}
		resp = call(t, ts, http.MethodPut, "/v1/testkit/transcript", `{"transcript":1,"exchanges":[
		  {"name":"x","request":{"method":"GET","url":"https://api.acme.test/x"},"response":{}},
		  {"name":"y","request":{"method":"GET","url":"https://api.acme.test/y"},"response":{}}]}`, nil, "")
		if resp.StatusCode != http.StatusOK {
			t.Fatalf("PUT transcript = %d", resp.StatusCode)
		}
		state := decode(t, resp)
		names := []string{}
		for _, x := range state["exchanges"].([]any) {
			names = append(names, x.(map[string]any)["name"].(string))
		}
		if strings.Join(names, ",") != "x,y" || state["unmatched"].(float64) != 0 {
			t.Errorf("state = %v, want the new transcript and no misses", state)
		}
		if used := usedFlags(t, state); used[0] || used[1] {
			t.Errorf("used = %v, want a new transcript unused", used)
		}
		if state["clock"] != "2026-01-01T00:00:01.5Z" {
			t.Errorf("clock = %v, want it kept across a new transcript", state["clock"])
		}
	})
}

// Durations read the daemon's clock, which steps here on every read: a
// wall-clock duration would round to zero.
func TestDurationsReadTheDaemonClock(t *testing.T) {
	up := newUpstream(t)
	var mu sync.Mutex
	tick := testkitStart
	cfgPath := stationJSONFor(t, `"127.0.0.1"`, "library", "full")
	ts, srv := newTestProxyServer(t, func(c *Config) {
		c.StationConfigPath = cfgPath
		c.SessionTTL = 24 * time.Hour
		c.Now = func() time.Time {
			mu.Lock()
			defer mu.Unlock()
			tick = tick.Add(time.Second)
			return tick
		}
	})
	session := registerDescriptor(t, ts, "voxgig-solardemo", fullDescriptor(up.ts.URL))
	if resp := forward(t, ts, session, nil, envelope(t, up.ts.URL+"/planet", "GET", nil, "")); resp.StatusCode != http.StatusOK {
		t.Fatalf("forward = %d", resp.StatusCode)
	}
	if payload, isErr := agentTool(t, ts, "station_call", map[string]any{
		"plugin": "voxgig-solardemo", "entity": "planet", "op": "list",
	}); isErr {
		t.Fatalf("station_call errored: %v", payload)
	}
	captures := srv.captures.Snapshot()
	if len(captures) != 2 {
		t.Fatalf("captures = %d, want forward's and station_call's", len(captures))
	}
	for _, c := range captures {
		if c.DurationMs < 1000 || c.DurationMs > 10_000 {
			t.Errorf("%s capture lasted %dms, want a few of the daemon clock's steps", c.Corr, c.DurationMs)
		}
	}
}
