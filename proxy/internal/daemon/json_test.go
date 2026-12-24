package daemon

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/voxgig/station/proxy/internal/jsjson"
)

// solardemoTool stands up an upstream and a daemon that knows it, and
// answers one tools/call with the arguments' JSON as it is written.
func solardemoTool(t *testing.T) (*upstream, *Server, func(tool string, args string) (string, bool)) {
	t.Helper()
	up := newUpstream(t)
	path := filepath.Join(t.TempDir(), "station.json")
	if err := os.WriteFile(path, []byte(`{"station":1,"profiles":{"default":{"sdk":{"voxgig-solardemo":
		{"capture":"full","agent":{"write":true},"policy":{"hosts":["127.0.0.1"]}}}}}}`), 0o600); err != nil {
		t.Fatal(err)
	}
	ts, srv := newTestProxyServer(t, func(c *Config) { c.StationConfigPath, c.AgentWrite = path, true })
	if resp := call(t, ts, http.MethodPost, "/v1/approve/voxgig-solardemo", "", nil, ""); resp.StatusCode != http.StatusOK {
		t.Fatalf("approve: %d", resp.StatusCode)
	}
	registerDescriptor(t, ts, "voxgig-solardemo", fullDescriptor(up.ts.URL))
	return up, srv, func(tool string, args string) (string, bool) {
		t.Helper()
		body := fmt.Sprintf(`{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":%q,"arguments":%s}}`, tool, args)
		m := decode(t, call(t, ts, http.MethodPost, "/v1/mcp", body, nil, ""))
		result, _ := m["result"].(map[string]any)
		content, _ := result["content"].([]any)
		if len(content) == 0 {
			t.Fatalf("%s: no content in %v", tool, m)
		}
		text, _ := content[0].(map[string]any)["text"].(string)
		isError, _ := result["isError"].(bool)
		return text, isError
	}
}

func TestStationCallWritesAQueryValueAsTheSDKDoes(t *testing.T) {
	up, _, tool := solardemoTool(t)
	load := func(query string) (string, bool) {
		return tool("station_call", `{"plugin":"voxgig-solardemo","entity":"planet","op":"load","query":`+query+`}`)
	}
	for given, want := range map[string]string{
		`7`: "7", `1234567`: "1234567", `4500000001`: "4500000001", `1.0`: "1",
		`0.00001`: "0.00001", `1e-7`: "1e-7", `1e21`: "1e+21", `-0`: "0", `1e400`: "Infinity",
		`true`: "true", `"a/b &c"`: "a/b &c",
	} {
		if text, isErr := load(`{"id":` + given + `,"min":` + given + `,"off":null}`); isErr {
			t.Errorf("%s: %s", given, text)
			continue
		}
		req := up.last(t)
		if req.Path != "/planet/"+want {
			t.Errorf("%s in the path went to %s, want /planet/%s", given, req.Path, want)
		}
		if query, _ := url.ParseQuery(req.Query); len(query) != 1 || query.Get("min") != want {
			t.Errorf("%s in the query went out as %q, want min=%s, and no value for a null", given, req.Query, want)
		}
	}
	sent := up.count()
	for query, want := range map[string]string{
		`{"id":null}`:              `needs path parameter \"id\"`,
		`{"id":[1]}`:               `query \"id\" must be a string, number or boolean`,
		`{"id":1,"tags":["a"]}`:    `query \"tags\" must be a string, number or boolean`,
		`{"id":1,"at":{"from":1}}`: `query \"at\" must be a string, number or boolean`,
	} {
		if text, isErr := load(query); !isErr || !strings.Contains(text, want) {
			t.Errorf("query %s: %s, want a refusal that says %s", query, text, want)
		}
	}
	if up.count() != sent {
		t.Error("a refused call was sent all the same")
	}
}

func TestStationCallSendsDataAsItWasGiven(t *testing.T) {
	up, _, tool := solardemoTool(t)
	text, isErr := tool("station_call", `{"plugin":"voxgig-solardemo","entity":"planet","op":"create",
		"data": { "name" : "<Mars> & co", "id": 12345678901234567890, "a": [1.0, -0, "\u00e9"] }}`)
	if isErr {
		t.Fatal(text)
	}
	want := `{"name":"<Mars> & co","id":12345678901234567890,"a":[1.0,-0,"\u00e9"]}`
	if got := up.last(t).Body; got != want {
		t.Errorf("the upstream got %s, want %s", got, want)
	}
	if text, isErr := tool("station_call", `{"plugin":"voxgig-solardemo","entity":"planet","op":"create","data":null,"Data":{"a":1}}`); isErr {
		t.Fatal(text)
	}
	if req := up.last(t); req.Body != "" || req.Headers.Get("Content-Type") != "" {
		t.Errorf("a null sent the body %q as %q, want none", req.Body, req.Headers.Get("Content-Type"))
	}
}

