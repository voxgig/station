package daemon

import (
	"encoding/json"
	"fmt"
	"net/http"
	"net/url"
	"strings"
	"testing"
)

// station_call builds the request the generated SDK would: the opShape
// canonical point, and the credential in the SDK's own format. The live
// transcript found both wrong: a create aimed at a `$action` route, and
// an apiKey scheme's raw key sent as "Bearer <key>".
func TestStationCallBuildsTheRequestAsTheSDKDoes(t *testing.T) {
	up := newUpstream(t)
	cfgPath := stationJSONFor(t, `"127.0.0.1"`, "proxy", "full")
	ts, _ := newTestProxyServer(t, func(c *Config) { c.StationConfigPath = cfgPath })
	if resp := call(t, ts, http.MethodPost, "/v1/approve/voxgig-solardemo", "", nil, ""); resp.StatusCode != http.StatusOK {
		t.Fatalf("approve: %d", resp.StatusCode)
	}
	registerDescriptor(t, ts, "voxgig-solardemo", fmt.Sprintf(`{"station":1,"name":"Solardemo",
	  "slug":"voxgig-solardemo","base":%q,"auth":{"active":true,"prefix":""},
	  "entities":{"planet":{"fields":{},"ops":{"list":{"points":[
	    {"method":"GET","path":"/planet/{id}/orbit","select":{"$action":"orbit","exist":["id"]}},
	    {"method":"GET","path":"/planet","select":{}}]}}}}}`, up.ts.URL))

	payload, isErr := agentTool(t, ts, "station_call", map[string]any{
		"plugin": "voxgig-solardemo", "entity": "planet", "op": "list",
	})
	if isErr {
		t.Fatalf("call errored: %v", payload)
	}
	req := up.last(t)
	if req.Path != "/planet" {
		t.Errorf("upstream path = %q, want /planet: the entity's own route, not the $action route listed first", req.Path)
	}
	if got := req.Headers.Get("Authorization"); got != testSecret {
		t.Errorf("upstream Authorization = %q, want the raw key: an empty prefix is an apiKey scheme", got)
	}
	if canonical, _ := payload["canonical"].(map[string]any); canonical["path"] != "/planet" {
		t.Errorf("canonical echo = %v, want path /planet", canonical)
	}
}

func TestCanonicalPointFallsBackToTheFirst(t *testing.T) {
	action := func(name string) map[string]json.RawMessage {
		return map[string]json.RawMessage{"$action": json.RawMessage(`"` + name + `"`)}
	}
	points := []mcpPoint{{Path: "/a", Select: action("a")}, {Path: "/b", Select: action("b")}}
	if got := canonicalPoint(points).Path; got != "/a" {
		t.Errorf("all action routes: got %q, want the first, /a", got)
	}
	points = append(points, mcpPoint{Path: "/own"})
	if got := canonicalPoint(points).Path; got != "/own" {
		t.Errorf("got %q, want the entity's own route /own", got)
	}
}

func TestCredentialFollowsTheSDKPrefixRule(t *testing.T) {
	cases := []struct {
		auth *mcpAuth
		want string
	}{
		{&mcpAuth{Active: true, Prefix: ""}, "k"},
		{&mcpAuth{Active: true, Prefix: "Bearer"}, "Bearer k"},
		{&mcpAuth{Active: true, Prefix: "Token"}, "Token k"},
		{nil, "Bearer k"},
	}
	for _, c := range cases {
		if got := credential(c.auth, "k"); got != c.want {
			t.Errorf("credential(%+v) = %q, want %q", c.auth, got, c.want)
		}
	}
}

func TestCredentialGoesWhereTheDescriptorSays(t *testing.T) {
	target, _ := url.Parse("http://h/p?api_key=agent&page=2")
	cases := []struct {
		name   string
		auth   *mcpAuth
		header string
		want   string
		url    string
	}{
		{"no auth block", nil, "Authorization", "Bearer k", "http://h/p?api_key=agent&page=2"},
		{"a renamed header", &mcpAuth{Active: true, Name: "x-api-key"}, "X-Api-Key", "k",
			"http://h/p?api_key=agent&page=2"},
		{"a query parameter", &mcpAuth{Active: true, Prefix: "Bearer", In: "query", Name: "api_key"}, "", "",
			"http://h/p?page=2&api_key=k%20%2B"},
		{"a cookie", &mcpAuth{Active: true, Prefix: "Bearer", In: "Cookie", Name: "sid"}, "Cookie", "sid=k +",
			"http://h/p?api_key=agent&page=2"},
	}
	for _, c := range cases {
		value := "k"
		if c.auth != nil && c.auth.In != "" {
			value = "k +"
		}
		h, sent := withCredential(c.auth, http.Header{"Accept": {"application/json"}}, target, value)
		if sent != c.url {
			t.Errorf("%s: url = %q, want %q", c.name, sent, c.url)
		}
		for k := range h {
			if k != "Accept" && k != c.header {
				t.Errorf("%s: unexpected header %s", c.name, k)
			}
		}
		if c.header != "" && h.Get(c.header) != c.want {
			t.Errorf("%s: %s = %q, want %q", c.name, c.header, h.Get(c.header), c.want)
		}
	}
	if target.String() != "http://h/p?api_key=agent&page=2" {
		t.Errorf("the target was changed: %q", target)
	}
}

