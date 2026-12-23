package daemon

import (
	"encoding/base64"
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"
)

// kindStation writes a proxy-side profile for voxgig-solardemo, resolved
// by the proxy, with the given providers and extra instance keys.
func kindStation(t *testing.T, providers string, extra string) string {
	t.Helper()
	text := fmt.Sprintf(`{"station":1,"profiles":{"default":{
	  "secrets":{"providers":%s},
	  "sdk":{"voxgig-solardemo":{"resolve":"proxy","capture":"full",
	    "policy":{"hosts":["127.0.0.1"]}%s}}}}}`, providers, extra)
	path := filepath.Join(t.TempDir(), "station.json")
	if err := os.WriteFile(path, []byte(text), 0o600); err != nil {
		t.Fatal(err)
	}
	return path
}

func memoryStore(values map[string]string) string {
	pairs := []string{}
	for k, v := range values {
		pairs = append(pairs, fmt.Sprintf("%q:%q", k, v))
	}
	return `[{"kind":"memory","values":{` + strings.Join(pairs, ",") + `}}]`
}

func kindDescriptor(base string, auth string) string {
	return fmt.Sprintf(`{"station":1,"name":"Solardemo","slug":"voxgig-solardemo","base":%q,"auth":%s,
	  "entities":{"planet":{"fields":{},"ops":{"list":{"points":[{"method":"GET","path":"/planet"}]}}}}}`,
		base, auth)
}

// registerFor registers the descriptor and returns the session and the
// grant its binding carries, "" while the instance is pending.
func registerFor(t *testing.T, ts *httptest.Server, descriptor string) (string, string) {
	t.Helper()
	body := fmt.Sprintf(`{"descriptor":%s,"process":{"pid":7,"lang":"go","app":"kind-test"},"instance":"voxgig-solardemo"}`,
		descriptor)
	resp := call(t, ts, http.MethodPost, "/v1/register", body, nil, "")
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("register: %d", resp.StatusCode)
	}
	m := decode(t, resp)
	session, _ := m["session"].(string)
	binding, _ := m["binding"].(map[string]any)
	grant, _ := binding["grant"].(string)
	return session, grant
}

func approveNow(t *testing.T, ts *httptest.Server) map[string]any {
	t.Helper()
	resp := call(t, ts, http.MethodPost, "/v1/approve/voxgig-solardemo", "", nil, "")
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("approve: %d", resp.StatusCode)
	}
	approval, _ := decode(t, resp)["approval"].(map[string]any)
	return approval
}

func sentAuthorization(t *testing.T, ts *httptest.Server, up *upstream, session string, grant string, headers map[string]any) string {
	t.Helper()
	resp := forward(t, ts, session, map[string]string{"Station-Grant": grant},
		envelope(t, up.ts.URL+"/planet", "GET", headers, ""))
	if got := resp.Header.Get("Station-Status"); got != "200" {
		t.Fatalf("forward: status %d, Station-Status %q", resp.StatusCode, got)
	}
	return up.last(t).Headers.Get("Authorization")
}

const basicAuth = `{"active":true,"prefix":"Basic","kind":"basic","credential":[
  {"option":"apikey","secretname":"voxgig_solardemo.apikey"},
  {"option":"secret","secretname":"voxgig_solardemo.secret"}]}`

func composite(first, second string) string {
	return "Basic " + base64.StdEncoding.EncodeToString([]byte(first+":"+second))
}

