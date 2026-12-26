package daemon

import (
	"encoding/base64"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"reflect"
	"regexp"
	"strings"
	"testing"
)

// --- §6: replay of one capture -----------------------------------------

type replayRig struct {
	up      *upstream
	ts      *httptest.Server
	srv     *Server
	session string
	grant   string
}

// newReplayRig runs a daemon whose solardemo instance is approved, opted
// in to agent.write, and registered with the given descriptor.
func newReplayRig(t *testing.T, resolve string, capture string, policy string, descriptor func(base string) string) *replayRig {
	t.Helper()
	rig := &replayRig{up: newUpstream(t)}
	text := fmt.Sprintf(`{"station":1,"profiles":{"default":{
	  "secrets":{"providers":[{"kind":"memory","values":{"VOXGIG_SOLARDEMO_APIKEY":%q}}]},
	  "sdk":{"voxgig-solardemo":{"resolve":%q,"capture":%q,
	    "policy":{"hosts":["127.0.0.1"]%s},"agent":{"write":true}}}}}}`, testSecret, resolve, capture, policy)
	cfgPath := filepath.Join(t.TempDir(), "station.json")
	if err := os.WriteFile(cfgPath, []byte(text), 0o600); err != nil {
		t.Fatal(err)
	}
	rig.ts, rig.srv = newTestProxyServer(t, func(c *Config) {
		c.StationConfigPath = cfgPath
		c.AgentWrite = true
	})
	if resp := call(t, rig.ts, http.MethodPost, "/v1/approve/voxgig-solardemo", "", nil, ""); resp.StatusCode != http.StatusOK {
		t.Fatalf("approve: %d", resp.StatusCode)
	}
	body := fmt.Sprintf(`{"descriptor":%s,"process":{"pid":7,"lang":"go","app":"replay-test"},"instance":"voxgig-solardemo"}`,
		descriptor(rig.up.ts.URL))
	resp := call(t, rig.ts, http.MethodPost, "/v1/register", body, nil, "")
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("register: %d", resp.StatusCode)
	}
	m := decode(t, resp)
	rig.session, _ = m["session"].(string)
	binding, _ := m["binding"].(map[string]any)
	rig.grant, _ = binding["grant"].(string)
	return rig
}

func (rig *replayRig) forward(t *testing.T, hdr map[string]string, env string) *CaptureEntry {
	t.Helper()
	resp := forward(t, rig.ts, rig.session, hdr, env)
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("forward status = %d", resp.StatusCode)
	}
	return rig.last()
}

func (rig *replayRig) last() *CaptureEntry {
	entries := rig.srv.captures.Snapshot()
	return entries[len(entries)-1]
}

func (rig *replayRig) replay(t *testing.T, args map[string]any) (map[string]any, bool) {
	t.Helper()
	return agentTool(t, rig.ts, "station_replay", args)
}

func (rig *replayRig) refused(t *testing.T, args map[string]any, want string, says string) {
	t.Helper()
	sent := rig.up.count()
	payload, isErr := rig.replay(t, args)
	code, _ := toolErrCode(t, payload)
	if !isErr || code != want {
		t.Fatalf("isErr=%v code=%q, want %s: %v", isErr, code, want, payload)
	}
	if msg, _ := payload["error"].(map[string]any)["message"].(string); !strings.Contains(msg, says) {
		t.Errorf("message = %q, want it to say %q", msg, says)
	}
	if rig.up.count() != sent {
		t.Error("a refused replay reached the upstream")
	}
}

func queryAuthDescriptor(base string) string {
	return fmt.Sprintf(`{"station":1,"name":"Solardemo","slug":"voxgig-solardemo","base":%q,
	  "auth":{"active":true,"prefix":"","name":"api_key","in":"query"},
	  "entities":{"planet":{"ops":{"list":{"points":[{"method":"GET","path":"/planet"}]}}}}}`, base)
}

var uuidV4 = regexp.MustCompile(`^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$`)