func TestFillCredentialKeepsWhatTheRequestCarries(t *testing.T) {
	query := &mcpAuth{Active: true, In: "query", Name: "api_key"}
	for raw, want := range map[string]string{
		"http://h/p":               "http://h/p?api_key=a%20b%2Bc",
		"http://h/p?":              "http://h/p?api_key=a%20b%2Bc",
		"http://h/p?a=%7e#f?x":     "http://h/p?a=%7e&api_key=a%20b%2Bc#f?x",
		"http://h/p#f":             "http://h/p?api_key=a%20b%2Bc#f",
		"http://h/p?api_key=mine":  "http://h/p?api_key=mine",
		"http://h/p?api_key=&page": "http://h/p?api_key=&page",
	} {
		if got := fillCredential(query, http.Header{}, raw, "a b+c"); got != want {
			t.Errorf("fill %q = %q, want %q", raw, got, want)
		}
	}

	cookie := &mcpAuth{Active: true, In: "cookie", Name: "sid"}
	for existing, want := range map[string]string{"": "sid=k", "a=1": "a=1; sid=k", "a=1; sid=z": "a=1; sid=z"} {
		h := http.Header{}
		if existing != "" {
			h.Set("Cookie", existing)
		}
		fillCredential(cookie, h, "http://h/p", "k")
		if got := h.Get("Cookie"); got != want {
			t.Errorf("cookie %q: got %q, want %q", existing, got, want)
		}
	}

	renamed := &mcpAuth{Active: true, Name: "x-api-key"}
	h := http.Header{}
	fillCredential(renamed, h, "http://h/p", "k")
	if h.Get("X-Api-Key") != "k" || h.Get("Authorization") != "" {
		t.Errorf("renamed header: %v", h)
	}
	h = http.Header{"X-Api-Key": {"mine"}}
	fillCredential(renamed, h, "http://h/p", "k")
	if h.Get("X-Api-Key") != "mine" {
		t.Errorf("a header the request carries was replaced: %v", h)
	}
	h = http.Header{}
	fillCredential(&mcpAuth{Active: true, Prefix: "Token"}, h, "http://h/p", "k")
	if h.Get("Authorization") != "Token k" {
		t.Errorf("Authorization = %q, want the SDK's prefix", h.Get("Authorization"))
	}
}

// station_call sends the credential under the descriptor's name and in
// its place, and the capture holds the placeholder there instead.
func TestStationCallPlacesTheCredentialAsTheDescriptorSays(t *testing.T) {
	cases := []struct {
		name, auth, query, header, value string
	}{
		{"query", `{"active":true,"prefix":"","in":"query","name":"api_key"}`,
			"page=2&api_key=" + testSecret, "", ""},
		{"renamed header", `{"active":true,"prefix":"","name":"x-api-key"}`,
			"page=2", "X-Api-Key", testSecret},
		{"cookie", `{"active":true,"prefix":"Bearer","in":"cookie","name":"sid"}`,
			"page=2", "Cookie", "sid=" + testSecret},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			up := newUpstream(t)
			cfgPath := stationJSONFor(t, `"127.0.0.1"`, "proxy", "full")
			ts, srv := newTestProxyServer(t, func(c *Config) { c.StationConfigPath = cfgPath })
			if resp := call(t, ts, http.MethodPost, "/v1/approve/voxgig-solardemo", "", nil, ""); resp.StatusCode != http.StatusOK {
				t.Fatalf("approve: %d", resp.StatusCode)
			}
			registerDescriptor(t, ts, "voxgig-solardemo", fmt.Sprintf(`{"station":1,"name":"Solardemo",
			  "slug":"voxgig-solardemo","base":%q,"auth":%s,
			  "entities":{"planet":{"fields":{},"ops":{"list":{"points":[
			    {"method":"GET","path":"/planet","select":{}}]}}}}}`, up.ts.URL, c.auth))

			payload, isErr := agentTool(t, ts, "station_call", map[string]any{
				"plugin": "voxgig-solardemo", "entity": "planet", "op": "list",
				"query": map[string]any{"page": 2},
			})
			if isErr {
				t.Fatalf("call errored: %v", payload)
			}
			req := up.last(t)
			if req.Query != c.query {
				t.Errorf("upstream query = %q, want %q", req.Query, c.query)
			}
			if c.header != "" && req.Headers.Get(c.header) != c.value {
				t.Errorf("upstream %s = %q, want %q", c.header, req.Headers.Get(c.header), c.value)
			}
			if got := req.Headers.Get("Authorization"); got != "" {
				t.Errorf("upstream Authorization = %q, want none: the descriptor names another place", got)
			}

			if strings.Contains(srv.captures.DumpForScan(), testSecret) {
				t.Fatal("the capture store holds the secret")
			}
			last := srv.captures.Snapshot()[len(srv.captures.Snapshot())-1]
			if c.name == "query" && !strings.Contains(last.ReqURL, "api_key=%5Bstation%3Avoxgig-solardemo%5D") {
				t.Errorf("captured url = %q, want the placeholder in the credential's place", last.ReqURL)
			}
		})
	}
}