func TestTrafficFindsTheTextOfTheExchange(t *testing.T) {
	up, _, tool := solardemoTool(t)
	up.respond = func(w http.ResponseWriter, r *http.Request) {
		fmt.Fprint(w, `{"note":"x < y","path":"C:\\temp"}`)
	}
	if text, isErr := tool("station_call", `{"plugin":"voxgig-solardemo","entity":"planet","op":"list","query":{"a":1,"b":2}}`); isErr {
		t.Fatal(text)
	}
	for _, grep := range []string{`a=1&b=2`, `x < y`, `{"note":"x`, `C:\\temp`, `"status":200`, "planet?a=1"} {
		text, _ := tool("station_traffic", fmt.Sprintf(`{"grep":%q}`, grep))
		if !strings.Contains(text, `"reqMethod":"GET"`) {
			t.Errorf("grep %s finds nothing, though the exchange holds it: %s", grep, text)
		}
	}
	if text, _ := tool("station_traffic", `{"grep":"u0026"}`); strings.Contains(text, `"reqMethod"`) {
		t.Errorf("grep u0026 finds an escape nobody sent: %s", text)
	}
}

func TestAnAnswerIsWrittenAsStringifyWrites(t *testing.T) {
	up := newUpstream(t)
	ts := newTestProxy(t, nil)
	registerDescriptor(t, ts, "a<b>&c", fullDescriptor(up.ts.URL))
	for _, req := range [][3]string{
		{http.MethodGet, "/v1/status", ""},
		{http.MethodPost, "/v1/mcp", `{"jsonrpc":"2.0","id":"<1>","method":"tools/call","params":{"name":"station_integrations"}}`},
	} {
		raw, _ := io.ReadAll(call(t, ts, req[0], req[1], req[2], nil, "").Body)
		if text := string(raw); !strings.Contains(text, "a<b>&c") || strings.Contains(text, `\u00`) {
			t.Errorf("%s %s answered %s, want a<b>&c as it is", req[0], req[1], text)
		}
	}
}

func TestDescribeShowsWhatTheLibraryRegistered(t *testing.T) {
	ts := newTestProxy(t, nil)
	field := `{"max":1e400,"min":-0,"step":1.0,"about":"<a&b>"}`
	params := `[{"name":"id","reqd":true,"top":12345678901234567890}]`
	registerDescriptor(t, ts, "p", `{"slug":"p","entities":{"e":{"fields":{"n":`+field+`},"ops":{"load":{"points":[
		{"method":"GET","path":"/e/{id}","params":`+params+`,"select":{"exist":["id"]}}]}}}}}`)
	raw, _ := io.ReadAll(call(t, ts, http.MethodPost, "/v1/mcp", `{"jsonrpc":"2.0","id":1,"method":"tools/call",
		"params":{"name":"station_describe","arguments":{"plugin":"p","entity":"e"}}}`, nil, "").Body)
	for _, want := range []string{field, params, `"select":{"exist":["id"]}`} {
		if !strings.Contains(string(raw), jsjson.Escape(want)) {
			t.Errorf("describe answered %s, want %s in it as registered", raw, want)
		}
	}
}

func TestAToolAnswerHoldsNoSecretAsJSONWritesIt(t *testing.T) {
	_, srv, _ := solardemoTool(t)
	held := "k\"1\\2&<\n\u2028"
	srv.broker.held = []string{held, "42"}
	body, _ := json.Marshal(map[string]string{"error": "bad key " + held})
	content := srv.toolContent(map[string]any{
		"body": string(body), "id": 1420, "n": 1, "note": "sent " + held + " and " + encodeQueryValue(held),
	}, false)
	text, _ := content["content"].([]map[string]any)[0]["text"].(string)
	if want := `{"body":"{\"error\":\"bad key [redacted]\"}","id":"1[redacted]0","n":1,"note":"sent [redacted] and [redacted]"}`; text != want {
		t.Errorf("the answer reads %s, want %s", text, want)
	}
}