// Under R2 a Basic instance's swap value is the Base64 of both its
// credentials, as the library places it (§5.3), wherever the proxy
// places it: the client's placeholder, the fallback fill and station_call.
func TestBasicUnderR2IsOneComposite(t *testing.T) {
	up := newUpstream(t)
	ts, srv := newTestProxyServer(t, func(c *Config) {
		c.StationConfigPath = kindStation(t, memoryStore(map[string]string{
			"VOXGIG_SOLARDEMO_APIKEY": "lob-user", "VOXGIG_SOLARDEMO_SECRET": "lob-pass"}), "")
	})
	registerFor(t, ts, kindDescriptor(up.ts.URL, basicAuth))
	approval := approveNow(t, ts)
	if approval["kind"] != "basic" ||
		!reflect.DeepEqual(approval["secrets"], []any{"voxgig_solardemo.apikey", "voxgig_solardemo.secret"}) {
		t.Fatalf("approval = %v, want kind basic and both names", approval)
	}
	session, grant := registerFor(t, ts, kindDescriptor(up.ts.URL, basicAuth))
	want := composite("lob-user", "lob-pass")

	if got := sentAuthorization(t, ts, up, session, grant,
		map[string]any{"Authorization": "Basic [station:voxgig-solardemo]"}); got != want {
		t.Errorf("swapped Authorization = %q, want %q", got, want)
	}
	if got := sentAuthorization(t, ts, up, session, grant, nil); got != want {
		t.Errorf("filled Authorization = %q, want %q", got, want)
	}
	if payload, isErr := agentTool(t, ts, "station_call", map[string]any{
		"plugin": "voxgig-solardemo", "entity": "planet", "op": "list"}); isErr {
		t.Fatalf("station_call: %v", payload)
	}
	if got := up.last(t).Headers.Get("Authorization"); got != want {
		t.Errorf("station_call Authorization = %q, want %q", got, want)
	}

	dump := srv.captures.DumpForScan()
	for _, held := range []string{"lob-user", "lob-pass", strings.TrimPrefix(want, "Basic ")} {
		if strings.Contains(dump, held) {
			t.Errorf("the capture store holds %q", held)
		}
	}
}

// A second credential no store has reads as empty; a store that cannot
// answer for it still fails the request (§5.2).
func TestBasicSecondCredential(t *testing.T) {
	t.Run("no store has it", func(t *testing.T) {
		up := newUpstream(t)
		ts := newTestProxy(t, func(c *Config) {
			c.StationConfigPath = kindStation(t, memoryStore(map[string]string{
				"VOXGIG_SOLARDEMO_APIKEY": "lob-user"}), "")
		})
		registerFor(t, ts, kindDescriptor(up.ts.URL, basicAuth))
		approveNow(t, ts)
		session, grant := registerFor(t, ts, kindDescriptor(up.ts.URL, basicAuth))
		if got := sentAuthorization(t, ts, up, session, grant, nil); got != composite("lob-user", "") {
			t.Errorf("Authorization = %q, want the first and an empty second", got)
		}
	})

	t.Run("a store cannot answer", func(t *testing.T) {
		up := newUpstream(t)
		dir := t.TempDir()
		if err := os.Mkdir(filepath.Join(dir, "VOXGIG_SOLARDEMO_SECRET"), 0o700); err != nil {
			t.Fatal(err)
		}
		providers := fmt.Sprintf(`[{"kind":"memory","values":{"VOXGIG_SOLARDEMO_APIKEY":"lob-user"}},
		  {"kind":"file","dir":%q}]`, dir)
		ts := newTestProxy(t, func(c *Config) { c.StationConfigPath = kindStation(t, providers, "") })
		registerFor(t, ts, kindDescriptor(up.ts.URL, basicAuth))
		approveNow(t, ts)
		session, grant := registerFor(t, ts, kindDescriptor(up.ts.URL, basicAuth))
		resp := forward(t, ts, session, map[string]string{"Station-Grant": grant},
			envelope(t, up.ts.URL+"/planet", "GET", nil, ""))
		if resp.StatusCode != http.StatusBadGateway {
			t.Fatalf("status = %d, want 502", resp.StatusCode)
		}
		if got := errCode(t, resp); got != CodeSecretError {
			t.Errorf("code = %q, want %q", got, CodeSecretError)
		}
		if up.count() != 0 {
			t.Error("the request went without its credential")
		}
	})
}