// Where the application resolves the credential, an agent may pass a key of
// its own as a query value, and the capture keeps no more of it than the SDK's.
func TestStationCallCapturesNoKeyTheAgentPasses(t *testing.T) {
	up := newUpstream(t)
	cfgPath := stationJSONFor(t, `"127.0.0.1"`, "library", "meta")
	ts, srv := newTestProxyServer(t, func(c *Config) { c.StationConfigPath = cfgPath })
	registerDescriptor(t, ts, "voxgig-solardemo", fmt.Sprintf(`{"station":1,"name":"Solardemo",
	  "slug":"voxgig-solardemo","base":%q,"auth":{"active":true,"prefix":"","in":"query","name":"api_key"},
	  "entities":{"planet":{"fields":{},"ops":{"list":{"points":[
	    {"method":"GET","path":"/planet","select":{}}]}}}}}`, up.ts.URL))
	if payload, isErr := agentTool(t, ts, "station_call", map[string]any{
		"plugin": "voxgig-solardemo", "entity": "planet", "op": "list",
		"query": map[string]any{"api_key": "agent-key-9", "page": 2},
	}); isErr {
		t.Fatalf("call errored: %v", payload)
	}
	if got := up.last(t).Query; got != "api_key=agent-key-9&page=2" {
		t.Fatalf("upstream query = %q", got)
	}
	if got := srv.captures.Snapshot()[0].ReqURL; !strings.HasSuffix(got, "/planet?api_key="+redactedMarker+"&page=2") {
		t.Errorf("captured url = %q", got)
	}
}

// station_call says what it did with the credential, so an upstream
// refusal of a call that carried none does not read as a wrong key.
func TestStationCallSaysWhetherItSentTheCredential(t *testing.T) {
	bearer := `{"active":true,"prefix":"Bearer","name":"authorization"}`
	cases := []struct {
		name, resolve, auth string
		approve             bool
		want                string
	}{
		{"R2", "proxy", bearer, true, "sent: "},
		{"R1", "library", bearer, true, `not sent (R1): the application resolves this secret`},
		{"pending", "proxy", bearer, false, "run voxgig-station approve voxgig-solardemo"},
		{"auth off", "proxy", `{"active":false}`, true, noCredential},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			up := newUpstream(t)
			cfgPath := stationJSONFor(t, `"127.0.0.1"`, c.resolve, "full")
			ts, _ := newTestProxyServer(t, func(cfg *Config) { cfg.StationConfigPath = cfgPath })
			if c.approve {
				if resp := call(t, ts, http.MethodPost, "/v1/approve/voxgig-solardemo", "", nil, ""); resp.StatusCode != http.StatusOK {
					t.Fatalf("approve: %d", resp.StatusCode)
				}
			}
			registerDescriptor(t, ts, "voxgig-solardemo", fmt.Sprintf(`{"station":1,"name":"Solardemo",
			  "slug":"voxgig-solardemo","base":%q,"auth":%s,
			  "entities":{"planet":{"fields":{},"ops":{"list":{"points":[
			    {"method":"GET","path":"/planet","select":{}}]}}}}}`, up.ts.URL, c.auth))

			payload, isErr := agentTool(t, ts, "station_call", map[string]any{
				"plugin": "voxgig-solardemo", "entity": "planet", "op": "list",
			})
			if isErr {
				t.Fatalf("call errored: %v", payload)
			}
			got, _ := payload["credential"].(string)
			if !strings.Contains(got, c.want) {
				t.Errorf("credential = %q, want it to say %q", got, c.want)
			}
			sent := up.last(t).Headers.Get("Authorization") != ""
			if sent != strings.HasPrefix(got, "sent: ") {
				t.Errorf("credential = %q, but an Authorization header went: %v", got, sent)
			}
		})
	}
}

