package daemon

import (
	"fmt"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// allowStation writes a proxy-side profile for voxgig-solardemo with the
// fragment beside its hosts; providers, when not "", replaces the memory store.
func allowStation(t *testing.T, policy string, providers string) string {
	t.Helper()
	if providers == "" {
		providers = fmt.Sprintf(`[{"kind":"memory","values":{"VOXGIG_SOLARDEMO_APIKEY":%q}}]`, testSecret)
	}
	text := fmt.Sprintf(`{"station":1,"profiles":{"default":{
	  "secrets":{"providers":%s},
	  "sdk":{"voxgig-solardemo":{"resolve":"proxy","capture":"full",
	    "policy":{"hosts":["127.0.0.1"]%s},"agent":{"write":true}}}}}}`, providers, policy)
	path := filepath.Join(t.TempDir(), "station.json")
	if err := os.WriteFile(path, []byte(text), 0o600); err != nil {
		t.Fatal(err)
	}
	return path
}

// unreadableStore is a provider chain whose one store cannot answer for
// voxgig-solardemo's key: a directory stands where its file should be.
func unreadableStore(t *testing.T) string {
	t.Helper()
	dir := t.TempDir()
	if err := os.Mkdir(filepath.Join(dir, "VOXGIG_SOLARDEMO_APIKEY"), 0o700); err != nil {
		t.Fatal(err)
	}
	return fmt.Sprintf(`[{"kind":"file","dir":%q}]`, dir)
}

func refusedWith(t *testing.T, resp *http.Response, code string, says string) {
	t.Helper()
	if resp.StatusCode != http.StatusForbidden {
		t.Fatalf("status = %d, want 403", resp.StatusCode)
	}
	m := decode(t, resp)
	e, _ := m["error"].(map[string]any)
	if e["code"] != code {
		t.Fatalf("code = %v, want %s: %v", e["code"], code, m)
	}
	if msg, _ := e["message"].(string); !strings.Contains(msg, says) {
		t.Errorf("message = %q, want it to say %q", msg, says)
	}
}

// §16 at the data plane: the proxy-side profile's allow.method refuses a
// forward, approved or not, before any credential is resolved and before
// the kill switch, in the library's order. The envelope names no
// operation, so allow.op does not reach it.
func TestForwardHoldsTheMethodToTheAllowlist(t *testing.T) {
	t.Run("refused and admitted", func(t *testing.T) {
		up := newUpstream(t)
		ts := newTestProxy(t, func(c *Config) {
			c.StationConfigPath = allowStation(t, `,"allow":{"method":["get"]}`, "")
		})
		if resp := call(t, ts, http.MethodPost, "/v1/approve/voxgig-solardemo", "", nil, ""); resp.StatusCode != http.StatusOK {
			t.Fatalf("approve: %d", resp.StatusCode)
		}
		session, binding := registerInstance(t, ts, "voxgig-solardemo", up.ts.URL)
		grant, _ := binding["grant"].(string)
		withGrant := map[string]string{"Station-Grant": grant}
		auth := map[string]any{"Authorization": "Bearer [station:voxgig-solardemo]"}

		refusedWith(t, forward(t, ts, session, withGrant, envelope(t, up.ts.URL+"/planet", "post", auth, "{}")),
			"station_method_allow",
			`method "POST" denied by the allow.method policy of plugin "voxgig-solardemo"`)
		if up.count() != 0 {
			t.Fatal("a refused forward reached the upstream")
		}
		resp := forward(t, ts, session, withGrant, envelope(t, up.ts.URL+"/planet", "GET", auth, ""))
		if got := resp.Header.Get("Station-Status"); got != "200" {
			t.Fatalf("admitted forward: Station-Status = %q", got)
		}
		if got := up.last(t).Headers.Get("Authorization"); got != "Bearer "+testSecret {
			t.Errorf("admitted forward: upstream Authorization = %q", got)
		}
	})

	t.Run("pending", func(t *testing.T) {
		up := newUpstream(t)
		ts := newTestProxy(t, func(c *Config) {
			c.StationConfigPath = allowStation(t, `,"allow":{"method":["GET"]}`, "")
		})
		session, _ := registerInstance(t, ts, "voxgig-solardemo", up.ts.URL)
		refusedWith(t, forward(t, ts, session, nil, envelope(t, up.ts.URL+"/planet", "DELETE", nil, "")),
			"station_method_allow", `method "DELETE"`)
	})

	t.Run("before the credential", func(t *testing.T) {
		up := newUpstream(t)
		ts := newTestProxy(t, func(c *Config) {
			c.StationConfigPath = allowStation(t, `,"allow":{"method":["GET"]}`, unreadableStore(t))
		})
		if resp := call(t, ts, http.MethodPost, "/v1/approve/voxgig-solardemo", "", nil, ""); resp.StatusCode != http.StatusOK {
			t.Fatalf("approve: %d", resp.StatusCode)
		}
		session, binding := registerInstance(t, ts, "voxgig-solardemo", up.ts.URL)
		grant, _ := binding["grant"].(string)
		refusedWith(t, forward(t, ts, session, map[string]string{"Station-Grant": grant},
			envelope(t, up.ts.URL+"/planet", "POST",
				map[string]any{"Authorization": "Bearer [station:voxgig-solardemo]"}, "{}")),
			"station_method_allow", `method "POST"`)
	})

	t.Run("before the kill switch", func(t *testing.T) {
		up := newUpstream(t)
		ts := newTestProxy(t, func(c *Config) {
			c.StationConfigPath = allowStation(t, `,"mode":"block","allow":{"method":["GET"]}`, "")
		})
		session, _ := registerInstance(t, ts, "voxgig-solardemo", up.ts.URL)
		refusedWith(t, forward(t, ts, session, nil, envelope(t, up.ts.URL+"/planet", "POST", nil, "{}")),
			"station_method_allow", `method "POST"`)
		refusedWith(t, forward(t, ts, session, nil, envelope(t, up.ts.URL+"/planet", "GET", nil, "")),
			CodeBlocked, "kill switch")
	})

	t.Run("an operation list alone admits a forward", func(t *testing.T) {
		up := newUpstream(t)
		ts := newTestProxy(t, func(c *Config) {
			c.StationConfigPath = allowStation(t, `,"allow":{"op":[]}`, "")
		})
		session, _ := registerInstance(t, ts, "voxgig-solardemo", up.ts.URL)
		resp := forward(t, ts, session, nil, envelope(t, up.ts.URL+"/planet", "POST", nil, "{}"))
		if got := resp.Header.Get("Station-Status"); got != "200" {
			t.Fatalf("Station-Status = %q, want the forward sent", got)
		}
	})
}

// allowDescriptor adds, to the planet entity station_call reaches, a moon
// entity whose one list point is an action route.
func allowDescriptor(base string) string {
	return fmt.Sprintf(`{"station":1,"name":"Solardemo","slug":"voxgig-solardemo","base":%q,
	  "auth":{"active":true,"prefix":"Bearer"},
	  "entities":{
	    "planet":{"fields":{},"ops":{
	      "list":{"points":[{"method":"GET","path":"/planet"}]},
	      "load":{"points":[{"method":"GET","path":"/planet/{id}"}]},
	      "create":{"points":[{"method":"POST","path":"/planet"}]}}},
	    "moon":{"fields":{},"ops":{
	      "list":{"points":[{"method":"GET","path":"/moon/near","select":{"$action":"near"}}]}}}}}`, base)
}

// station_call is held to the allowlist as the library holds an entity
// operation: the operation, keyed by entity, name and the canonical
// point's action, then the method, ahead of the kill switch and of the
// agent's write gates.
func TestStationCallHoldsTheOperationToTheAllowlist(t *testing.T) {
	rig := func(t *testing.T, policy string, write bool) (*upstream, func(entity, op string, query map[string]any) (map[string]any, bool)) {
		up := newUpstream(t)
		ts := newTestProxy(t, func(c *Config) {
			c.StationConfigPath = allowStation(t, policy, "")
			c.AgentWrite = write
		})
		if resp := call(t, ts, http.MethodPost, "/v1/approve/voxgig-solardemo", "", nil, ""); resp.StatusCode != http.StatusOK {
			t.Fatalf("approve: %d", resp.StatusCode)
		}
		registerDescriptor(t, ts, "voxgig-solardemo", allowDescriptor(up.ts.URL))
		return up, func(entity, op string, query map[string]any) (map[string]any, bool) {
			args := map[string]any{"plugin": "voxgig-solardemo", "entity": entity, "op": op}
			if query != nil {
				args["query"] = query
			}
			return agentTool(t, ts, "station_call", args)
		}
	}
	refused := func(t *testing.T, up *upstream, payload map[string]any, isErr bool, code string, says string) {
		t.Helper()
		got, _ := toolErrCode(t, payload)
		if !isErr || got != code {
			t.Fatalf("isErr=%v code=%q, want %s: %v", isErr, got, code, payload)
		}
		if msg, _ := payload["error"].(map[string]any)["message"].(string); !strings.Contains(msg, says) {
			t.Errorf("message = %q, want it to say %q", msg, says)
		}
		if up.count() != 0 {
			t.Error("a refused call reached the upstream")
		}
	}

	t.Run("the operation", func(t *testing.T) {
		up, callOp := rig(t, `,"allow":{"op":["planet.load","list"],"method":["GET"]}`, false)
		payload, isErr := callOp("planet", "create", nil)
		refused(t, up, payload, isErr, "station_op_allow",
			`operation "planet.create" denied by the allow.op policy of plugin "voxgig-solardemo"`)
		if payload, isErr := callOp("planet", "list", nil); isErr {
			t.Fatalf("planet.list: %v", payload)
		}
		if payload, isErr := callOp("planet", "load", map[string]any{"id": "p1"}); isErr {
			t.Fatalf("planet.load: %v", payload)
		}
	})

	t.Run("the method", func(t *testing.T) {
		up, callOp := rig(t, `,"allow":{"method":["GET"]}`, true)
		payload, isErr := callOp("planet", "create", nil)
		refused(t, up, payload, isErr, "station_method_allow", `method "POST"`)
	})

	t.Run("the action", func(t *testing.T) {
		up, callOp := rig(t, `,"allow":{"op":["moon.list:far"]}`, false)
		payload, isErr := callOp("moon", "list", nil)
		refused(t, up, payload, isErr, "station_op_allow", `operation "moon.list:near"`)

		_, callOp = rig(t, `,"allow":{"op":["moon.list:near"]}`, false)
		if payload, isErr := callOp("moon", "list", nil); isErr {
			t.Fatalf("moon.list:near: %v", payload)
		}
	})

	t.Run("before the kill switch", func(t *testing.T) {
		up, callOp := rig(t, `,"mode":"block","allow":{"op":["planet.load"]}`, false)
		payload, isErr := callOp("planet", "list", nil)
		refused(t, up, payload, isErr, "station_op_allow", `operation "planet.list"`)
		payload, isErr = callOp("planet", "load", map[string]any{"id": "p1"})
		refused(t, up, payload, isErr, CodeBlocked, "kill switch")
	})
}

// A capture names no operation, so replay meets the allowlist by its
// method, before the kill switch.
func TestReplayHoldsTheMethodToTheAllowlist(t *testing.T) {
	rig := newReplayRig(t, "proxy", "full", `,"allow":{"method":["GET"]}`, fullDescriptor)
	post := rig.srv.captures.Add(&CaptureEntry{Plugin: "voxgig-solardemo", ReqMethod: "POST", Depth: "full",
		ReqURL: rig.up.ts.URL + "/planet", ReqBody: `{}`, ReqBodyBytes: 2, Replayable: true})
	rig.refused(t, map[string]any{"id": post, "mutate": true}, "station_method_allow",
		`method "POST" denied by the allow.method policy of plugin "voxgig-solardemo"`)

	get := rig.srv.captures.Add(&CaptureEntry{Plugin: "voxgig-solardemo", ReqMethod: "GET", Depth: "full",
		ReqURL: rig.up.ts.URL + "/planet", Replayable: true})
	if payload, isErr := rig.replay(t, map[string]any{"id": get}); isErr {
		t.Fatalf("replay of a GET: %v", payload)
	}

	held := newReplayRig(t, "proxy", "full", `,"mode":"block","allow":{"method":["GET"]}`, fullDescriptor)
	post = held.srv.captures.Add(&CaptureEntry{Plugin: "voxgig-solardemo", ReqMethod: "POST", Depth: "full",
		ReqURL: held.up.ts.URL + "/planet", ReqBody: `{}`, ReqBodyBytes: 2, Replayable: true})
	held.refused(t, map[string]any{"id": post, "mutate": true}, "station_method_allow", `method "POST"`)
	get = held.srv.captures.Add(&CaptureEntry{Plugin: "voxgig-solardemo", ReqMethod: "GET", Depth: "full",
		ReqURL: held.up.ts.URL + "/planet", Replayable: true})
	held.refused(t, map[string]any{"id": get}, CodeBlocked, "kill switch")
}