func TestReplayReissuesTheCapture(t *testing.T) {
	rig := newReplayRig(t, "proxy", "full", "", fullDescriptor)
	rig.up.respond = func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("X-Echo", r.Header.Get("Authorization"))
		fmt.Fprintf(w, `{"seen":%q}`, r.Header.Get("Authorization"))
	}
	original := rig.forward(t, map[string]string{"Station-Grant": rig.grant},
		envelope(t, rig.up.ts.URL+"/planet/7?b=2&a=1", "GET", map[string]any{
			"Authorization": "Bearer [station:voxgig-solardemo]",
			"Accept":        "application/json",
			"X-Trace":       []any{"t1", "t2"},
		}, ""))
	if !original.Injected {
		t.Fatal("the capture does not record that the proxy placed the credential")
	}

	payload, isErr := rig.replay(t, map[string]any{"id": original.ID})
	if isErr {
		t.Fatalf("replay errored: %v", payload)
	}
	got := rig.up.last(t)
	if got.Method != "GET" || got.Path != "/planet/7" || got.Query != "b=2&a=1" {
		t.Errorf("upstream saw %s %s?%s", got.Method, got.Path, got.Query)
	}
	if auth := got.Headers.Get("Authorization"); auth != "Bearer "+testSecret {
		t.Errorf("upstream Authorization = %q, want the credential placed again", auth)
	}
	if trace := got.Headers.Values("X-Trace"); strings.Join(trace, ",") != "t1,t2" || got.Headers.Get("Accept") != "application/json" {
		t.Errorf("upstream headers = %v, want the captured ones", got.Headers)
	}

	replayed := rig.last()
	if payload["replayOf"] != float64(original.ID) || payload["capture"] != float64(replayed.ID) || replayed.ID == original.ID {
		t.Errorf("replayOf=%v capture=%v, want %d and the new capture %d", payload["replayOf"], payload["capture"], original.ID, replayed.ID)
	}
	if replayed.Corr != fmt.Sprintf("replay:%d", original.ID) || replayed.Session != "agent" || !replayed.Injected {
		t.Errorf("new capture corr=%q session=%q injected=%v", replayed.Corr, replayed.Session, replayed.Injected)
	}
	if h := replayed.ReqHeaders["Authorization"]; len(h) != 1 || h[0] != redactedMarker {
		t.Errorf("new capture Authorization = %v", h)
	}
	if replayed.Depth != "full" || replayed.Degraded || !replayed.Replayable {
		t.Errorf("new capture depth=%q degraded=%v replayable=%v (%s)", replayed.Depth, replayed.Degraded, replayed.Replayable, replayed.Reason)
	}
	if payload["status"] != float64(200) || !strings.HasPrefix(payload["credential"].(string), "sent") {
		t.Errorf("status=%v credential=%v", payload["status"], payload["credential"])
	}
	if payload["contentOrigin"] != "upstream-external" {
		t.Errorf("contentOrigin = %v", payload["contentOrigin"])
	}
	text, _ := json.Marshal(payload)
	if strings.Contains(string(text), testSecret) || strings.Contains(rig.srv.captures.DumpForScan(), testSecret) {
		t.Fatal("the credential reached the replay's result or the capture store")
	}

	again, isErr := rig.replay(t, map[string]any{"id": replayed.ID})
	if isErr || rig.up.last(t).Headers.Get("Authorization") != "Bearer "+testSecret {
		t.Errorf("a replay's own capture does not replay: %v", again)
	}
}