func TestACaptureHoldsNoSecretAsJSONWritesIt(t *testing.T) {
	up := newUpstream(t)
	up.respond = func(w http.ResponseWriter, r *http.Request) {
		_, _ = io.WriteString(w, `{"error":"bad key pa\/ss\u002Bw\u00261","token":"pa\/ss\u002Bw\u00261"}`)
	}
	ts, srv := newTestProxyServer(t, func(c *Config) {
		c.StationConfigPath = stationJSONFor(t, `"127.0.0.1"`, "library", "full")
	})
	session, _ := registerInstance(t, ts, "voxgig-solardemo", up.ts.URL)
	resp := forward(t, ts, session, map[string]string{"Station-Redact": "Authorization"},
		envelope(t, up.ts.URL+"/x", "GET", map[string]any{"Authorization": "Bearer pa/ss+w&1"}, ""))
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("forward status = %d", resp.StatusCode)
	}
	entries := srv.captures.Snapshot()
	last := entries[len(entries)-1]
	if want := `{"error":"bad key [redacted]","token":"[redacted]"}`; last.ResBody != want || last.Degraded {
		t.Errorf("the capture holds %s (degraded %v), want %s", last.ResBody, last.Degraded, want)
	}
}

func TestAWireMemberIsTakenByItsExactName(t *testing.T) {
	up := newUpstream(t)
	ts := newTestProxy(t, nil)
	if resp := call(t, ts, http.MethodPost, "/v1/register", `{"Descriptor":{"name":"a"},"instance":"a"}`, nil, ""); resp.StatusCode != http.StatusBadRequest {
		t.Errorf("a Descriptor registered with %d, want 400: descriptor is missing", resp.StatusCode)
	}
	session := registerDescriptor(t, ts, "a", fullDescriptor(up.ts.URL))
	resp := call(t, ts, http.MethodPost, "/v1/forward",
		fmt.Sprintf(`{"url":%q,"URL":"http://127.0.0.1:1/other","method":"GET"}`, up.ts.URL+"/one"),
		map[string]string{"Station-Session": session, "Station-Corr": "c1"}, "")
	if resp.StatusCode != http.StatusOK || up.last(t).Path != "/one" {
		t.Errorf("forward = %d to %s, want 200 to /one: url and URL are two names", resp.StatusCode, up.last(t).Path)
	}
	if auth := descriptorAuth([]byte(`{"auth":{"active":false,"name":"a"},"auth":{"active":true}}`)); auth == nil || !auth.Active || auth.Name != "" {
		t.Errorf("auth = %+v, want the last of the two alone", auth)
	}
	one := []byte(`{"slug":"one","Slug":"two","base":"one","Base":"two","plugin":"one","Plugin":"two","protocolVersion":"one","ProtocolVersion":"two"}`)
	for what, got := range map[string]any{
		"slug": pluginLabel(one), "base": descriptorBase(one), "plugin": eventPlugin(one),
		"protocolVersion": (&Server{}).mcpInitialize(one)["protocolVersion"],
	} {
		if got != "one" {
			t.Errorf("%s read as %v, want one", what, got)
		}
	}
	var spoken rpcResponse
	resp = call(t, ts, http.MethodPost, "/v1/mcp", `{"jsonrpc":"2.0","id":1,"ID":2,"method":"tools/call","Method":"none",
		"params":{"name":"station_status","Name":"none","arguments":{}}}`, nil, "")
	if err := json.NewDecoder(resp.Body).Decode(&spoken); err != nil || spoken.Error != nil || string(spoken.ID) != "1" {
		t.Errorf("tools/call answered id %s, error %+v (%v), want station_status's answer to 1", spoken.ID, spoken.Error, err)
	}
}