// The kind is the approval's: a registration made after it, claiming
// Basic, does not make the proxy resolve a second secret (§8.3).
func TestKindIsTheApprovals(t *testing.T) {
	values := memoryStore(map[string]string{
		"VOXGIG_SOLARDEMO_APIKEY": "lob-user", "VOXGIG_SOLARDEMO_SECRET": "lob-pass"})
	placeholder := map[string]any{"Authorization": "Basic [station:voxgig-solardemo]"}

	t.Run("approved before any registration", func(t *testing.T) {
		up := newUpstream(t)
		ts := newTestProxy(t, func(c *Config) { c.StationConfigPath = kindStation(t, values, "") })
		if approval := approveNow(t, ts); approval["kind"] != nil {
			t.Fatalf("approval kind = %v, want none recorded", approval["kind"])
		}
		session, grant := registerFor(t, ts, kindDescriptor(up.ts.URL, basicAuth))
		if got := sentAuthorization(t, ts, up, session, grant, placeholder); got != "Basic lob-user" {
			t.Errorf("Authorization = %q, want the first credential alone", got)
		}
	})

	t.Run("approved as bearer", func(t *testing.T) {
		up := newUpstream(t)
		ts := newTestProxy(t, func(c *Config) { c.StationConfigPath = kindStation(t, values, "") })
		registerFor(t, ts, kindDescriptor(up.ts.URL, `{"active":true,"prefix":"Bearer","kind":"bearer"}`))
		if approval := approveNow(t, ts); approval["kind"] != "bearer" {
			t.Fatalf("approval kind = %v, want bearer", approval["kind"])
		}
		session, grant := registerFor(t, ts, kindDescriptor(up.ts.URL, basicAuth))
		if got := sentAuthorization(t, ts, up, session, grant, placeholder); got != "Basic lob-user" {
			t.Errorf("Authorization = %q, want the first credential alone", got)
		}
	})
}

const hmacAuth = `{"active":true,"prefix":"Bearer","kind":"hmac","credential":[
  {"option":"key.id","secretname":"voxgig_solardemo.apikey"},
  {"option":"key.secret","secretname":"voxgig_solardemo.secret"}]}`

// An hmac instance is not station's: its rung is none, and the proxy
// swaps, fills and places nothing for it (§5.3), by its approval or by
// its descriptor alone.
func TestHmacPlacesNothing(t *testing.T) {
	values := memoryStore(map[string]string{"VOXGIG_SOLARDEMO_APIKEY": testSecret})
	placeholder := map[string]any{"Authorization": "Bearer [station:voxgig-solardemo]"}

	t.Run("approved as hmac", func(t *testing.T) {
		up := newUpstream(t)
		ts := newTestProxy(t, func(c *Config) { c.StationConfigPath = kindStation(t, values, "") })
		registerFor(t, ts, kindDescriptor(up.ts.URL, hmacAuth))
		if approval := approveNow(t, ts); approval["kind"] != "hmac" {
			t.Fatalf("approval kind = %v, want hmac", approval["kind"])
		}
		session, grant := registerFor(t, ts, kindDescriptor(up.ts.URL, hmacAuth))

		if got := sentAuthorization(t, ts, up, session, grant, placeholder); got != "Bearer [station:voxgig-solardemo]" {
			t.Errorf("Authorization = %q, want the request as the client sent it", got)
		}
		if got := sentAuthorization(t, ts, up, session, grant, nil); got != "" {
			t.Errorf("Authorization = %q, want none filled", got)
		}
		payload, isErr := agentTool(t, ts, "station_call", map[string]any{
			"plugin": "voxgig-solardemo", "entity": "planet", "op": "list"})
		if isErr {
			t.Fatalf("station_call: %v", payload)
		}
		if got := up.last(t).Headers.Get("Authorization"); got != "" {
			t.Errorf("station_call Authorization = %q, want none", got)
		}
		if got, _ := payload["credential"].(string); !strings.Contains(got, "hmac") {
			t.Errorf("credential = %q, want it to say the SDK signs", got)
		}

		status := decode(t, call(t, ts, http.MethodGet, "/v1/status", "", nil, ""))
		for _, item := range status["plugins"].([]any) {
			if pv := item.(map[string]any); pv["plugin"] == "voxgig-solardemo" && pv["rung"] != "none" {
				t.Errorf("rung = %v, want none", pv["rung"])
			}
		}
		if got, _ := status["secretResolution"].(map[string]any)["voxgig-solardemo"].(string); !strings.Contains(got, "hmac") {
			t.Errorf("resolution = %q, want it to say hmac", got)
		}
	})

	t.Run("a registration naming hmac narrows", func(t *testing.T) {
		up := newUpstream(t)
		ts := newTestProxy(t, func(c *Config) { c.StationConfigPath = kindStation(t, values, "") })
		approveNow(t, ts)
		session, grant := registerFor(t, ts, kindDescriptor(up.ts.URL, hmacAuth))
		if got := sentAuthorization(t, ts, up, session, grant, placeholder); got != "Bearer [station:voxgig-solardemo]" {
			t.Errorf("Authorization = %q, want the request as the client sent it", got)
		}
	})
}