func TestReplayMintsOneTimeHeadersAndAppliesSet(t *testing.T) {
	rig := newReplayRig(t, "proxy", "full", "", fullDescriptor)
	original := rig.forward(t, map[string]string{
		"Station-Grant": rig.grant, "Station-Redact": "Idempotency-Key",
	}, envelope(t, rig.up.ts.URL+"/planet/7?b=2&a=1", "POST", map[string]any{
		"Authorization":   "Bearer [station:voxgig-solardemo]",
		"Content-Type":    "application/json",
		"Idempotency-Key": "first-key",
	}, `{"name":"pluto","mass":1.5e2,"moons":[{"n":1}],"note":"<a&b>"}`))
	if !original.Replayable || original.Degraded {
		t.Fatalf("capture replayable=%v degraded=%v (%s)", original.Replayable, original.Degraded, original.Reason)
	}

	t.Run("a mutating capture needs mutate", func(t *testing.T) {
		rig.refused(t, map[string]any{"id": original.ID}, CodeAgentAllow, "mutate:true")
	})

	t.Run("set changes what it names, and nothing else", func(t *testing.T) {
		rig.up.respond = func(w http.ResponseWriter, r *http.Request) {
			fmt.Fprintf(w, "stored under %s", r.Header.Get("Idempotency-Key"))
		}
		defer func() { rig.up.respond = nil }()
		payload, isErr := rig.replay(t, map[string]any{"id": original.ID, "mutate": true, "set": map[string]any{
			"query.a": "9", "query.c": 3, "params.id": "8 b", "body.name": "Mars",
			"body.moons.0.n": 2, "body.extra.deep": true,
		}})
		if isErr {
			t.Fatalf("replay errored: %v", payload)
		}
		got := rig.up.last(t)
		if got.Path != "/planet/8 b" || got.Query != "b=2&a=9&c=3" {
			t.Errorf("upstream saw %s?%s", got.Path, got.Query)
		}
		want := `{"name":"Mars","mass":1.5e2,"moons":[{"n":2}],"note":"<a&b>","extra":{"deep":true}}`
		if got.Body != want {
			t.Errorf("upstream body = %s\nwant %s", got.Body, want)
		}
		key := got.Headers.Get("Idempotency-Key")
		if !uuidV4.MatchString(key) {
			t.Errorf("Idempotency-Key = %q, want one minted afresh", key)
		}
		if minted, _ := payload["minted"].([]any); len(minted) != 1 || minted[0] != "Idempotency-Key" {
			t.Errorf("minted = %v", payload["minted"])
		}
		if dedup, _ := payload["dedup"].(string); !strings.Contains(dedup, fmt.Sprintf("not a retry of capture %d", original.ID)) {
			t.Errorf("dedup = %q", dedup)
		}
		set, _ := json.Marshal(payload["set"])
		if string(set) != `["body.extra.deep","body.moons.0.n","body.name","params.id","query.a","query.c"]` {
			t.Errorf("set = %s", set)
		}
		replayed := rig.last()
		if h := replayed.ReqHeaders["Idempotency-Key"]; len(h) != 1 || h[0] != redactedMarker || replayed.Degraded {
			t.Errorf("new capture Idempotency-Key = %v degraded=%v", h, replayed.Degraded)
		}
		if body, _ := payload["body"].(string); strings.Contains(rig.srv.captures.DumpForScan(), key) || strings.Contains(body, key) {
			t.Error("the minted key reached the capture store or the result")
		}
		if replayed.ReqBody != want || !strings.Contains(replayed.ReqURL, "/planet/8%20b?b=2&a=9&c=3") {
			t.Errorf("new capture %s %s", replayed.ReqURL, replayed.ReqBody)
		}
	})

	t.Run("each key is minted once per replay", func(t *testing.T) {
		if _, isErr := rig.replay(t, map[string]any{"id": original.ID, "mutate": true}); isErr {
			t.Fatal("replay errored")
		}
		first := rig.up.last(t).Headers.Get("Idempotency-Key")
		if _, isErr := rig.replay(t, map[string]any{"id": original.ID, "mutate": true}); isErr {
			t.Fatal("replay errored")
		}
		if second := rig.up.last(t).Headers.Get("Idempotency-Key"); second == first {
			t.Errorf("two replays sent one key, %q", first)
		}
	})

	for _, c := range []struct {
		name string
		set  map[string]any
		says string
	}{
		{"the method never changes", map[string]any{"method": "DELETE"}, "never change"},
		{"nor the host", map[string]any{"host.name": "elsewhere"}, "never do"},
		{"a path parameter the descriptor does not place", map[string]any{"params.nope": "1"}, `no point of the descriptor places a path parameter "nope"`},
		{"a field inside a string", map[string]any{"body.name.first": "M"}, "neither an object nor an array"},
		{"an index past the end", map[string]any{"body.moons.4": 1}, "not an index"},
		{"a query value that is an object", map[string]any{"query.a": map[string]any{}}, "string, number or boolean"},
	} {
		t.Run("set refuses "+c.name, func(t *testing.T) {
			rig.refused(t, map[string]any{"id": original.ID, "mutate": true, "set": c.set}, CodeForwardInvalid, c.says)
		})
	}
	t.Run("set refuses a body the capture never sent", func(t *testing.T) {
		read := rig.forward(t, map[string]string{"Station-Grant": rig.grant},
			envelope(t, rig.up.ts.URL+"/planet", "GET", nil, ""))
		rig.refused(t, map[string]any{"id": read.ID, "set": map[string]any{"body.x": 1}}, CodeForwardInvalid, "sent no request body")
	})
}