func TestADescriptorsEntitiesAreThoseItNames(t *testing.T) {
	ts := newTestProxy(t, nil)
	stray := strings.TrimSuffix(fullDescriptor("http://api.test"), "}") + `,"Entities":{"moon":{"ops":{"load":{"points":[{"method":"GET","path":"/planet/{moon}"}]}}}}}`
	registerDescriptor(t, ts, "stray", stray)
	raw, _ := io.ReadAll(call(t, ts, http.MethodPost, "/v1/mcp", `{"jsonrpc":"2.0","id":1,"method":"tools/call",
		"params":{"name":"station_describe","arguments":{"plugin":"stray"}}}`, nil, "").Body)
	if text := string(raw); !strings.Contains(text, "planet") || strings.Contains(text, "moon") {
		t.Errorf("describe answered %s, want planet alone", text)
	}
	replay := &replayRequest{capURL: "http://api.test/planet/p1"}
	seen := &CaptureEntry{Plugin: "stray"}
	if err := replay.apply([]byte(`{"set":{"params.moon":"m1"}}`), seen, []byte(stray), nil); err == nil {
		t.Error("a replay set a path parameter that no entity of the descriptor has")
	}
	if err := replay.apply([]byte(`{"set":{"params.id":"p2"},"Set":{"params.id":"p3"}}`), seen, []byte(stray), nil); err != nil || !strings.HasSuffix(replay.capURL, "/planet/p2") {
		t.Errorf("a replay went to %s (%v), want /planet/p2", replay.capURL, err)
	}
}

func TestItsFilesHoldTextAsItIs(t *testing.T) {
	up := newUpstream(t)
	dir := t.TempDir()
	config, state, file := filepath.Join(dir, "station.json"), filepath.Join(dir, "approvals.json"), filepath.Join(dir, "captures.db")
	if err := os.WriteFile(config, []byte(`{"station":1,"profiles":{"default":{"sdk":{"a<b>&c":
		{"capture":"full","policy":{"hosts":["127.0.0.1"]}}}}}}`), 0o600); err != nil {
		t.Fatal(err)
	}
	ts, srv := newTestProxyServer(t, func(c *Config) { c.StationConfigPath, c.StatePath, c.CaptureFile = config, state, file })
	if resp := call(t, ts, http.MethodPost, "/v1/approve/"+url.PathEscape("a<b>&c"), "", nil, ""); resp.StatusCode != http.StatusOK {
		t.Fatalf("approve: %d", resp.StatusCode)
	}
	session := registerDescriptor(t, ts, "a<b>&c", fullDescriptor(up.ts.URL))
	if resp := call(t, ts, http.MethodPost, "/v1/forward", fmt.Sprintf(`{"url":%q,"method":"GET"}`, up.ts.URL+"/planet?a=1&b=2"),
		map[string]string{"Station-Session": session, "Station-Corr": "c1"}, ""); resp.StatusCode != http.StatusOK {
		t.Fatalf("forward: %d", resp.StatusCode)
	}
	var entry string
	if err := srv.captures.file.conn.QueryRowContext(context.Background(), "SELECT entry FROM captures").Scan(&entry); err != nil {
		t.Fatal(err)
	}
	approvals, err := os.ReadFile(state)
	if err != nil {
		t.Fatal(err)
	}
	for text, want := range map[string]string{entry: "/planet?a=1&b=2", string(approvals): `"a<b>&c": {`} {
		if !strings.Contains(text, want) {
			t.Errorf("the file holds %s, want %s in it", text, want)
		}
	}
}

func TestConfigIsReadAsJSONParseReadsIt(t *testing.T) {
	path := filepath.Join(t.TempDir(), "station.json")
	load := func(profile string) (*stationConfig, error) {
		text := `{"station":1,"profiles":{"default":` + profile + `}}`
		if err := os.WriteFile(path, []byte(text), 0o600); err != nil {
			t.Fatal(err)
		}
		return loadStationConfig(path, "default")
	}
	cfg, err := load(`{"sdk":{"a":{"secret":"a.key","options":{"limit":1e400}}}}`)
	if err != nil {
		t.Fatalf("1e400 is infinity to JSON.parse, and to the library: %v", err)
	}
	if got := cfg.Sdk["a"].str("secret"); got != "a.key" {
		t.Errorf("secret = %q, want a.key", got)
	}
	for name, shown := range map[string]string{`"a\nb <é>"`: `"a\nb <é>"`, `1e21`: "1e+21", `[["a"]]`: `["a"]`} {
		_, err := load(`{"sdk":{"a":{"secret":` + name + `}}}`)
		if want := "rejected by sekreto: " + shown + " (station_secret_name)"; err == nil || !strings.Contains(err.Error(), want) {
			t.Errorf("secret name %s: %v, want it to say %s", name, err, want)
		}
	}
	if _, err := newBroker([]any{map[string]any{"Kind": "env"}}); err == nil {
		t.Error("a provider with a Kind and no kind was taken")
	}
}
