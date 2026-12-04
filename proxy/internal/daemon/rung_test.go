package daemon

import (
	"fmt"
	"net/http"
	"os"
	"path/filepath"
	"testing"
)

func descriptorWithAuth(slug string, auth string) string {
	return fmt.Sprintf(`{"station":1,"name":%q,"slug":%q,"base":"http://127.0.0.1:9",%s"entities":{}}`,
		slug, slug, auth)
}

// The proxy reports each instance's rung as the library derives it: an
// SDK whose descriptor switches auth off sends no credential, so it is
// rung none and no secret is placed for it.
func TestStatusReportsModeRungAndResolution(t *testing.T) {
	path := filepath.Join(t.TempDir(), "station.json")
	text := fmt.Sprintf(`{"station": 1, "profiles": {"default": {
	  "secrets": {"providers": [{"kind": "memory", "values": {"TASKPAD_APIKEY": %q}}]},
	  "sdk": {
	    "open": {},
	    "keyed": {},
	    "taskpad": {"resolve": "proxy", "policy": {"hosts": ["127.0.0.1"]}},
	    "held": {"policy": {"mode": "block"}}}}}}`, testSecret)
	if err := os.WriteFile(path, []byte(text), 0o600); err != nil {
		t.Fatal(err)
	}
	ts, _ := newTestProxyServer(t, func(c *Config) { c.StationConfigPath = path })
	if resp := call(t, ts, http.MethodPost, "/v1/approve/taskpad", "", nil, ""); resp.StatusCode != http.StatusOK {
		t.Fatalf("approve: %d", resp.StatusCode)
	}
	registerDescriptor(t, ts, "open", descriptorWithAuth("open", `"auth":{"active":false},`))
	registerDescriptor(t, ts, "keyed", descriptorWithAuth("keyed", `"auth":{"active":true,"prefix":"Bearer"},`))
	registerDescriptor(t, ts, "taskpad", descriptorWithAuth("taskpad", `"auth":{"active":true,"prefix":""},`))
	registerDescriptor(t, ts, "held", descriptorWithAuth("held", ""))

	status := decode(t, call(t, ts, http.MethodGet, "/v1/status", "", nil, ""))
	got := map[string][2]any{}
	for _, item := range status["plugins"].([]any) {
		pv := item.(map[string]any)
		got[pv["plugin"].(string)] = [2]any{pv["mode"], pv["rung"]}
	}
	want := map[string][2]any{
		"open":    {ModeLive, "none"},
		"keyed":   {ModeLive, "R1"},
		"taskpad": {ModeLive, "R2"},
		"held":    {ModeBlock, "R1"},
	}
	for ref, w := range want {
		if got[ref] != w {
			t.Errorf("%s: mode, rung = %v, want %v", ref, got[ref], w)
		}
	}

	resolution := status["secretResolution"].(map[string]any)
	if resolution["open"] != noCredential {
		t.Errorf("open: resolution = %q, want %q", resolution["open"], noCredential)
	}
	if resolution["taskpad"] != "resolved by memory" {
		t.Errorf("taskpad: resolution = %q, want resolved by memory", resolution["taskpad"])
	}

	payload, _ := agentTool(t, ts, "station_secrets", map[string]any{"plugin": "open"})
	row := payload["secrets"].([]any)[0].(map[string]any)
	if row["placement"] != noCredential {
		t.Errorf("station_secrets placement = %v, want %q", row["placement"], noCredential)
	}
	payload, _ = agentTool(t, ts, "station_status", map[string]any{})
	if r := payload["secretResolution"].(map[string]any); r["keyed"] != "library-resolved (R1); the application's own chain answers" {
		t.Errorf("station_status resolution for keyed = %v", r["keyed"])
	}
}