func TestReplayPlacesAQueryCredential(t *testing.T) {
	rig := newReplayRig(t, "proxy", "full", "", queryAuthDescriptor)
	original := rig.forward(t, map[string]string{"Station-Grant": rig.grant},
		envelope(t, rig.up.ts.URL+"/planet?api_key=%5Bstation%3Avoxgig-solardemo%5D&x=1", "GET", nil, ""))
	if strings.Contains(original.ReqURL, testSecret) || !strings.Contains(original.ReqURL, "api_key=%5Bstation") {
		t.Fatalf("captured URL = %q", original.ReqURL)
	}
	if payload, isErr := rig.replay(t, map[string]any{"id": original.ID}); isErr {
		t.Fatalf("replay errored: %v", payload)
	}
	if got := rig.up.last(t); got.Query != "api_key="+testSecret+"&x=1" {
		t.Errorf("upstream query = %q", got.Query)
	}
	rig.refused(t, map[string]any{"id": original.ID, "set": map[string]any{"query.api_key": "mine"}},
		CodeForwardInvalid, "only the credential path sets")

	t.Run("a placeholder the proxy did not fill is filled now", func(t *testing.T) {
		id := rig.srv.captures.Add(&CaptureEntry{Plugin: "voxgig-solardemo", ReqMethod: "GET", Depth: "full",
			ReqURL: rig.up.ts.URL + "/planet?api_key=%5Bstation%3Avoxgig-solardemo%5D", Replayable: true})
		if payload, isErr := rig.replay(t, map[string]any{"id": id}); isErr {
			t.Fatalf("replay errored: %v", payload)
		}
		if got := rig.up.last(t); got.Query != "api_key="+testSecret {
			t.Errorf("upstream query = %q", got.Query)
		}
	})
	t.Run("a key an older capture holds is not captured again", func(t *testing.T) {
		id := rig.srv.captures.Add(&CaptureEntry{Plugin: "voxgig-solardemo", ReqMethod: "GET", Depth: "full",
			ReqURL: rig.up.ts.URL + "/planet?api_key=kept-key-3&x=1", Replayable: true})
		if payload, isErr := rig.replay(t, map[string]any{"id": id}); isErr {
			t.Fatalf("replay errored: %v", payload)
		}
		if got := rig.last().ReqURL; !strings.HasSuffix(got, "/planet?api_key="+redactedMarker+"&x=1") {
			t.Errorf("captured URL = %q", got)
		}
	})
	t.Run("a placeholder the application filled is refused", func(t *testing.T) {
		r1 := newReplayRig(t, "library", "full", "", queryAuthDescriptor)
		original := r1.forward(t, map[string]string{"Station-Credential": "lib-key-1"},
			envelope(t, r1.up.ts.URL+"/planet?api_key=%5Bstation%3Avoxgig-solardemo%5D", "GET", nil, ""))
		if got := r1.up.last(t); got.Query != "api_key=lib-key-1" {
			t.Fatalf("forward sent query %q", got.Query)
		}
		r1.refused(t, map[string]any{"id": original.ID}, CodeReplayLossy, "the application resolves it (R1)")
	})
}

