package daemon

import (
	"fmt"
	"net/http"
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
	action := func(name string) map[string]any { return map[string]any{"$action": name} }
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