// A profile may name both positions as a list (§5.1); the approval holds
// both, and a later change to either re-enters pending. A refusal reads as
// the library's, by position.
func TestSecretNamedByPosition(t *testing.T) {
	values := memoryStore(map[string]string{"LOB_USER": "u1", "LOB_PASS": "p1"})
	up := newUpstream(t)
	state := filepath.Join(t.TempDir(), "approvals.json")
	ts := newTestProxy(t, func(c *Config) {
		c.StationConfigPath = kindStation(t, values, `,"secret":["lob.user","lob.pass"]`)
		c.StatePath = state
	})
	registerFor(t, ts, kindDescriptor(up.ts.URL, basicAuth))
	approval := approveNow(t, ts)
	if approval["secret"] != "lob.user" || !reflect.DeepEqual(approval["secrets"], []any{"lob.user", "lob.pass"}) {
		t.Fatalf("approval = %v, want both names by position", approval)
	}
	session, grant := registerFor(t, ts, kindDescriptor(up.ts.URL, basicAuth))
	if got := sentAuthorization(t, ts, up, session, grant, nil); got != composite("u1", "p1") {
		t.Errorf("Authorization = %q, want the two named credentials", got)
	}

	moved := newTestProxy(t, func(c *Config) {
		c.StationConfigPath = kindStation(t, values, `,"secret":["lob.user","lob.other"]`)
		c.StatePath = state
	})
	policy := decode(t, call(t, moved, http.MethodGet, "/v1/policy/voxgig-solardemo", "", nil, ""))
	if policy["state"] != StatePending {
		t.Errorf("state = %v once the second name moved, want pending", policy["state"])
	}

	one := newTestProxy(t, func(c *Config) {
		c.StationConfigPath = kindStation(t, values, `,"secret":["lob.user"]`)
	})
	registerFor(t, one, kindDescriptor(up.ts.URL, basicAuth))
	if approval := approveNow(t, one); !reflect.DeepEqual(approval["secrets"], []any{"lob.user", "voxgig_solardemo.secret"}) {
		t.Errorf("secrets = %v, want the second derived", approval["secrets"])
	}

	none := newTestProxy(t, func(c *Config) {
		c.StationConfigPath = kindStation(t, values, `,"secret":[]`)
	})
	registerFor(t, none, kindDescriptor(up.ts.URL, basicAuth))
	if approval := approveNow(t, none); !reflect.DeepEqual(approval["secrets"],
		[]any{"voxgig_solardemo.apikey", "voxgig_solardemo.secret"}) {
		t.Errorf("secrets = %v, want both derived from an empty list", approval["secrets"])
	}

	for bad, want := range map[string]string{
		`["a.b","c.d","e.f"]`: `secret lists 3 secret names, but an instance has at most two credentials (station_config_invalid)`,
		`["a.b","Not Valid"]`: `second secret name rejected by sekreto: "Not Valid" (station_secret_name)`,
		`["a.b",3]`:           `second secret name rejected by sekreto: 3 (station_secret_name)`,
		`["","c.d"]`:          `first secret name rejected by sekreto: "" (station_secret_name)`,
		`""`:                  `sdk "voxgig-solardemo": secret name rejected by sekreto: "" (station_secret_name)`,
		`{}`:                  `secret name rejected by sekreto: {} (station_secret_name)`,
	} {
		srv, err := NewServer(Config{StationConfigPath: kindStation(t, values, `,"secret":`+bad)}, testToken)
		if err == nil {
			srv.Close()
		}
		if err == nil || !strings.HasSuffix(err.Error(), want) {
			t.Errorf("secret %s: err = %v, want it to end %q", bad, err, want)
		}
	}
}