func TestReplayRefusesAnAmbiguousPathParameter(t *testing.T) {
	rig := newReplayRig(t, "proxy", "full", "", func(base string) string {
		return fmt.Sprintf(`{"station":1,"name":"Solardemo","slug":"voxgig-solardemo","base":%q,
		  "auth":{"active":true,"prefix":"Bearer"},
		  "entities":{"planet":{"ops":{"load":{"points":[{"method":"GET","path":"/{kind}/{id}"}]},
		                             "view":{"points":[{"method":"GET","path":"/{id}/{view}"}]}}}}}`, base)
	})
	original := rig.forward(t, map[string]string{"Station-Grant": rig.grant},
		envelope(t, rig.up.ts.URL+"/planet/7", "GET", nil, ""))
	rig.refused(t, map[string]any{"id": original.ID, "set": map[string]any{"params.id": "8"}},
		CodeForwardInvalid, "matches more than one point")
	if _, isErr := rig.replay(t, map[string]any{"id": original.ID, "set": map[string]any{"params.kind": "moon"}}); isErr {
		t.Fatal("a parameter one point places was refused")
	}
	if got := rig.up.last(t); got.Path != "/moon/7" {
		t.Errorf("upstream path = %q", got.Path)
	}
}

func TestReplayAtDepthMeta(t *testing.T) {
	rig := newReplayRig(t, "proxy", "meta", "", fullDescriptor)
	original := rig.forward(t, map[string]string{"Station-Grant": rig.grant},
		envelope(t, rig.up.ts.URL+"/planet", "GET", map[string]any{
			"Authorization": "Bearer [station:voxgig-solardemo]", "X-Trace": "t1",
		}, ""))
	payload, isErr := rig.replay(t, map[string]any{"id": original.ID})
	if isErr {
		t.Fatalf("replay errored: %v", payload)
	}
	got := rig.up.last(t)
	if got.Headers.Get("Authorization") != "Bearer "+testSecret || got.Headers.Get("X-Trace") != "" {
		t.Errorf("upstream headers = %v, want the credential and nothing the capture did not keep", got.Headers)
	}
	if notes, _ := json.Marshal(payload["notes"]); !strings.Contains(string(notes), "depth meta keeps no request headers") {
		t.Errorf("notes = %s", notes)
	}
	if !reflect.DeepEqual(original.CredentialHeaders, []string{"Authorization"}) || original.ReqHeaders != nil {
		t.Errorf("capture kept headers %v, credential headers %v; want none, and Authorization named",
			original.ReqHeaders, original.CredentialHeaders)
	}

	t.Run("an account id stays in the path, where the key beside it is Basic", func(t *testing.T) {
		const account = "AC0f1e2d3c4b5a69"
		original := rig.forward(t, map[string]string{"Station-Redact": "Authorization"},
			envelope(t, rig.up.ts.URL+"/planet/"+account, "GET", map[string]any{
				"Authorization": "Basic " + base64.StdEncoding.EncodeToString([]byte(account+":0f1e2d3c4b5a6978")),
			}, ""))
		if payload, isErr := rig.replay(t, map[string]any{"id": original.ID}); isErr {
			t.Fatalf("replay errored: %v", payload)
		}
		if got := rig.up.last(t); got.Path != "/planet/"+account || got.Headers.Get("Authorization") != "Bearer "+testSecret {
			t.Errorf("upstream got %s with %v", got.Path, got.Headers)
		}
	})
	t.Run("a credential the application resolved is refused, as at depth full", func(t *testing.T) {
		rig := newReplayRig(t, "library", "meta", "", fullDescriptor)
		original := rig.forward(t, map[string]string{"Station-Redact": "Authorization"},
			envelope(t, rig.up.ts.URL+"/planet", "GET", map[string]any{"Authorization": "Bearer lib-secret"}, ""))
		if !original.Replayable || original.Injected {
			t.Fatalf("capture replayable=%v injected=%v", original.Replayable, original.Injected)
		}
		rig.refused(t, map[string]any{"id": original.ID}, CodeReplayLossy, "the application resolves it (R1)")
	})

	t.Run("a credential header that is not the credential's place is refused", func(t *testing.T) {
		original := rig.forward(t, map[string]string{"Station-Grant": rig.grant, "Station-Redact": "X-Session"},
			envelope(t, rig.up.ts.URL+"/planet", "GET", map[string]any{
				"Authorization": "Bearer [station:voxgig-solardemo]", "Cookie": "sid=1", "X-Session": "s-2",
				"X-Key": "[station:voxgig-solardemo]",
			}, ""))
		if !reflect.DeepEqual(original.CredentialHeaders, []string{"Authorization", "Cookie", "X-Key", "X-Session"}) {
			t.Fatalf("credential headers = %v", original.CredentialHeaders)
		}
		rig.refused(t, map[string]any{"id": original.ID}, CodeReplayLossy,
			"its Cookie header carried a credential, which a capture at depth meta does not keep")
	})

	t.Run("a one-time header names no credential", func(t *testing.T) {
		original := rig.forward(t, nil, envelope(t, rig.up.ts.URL+"/planet", "GET",
			map[string]any{"Idempotency-Key": "k-1", "Accept": "application/json"}, ""))
		if len(original.CredentialHeaders) != 0 {
			t.Errorf("credential headers = %v, want none", original.CredentialHeaders)
		}
	})
}