// R2's fallback, for an envelope that holds no placeholder, places the
// credential where the descriptor says, as the SDK would.
func TestForwardR2FallbackFollowsTheDescriptor(t *testing.T) {
	up := newUpstream(t)
	cfgPath := stationJSONFor(t, `"127.0.0.1"`, "proxy", "full")
	ts, srv := newTestProxyServer(t, func(c *Config) { c.StationConfigPath = cfgPath })
	if resp := call(t, ts, http.MethodPost, "/v1/approve/voxgig-solardemo", "", nil, ""); resp.StatusCode != http.StatusOK {
		t.Fatalf("approve: %d", resp.StatusCode)
	}
	desc := fmt.Sprintf(`{"station":1,"name":"Solardemo","slug":"voxgig-solardemo","base":%q,
	  "auth":{"active":true,"prefix":"","name":"x-api-key"}}`, up.ts.URL)
	resp := call(t, ts, http.MethodPost, "/v1/register",
		fmt.Sprintf(`{"descriptor":%s,"process":{"pid":7,"lang":"go","app":"t"},"instance":"voxgig-solardemo"}`, desc),
		nil, "")
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("register: %d", resp.StatusCode)
	}
	m := decode(t, resp)
	session, _ := m["session"].(string)
	binding, _ := m["binding"].(map[string]any)
	grant, _ := binding["grant"].(string)
	if grant == "" {
		t.Fatalf("no grant in %v", m)
	}

	resp = forward(t, ts, session, map[string]string{"Station-Grant": grant},
		envelope(t, up.ts.URL+"/planet", "GET", map[string]any{"Accept": "application/json"}, ""))
	if got := resp.Header.Get("Station-Status"); got != "200" {
		t.Fatalf("Station-Status = %q", got)
	}
	req := up.last(t)
	if got := req.Headers.Get("X-Api-Key"); got != testSecret {
		t.Errorf("upstream X-Api-Key = %q, want the raw key", got)
	}
	if got := req.Headers.Get("Authorization"); got != "" {
		t.Errorf("upstream Authorization = %q, want none", got)
	}
	if strings.Contains(srv.captures.DumpForScan(), testSecret) {
		t.Fatal("the capture store holds the secret")
	}
}

// §15: what a failed call says holds no part of a base's user:password@.
func TestAFailedCallSaysNoPasswordOfItsBase(t *testing.T) {
	up := newUpstream(t)
	up.ts.Close()
	host := strings.TrimPrefix(up.ts.URL, "http://")
	for _, c := range []struct{ name, base, code, says string }{
		{"a pair", "http://svc-user-31:s3cret-31@" + host, CodeUpstream, `Get "` + up.ts.URL + `/planet"`},
		{"a key for a user name", "http://s3cret-31@" + host, CodeUpstream, `Get "` + up.ts.URL + `/planet"`},
		{"a percent sign that encodes nothing", "http://svc-user-31:s3cret-31%zz@" + host, CodeForwardInvalid, "make no absolute http(s) URL"},
		{"no scheme", "svc-user-31:s3cret-31@" + host, CodeForwardInvalid, "make no absolute http(s) URL"},
		{"another scheme", "ftp://svc-user-31:s3cret-31@" + host, CodeForwardInvalid, "make no absolute http(s) URL"},
		{"no host", "http://svc-user-31:s3cret-31@/v1", CodeForwardInvalid, "make no absolute http(s) URL"},
	} {
		t.Run(c.name, func(t *testing.T) {
			ts, srv := newTestProxyServer(t, nil)
			registerDescriptor(t, ts, "voxgig-solardemo", fullDescriptor(c.base))
			payload, isErr := agentTool(t, ts, "station_call", map[string]any{
				"plugin": "voxgig-solardemo", "entity": "planet", "op": "list"})
			if !isErr {
				t.Fatalf("the call answered %v", payload)
			}
			said := fmt.Sprint(payload)
			if code, _ := toolErrCode(t, payload); code != c.code || !strings.Contains(said, c.says) {
				t.Errorf("the call said %s, want %s and %s", said, c.code, c.says)
			}
			for _, secret := range []string{"svc-user-31", "s3cret-31"} {
				if strings.Contains(said+srv.captures.DumpForScan(), secret) {
					t.Errorf("the call or its capture holds %s: %s", secret, said)
				}
			}
		})
	}
}