func TestReplayRefusesWhatItCannotRebuild(t *testing.T) {
	t.Run("a credential the application resolved", func(t *testing.T) {
		rig := newReplayRig(t, "library", "full", "", fullDescriptor)
		original := rig.forward(t, map[string]string{"Station-Redact": "Authorization"},
			envelope(t, rig.up.ts.URL+"/planet", "GET", map[string]any{"Authorization": "Bearer lib-secret"}, ""))
		if !original.Replayable {
			t.Fatalf("capture not replayable: %s", original.Reason)
		}
		rig.refused(t, map[string]any{"id": original.ID}, CodeReplayLossy, "the application resolves it (R1)")
	})

	rig := newReplayRig(t, "proxy", "full", "", fullDescriptor)
	t.Run("a redacted header that is not the credential's place", func(t *testing.T) {
		original := rig.forward(t, map[string]string{"Station-Grant": rig.grant, "Station-Redact": "X-Session"},
			envelope(t, rig.up.ts.URL+"/planet", "GET", map[string]any{
				"Authorization": "Bearer [station:voxgig-solardemo]", "X-Session": "s-1",
			}, ""))
		rig.refused(t, map[string]any{"id": original.ID}, CodeReplayLossy, "X-Session header was redacted")
	})
	t.Run("a cookie header, which holds more than the credential", func(t *testing.T) {
		original := rig.forward(t, map[string]string{"Station-Grant": rig.grant},
			envelope(t, rig.up.ts.URL+"/planet", "GET", map[string]any{
				"Authorization": "Bearer [station:voxgig-solardemo]", "Cookie": "pref=dark",
			}, ""))
		rig.refused(t, map[string]any{"id": original.ID}, CodeReplayLossy, "Cookie header was redacted")
	})
	t.Run("a redacted URL", func(t *testing.T) {
		id := rig.srv.captures.Add(&CaptureEntry{Plugin: "voxgig-solardemo", ReqMethod: "GET", Depth: "full",
			ReqURL: rig.up.ts.URL + "/planet?k=" + redactedMarker, Replayable: true})
		rig.refused(t, map[string]any{"id": id}, CodeReplayLossy, "URL was redacted")
	})
	t.Run("a lossy capture", func(t *testing.T) {
		id := rig.srv.captures.Add(&CaptureEntry{Plugin: "voxgig-solardemo", ReqMethod: "GET", Depth: "full",
			ReqURL: rig.up.ts.URL + "/planet", Reason: "request body truncated at capture"})
		rig.refused(t, map[string]any{"id": id}, CodeReplayLossy, "request body truncated")
	})
	t.Run("a host the policy does not allow", func(t *testing.T) {
		id := rig.srv.captures.Add(&CaptureEntry{Plugin: "voxgig-solardemo", ReqMethod: "GET", Depth: "full",
			ReqURL: "http://203.0.113.9/planet", Replayable: true})
		rig.refused(t, map[string]any{"id": id}, CodeHostAllow, "denied by the hosts policy")
	})
	t.Run("a Host header that re-aims the request", func(t *testing.T) {
		id := rig.srv.captures.Add(&CaptureEntry{Plugin: "voxgig-solardemo", ReqMethod: "GET", Depth: "full",
			ReqURL: rig.up.ts.URL + "/planet", ReqHeaders: map[string][]string{"Host": {"elsewhere.example"}}, Replayable: true})
		rig.refused(t, map[string]any{"id": id}, CodeHostAllow, "does not match the target authority")
	})
	t.Run("an instance no longer registered", func(t *testing.T) {
		id := rig.srv.captures.Add(&CaptureEntry{Plugin: "voxgig-other", ReqMethod: "GET", Depth: "full",
			ReqURL: rig.up.ts.URL + "/planet", Injected: true, Replayable: true})
		rig.refused(t, map[string]any{"id": id}, CodeReplayLossy, "no live registration")
	})

	t.Run("an upstream that never answers is reported and captured", func(t *testing.T) {
		dead := httptest.NewServer(http.NotFoundHandler())
		deadURL := dead.URL
		dead.Close()
		id := rig.srv.captures.Add(&CaptureEntry{Plugin: "voxgig-solardemo", ReqMethod: "GET", Depth: "full",
			ReqURL: deadURL + "/planet", Replayable: true})
		payload, isErr := rig.replay(t, map[string]any{"id": id})
		if code, _ := toolErrCode(t, payload); !isErr || code != CodeUpstream {
			t.Fatalf("isErr=%v code=%q", isErr, code)
		}
		if last := rig.last(); last.Corr != fmt.Sprintf("replay:%d", id) || last.Status != 0 || last.Replayable {
			t.Errorf("failed replay captured as corr=%q status=%d replayable=%v", last.Corr, last.Status, last.Replayable)
		}
	})
}