// A body that fails is the call's failure: the agent is not handed part of
// one under the status it came with.
func TestStationCallFailsOnABodyThatFails(t *testing.T) {
	up := newUpstream(t)
	cfgPath := stationJSONFor(t, `"127.0.0.1"`, "proxy", "full")
	ts, srv := newTestProxyServer(t, func(c *Config) { c.StationConfigPath = cfgPath })
	if resp := call(t, ts, http.MethodPost, "/v1/approve/voxgig-solardemo", "", nil, ""); resp.StatusCode != http.StatusOK {
		t.Fatalf("approve: %d", resp.StatusCode)
	}
	registerDescriptor(t, ts, "voxgig-solardemo", fmt.Sprintf(`{"station":1,"name":"Solardemo",
	  "slug":"voxgig-solardemo","base":%q,"auth":{"active":true,"prefix":""},
	  "entities":{"planet":{"fields":{},"ops":{"list":{"points":[
	    {"method":"GET","path":"/planet","select":{}}]}}}}}`, up.ts.URL))
	up.respond = cutAfter("HTTP/1.1 200 OK\r\nContent-Length: 100\r\n\r\n", []byte(`{"partial":"seven`))

	payload, isErr := agentTool(t, ts, "station_call", map[string]any{
		"plugin": "voxgig-solardemo", "entity": "planet", "op": "list",
	})
	if !isErr {
		t.Fatalf("call succeeded with %v, want the body's failure", payload)
	}
	if code, _ := toolErrCode(t, payload); code != CodeUpstream {
		t.Errorf("code = %q, want %q", code, CodeUpstream)
	}
	if msg, _ := payload["error"].(map[string]any)["message"].(string); !strings.Contains(msg, "answered 200, and its body failed") {
		t.Errorf("message = %q, want the status and the body's failure", msg)
	}
	entries := srv.captures.Snapshot()
	if last := entries[len(entries)-1]; !strings.Contains(last.Reason, "upstream body failed") || last.ResBodyBytes != 17 {
		t.Errorf("capture reason %q with %d bytes, want the body's failure with 17", last.Reason, last.ResBodyBytes)
	}
}

// A whole . or .. in a path is a dot segment, which a server reads as
// another route, so a generated SDK refuses it, and so does the daemon.
func TestAPathParameterIsNoDotSegment(t *testing.T) {
	up, srv, tool := solardemoTool(t)
	load := func(id string) (string, bool) {
		return tool("station_call", fmt.Sprintf(`{"plugin":"voxgig-solardemo","entity":"planet","op":"load","query":{"id":%q}}`, id))
	}
	for _, id := range []string{"...", "..a", ".a", "a.."} {
		if text, isErr := load(id); isErr || up.last(t).Path != "/planet/"+id {
			t.Errorf("id %q went to %s (%s), want /planet/%s", id, up.last(t).Path, text, id)
		}
	}
	entries := srv.captures.Snapshot()
	seen, sent := entries[len(entries)-1].ID, up.count()
	for _, id := range []string{".", ".."} {
		want := fmt.Sprintf(`path parameter \"id\" cannot be \"%s\"`, id)
		if text, isErr := load(id); !isErr || !strings.Contains(text, want) || !strings.Contains(text, CodeForwardInvalid) {
			t.Errorf("station_call with the id %q: %s, want a refusal that says %s", id, text, want)
		}
		text, isErr := tool("station_replay", fmt.Sprintf(`{"id":%d,"set":{"params.id":%q}}`, seen, id))
		if !isErr || !strings.Contains(text, want) || !strings.Contains(text, CodeForwardInvalid) {
			t.Errorf("station_replay with the id %q: %s, want a refusal that says %s", id, text, want)
		}
	}
	if up.count() != sent {
		t.Error("a refused id was sent all the same")
	}
	if text, isErr := tool("station_replay", fmt.Sprintf(`{"id":%d,"set":{"params.id":"p.2"}}`, seen)); isErr || up.last(t).Path != "/planet/p.2" {
		t.Errorf("a replay with the id p.2 went to %s (%s)", up.last(t).Path, text)
	}
}