// A body that fails can quote what the upstream echoed; the replay's error
// holds no minted key, as its capture holds none.
func TestReplayScrubsABodyFailure(t *testing.T) {
	rig := newReplayRig(t, "proxy", "full", "", fullDescriptor)
	original := rig.forward(t, map[string]string{"Station-Grant": rig.grant, "Station-Redact": "Idempotency-Key"},
		envelope(t, rig.up.ts.URL+"/planet", "POST", map[string]any{
			"Authorization": "Bearer [station:voxgig-solardemo]", "Idempotency-Key": "first-key",
		}, `{"name":"pluto"}`))
	var minted string
	rig.up.respond = func(w http.ResponseWriter, r *http.Request) {
		minted = r.Header.Get("Idempotency-Key")
		cutAfter("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n",
			[]byte("0\r\n"+minted+"\r\n\r\n"))(w, r)
	}
	payload, isErr := rig.replay(t, map[string]any{"id": original.ID, "mutate": true})
	if !isErr {
		t.Fatalf("replay = %v, want the body's failure", payload)
	}
	msg, _ := payload["error"].(map[string]any)["message"].(string)
	if minted == "" || !strings.Contains(msg, "its body failed") || !strings.Contains(msg, redactedMarker) {
		t.Fatalf("message = %q, want the body's failure with the echo redacted", msg)
	}
	if strings.Contains(msg, minted) {
		t.Errorf("the minted key reached the replay's error: %q", msg)
	}
	if last := rig.last(); strings.Contains(last.Reason, minted) {
		t.Errorf("the minted key reached the capture: %q", last.Reason)
	}
}

func TestReplayInModeBlock(t *testing.T) {
	rig := newReplayRig(t, "proxy", "full", `,"mode":"block"`, fullDescriptor)
	id := rig.srv.captures.Add(&CaptureEntry{Plugin: "voxgig-solardemo", ReqMethod: "GET", Depth: "full",
		ReqURL: rig.up.ts.URL + "/planet", Replayable: true})
	rig.refused(t, map[string]any{"id": id}, CodeBlocked, "kill switch")
}
