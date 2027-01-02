package daemon

import (
	"encoding/base64"
	"fmt"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

// The proxy-side secret for the covered instance in these tests. The
// memory provider keys values like environment variables: the sekreto
// name voxgig_solardemo.apikey resolves via VOXGIG_SOLARDEMO_APIKEY.
const testSecret = "sk-live-supersecret-9"

// stationJSONFor writes a proxy-side station.json covering
// voxgig-solardemo with the given hosts, resolve and capture settings.
func stationJSONFor(t *testing.T, hosts string, resolve string, capture string) string {
	t.Helper()
	text := fmt.Sprintf(`{
  "station": 1,
  "profiles": {
    "default": {
      "secrets": { "providers": [
        { "kind": "memory", "values": { "VOXGIG_SOLARDEMO_APIKEY": %q } } ] },
      "sdk": {
        "voxgig-solardemo": {
          "resolve": %q, "capture": %q,
          "policy": { "hosts": [%s] } } } } } }`,
		testSecret, resolve, capture, hosts)
	path := filepath.Join(t.TempDir(), "station.json")
	if err := os.WriteFile(path, []byte(text), 0o600); err != nil {
		t.Fatal(err)
	}
	return path
}

func TestAMemoryStoresValuesAreTextAndANullFallsThrough(t *testing.T) {
	path := filepath.Join(t.TempDir(), "station.json")
	text := `{"station": 1, "profiles": {"default": {"secrets": {"providers": [
		{"kind": "memory", "values": {"N_KEY": 1e21, "B_KEY": true, "L_KEY": [1, null, "a"], "T_KEY": "t", "GONE_KEY": null}},
		{"kind": "memory", "values": {"N_KEY": "weaker", "GONE_KEY": "weaker"}}]}}}}`
	if err := os.WriteFile(path, []byte(text), 0o600); err != nil {
		t.Fatal(err)
	}
	cfg, err := loadStationConfig(path, "default")
	if err != nil {
		t.Fatal(err)
	}
	brk, err := newBroker(cfg.Providers)
	if err != nil {
		t.Fatal(err)
	}
	for name, want := range map[string]string{
		"n.key": "1e+21", "b.key": "true", "l.key": "1,,a", "t.key": "t", "gone.key": "weaker",
	} {
		if got, err := brk.value("unit", name); err != nil || got != want {
			t.Errorf("%s = %q (%v), want %q", name, got, err, want)
		}
	}
}

func TestAnEmptyChainAsksNoStore(t *testing.T) {
	t.Setenv("PAD_APIKEY", "from-env")
	path := filepath.Join(t.TempDir(), "station.json")
	for secrets, want := range map[string]string{
		`{}`: "", `{"providers": []}`: CodeSecretNoValue,
	} {
		text := `{"station": 1, "profiles": {"default": {"secrets": ` + secrets + `}}}`
		if err := os.WriteFile(path, []byte(text), 0o600); err != nil {
			t.Fatal(err)
		}
		cfg, err := loadStationConfig(path, "default")
		if err != nil {
			t.Fatal(err)
		}
		brk, err := newBroker(cfg.Providers)
		if err != nil {
			t.Fatal(err)
		}
		code := ""
		if _, err := brk.value("unit", "pad.apikey"); err != nil {
			code = err.code
		}
		if code != want {
			t.Errorf("%s gave %q, want %q", secrets, code, want)
		}
	}
}

func TestAStoreThatCannotBeReadFailsTheLookupAndAnAbsentOneIsAMiss(t *testing.T) {
	dir := t.TempDir()
	for _, at := range []string{"folder/PAD_APIKEY", "folder/.env", "locked/deep"} {
		if err := os.MkdirAll(filepath.Join(dir, at), 0o700); err != nil {
			t.Fatal(err)
		}
	}
	if err := os.Symlink(filepath.Join(dir, "loop"), filepath.Join(dir, "loop")); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dir, "plain"), nil, 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.Chmod(filepath.Join(dir, "locked"), 0); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { os.Chmod(filepath.Join(dir, "locked"), 0o700) })

	unread := map[string]bool{"loop": true, "loop/deep": true, "folder": true}
	if _, err := os.Stat(filepath.Join(dir, "locked/deep")); err != nil { // root enters any folder
		unread["locked"], unread["locked/deep"] = true, true
	}
	places := []string{"absent/deep", "plain", "plain/deep"}
	for at := range unread {
		places = append(places, at)
	}
	for _, at := range places {
		for _, store := range []map[string]any{
			{"kind": "file", "dir": filepath.Join(dir, at)},
			{"kind": "dotenv", "file": filepath.Join(dir, at, ".env")},
			{"kind": "dotenv", "file": filepath.Join(dir, at)},
		} {
			brk, err := newBroker([]any{store,
				map[string]any{"kind": "memory", "values": map[string]any{"PAD_APIKEY": "weaker"}}})
			if err != nil {
				t.Fatal(err)
			}
			got, rerr := brk.value("unit", "pad.apikey")
			if rerr != nil && rerr.code == CodeSecretError && strings.Contains(rerr.message, "provider cannot read") {
				got = "refused"
			}
			if want := map[bool]string{true: "refused", false: "weaker"}[unread[at]]; got != want {
				t.Errorf("%v gave %q (%+v), want %q", store, got, rerr, want)
			}
		}
	}
}

func TestConfigWithAnUnpairedSurrogateEscapeIsRefused(t *testing.T) {
	path := filepath.Join(t.TempDir(), "station.json")
	text := `{"station": 1, "profiles": {"default": {"sdk": {` +
		`"joplin$a\ud800": {}, "joplin$a\udbff": {}}}}}`
	if err := os.WriteFile(path, []byte(text), 0o600); err != nil {
		t.Fatal(err)
	}
	_, err := loadStationConfig(path, "default")
	want := "station: config " + path +
		` has an unpaired surrogate escape in "joplin$a\ud800"`
	if nil == err || want != err.Error() {
		t.Fatalf("err = %v, want %s", err, want)
	}
}

func TestConfigIsReadAsUTF8AndRefusedWhenItIsNot(t *testing.T) {
	path := filepath.Join(t.TempDir(), "station.json")
	write := func(head, note string) {
		text := head + `{"station": 1, "profiles": {"default": {"sdk": ` +
			`{"joplin": {"options": {"note": "` + note + `"}}}}}}`
		if err := os.WriteFile(path, []byte(text), 0o600); err != nil {
			t.Fatal(err)
		}
	}

	write("", "\u00e9\U0001F600")
	if _, err := loadStationConfig(path, "default"); nil != err {
		t.Fatalf("raw UTF-8 loads: %v", err)
	}

	for _, bad := range []struct{ shape, bytes string }{
		{"stray", "\xe9"}, {"overlong", "\xc0\xaf"}, {"surrogate", "\xed\xa0\x80"},
		{"outofrange", "\xf4\x90\x80\x80"}, {"truncated", "\xf0\x9f\x98"},
	} {
		write("", bad.bytes)
		_, err := loadStationConfig(path, "default")
		if want := "station: config " + path + " is not UTF-8"; nil == err || want != err.Error() {
			t.Fatalf("%s: err = %v, want %s", bad.shape, err, want)
		}
	}

	write("\xef\xbb\xbf", "ok")
	if _, err := loadStationConfig(path, "default"); nil == err ||
		!strings.Contains(err.Error(), " is not valid JSON: ") {
		t.Fatalf("a byte order mark: %v", err)
	}
}

// --- §8.3: pending -> approve -> narrow-not-widen ----------------------

func TestPolicyAuthority(t *testing.T) {
	up := newUpstream(t)
	cfgPath := stationJSONFor(t, `"127.0.0.1", "allowed.example"`, "proxy", "meta")
	ts, srv := newTestProxyServer(t, func(c *Config) {
		c.StationConfigPath = cfgPath
	})
	_ = srv

	// Registered but unapproved: §8.3 - no first-seen shortcut. The
	// binding says pending, carries no grant, and proxy-side resolution
	// is unusable; capture and library-resolved traffic still work.
	session, binding := registerInstance(t, ts, "voxgig-solardemo", up.ts.URL)
	if binding["state"] != StatePending {
		t.Fatalf("pre-approval state = %v, want pending", binding["state"])
	}
	if _, has := binding["grant"]; has {
		t.Fatal("pending binding must not carry a grant")
	}
	if binding["resolve"] != "proxy" {
		t.Errorf("binding.resolve = %v, want proxy (from proxy-side config)", binding["resolve"])
	}
	resp := forward(t, ts, session, nil, envelope(t, up.ts.URL+"/while-pending", "GET", nil, ""))
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("pending forward status = %d, want 200 (§8.3: traffic works while pending)", resp.StatusCode)
	}

	// Approve: an explicit decision blesses the base/hosts/name triple.
	resp = call(t, ts, http.MethodPost, "/v1/approve/voxgig-solardemo", "", nil, "")
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("approve status = %d", resp.StatusCode)
	}
	approval := decode(t, resp)["approval"].(map[string]any)
	if approval["secret"] != "voxgig_solardemo.apikey" {
		t.Errorf("approved secret name = %v, want voxgig_solardemo.apikey (§5.1 derivation)", approval["secret"])
	}
	hosts := approval["hosts"].([]any)
	if len(hosts) != 2 || hosts[0] != "127.0.0.1" || hosts[1] != "allowed.example" {
		t.Errorf("approved hosts = %v", hosts)
	}

	session2, binding2 := registerInstance(t, ts, "voxgig-solardemo", up.ts.URL)
	if binding2["state"] != StateApproved {
		t.Fatalf("post-approval state = %v, want approved", binding2["state"])
	}
	grant, _ := binding2["grant"].(string)
	if grant == "" {
		t.Fatal("approved resolve:proxy binding must carry a grant")
	}
	if ttl, _ := binding2["grantTtlSeconds"].(float64); ttl != DefaultGrantTTL.Seconds() {
		t.Errorf("grantTtlSeconds = %v, want %v", ttl, DefaultGrantTTL.Seconds())
	}
	if binding2["secret"] != "voxgig_solardemo.apikey" {
		t.Errorf("binding.secret = %v (name only)", binding2["secret"])
	}
	// The descriptor's base host (127.0.0.1) is INSIDE the approved
	// allowlist, so it narrows the effective hosts to itself (§8.3).
	narrowed := binding2["hosts"].([]any)
	if len(narrowed) != 1 || narrowed[0] != "127.0.0.1" {
		t.Errorf("binding.hosts = %v, want narrowed [127.0.0.1]", narrowed)
	}

	// R2 injection: the proxy resolves through ITS OWN sekreto by ITS
	// OWN mapping and swaps the placeholder for the value upstream.
	up.respond = nil
	resp = forward(t, ts, session2, map[string]string{"Station-Grant": grant},
		envelope(t, up.ts.URL+"/authed", "GET", map[string]any{
			"Authorization": "Bearer [station:voxgig-solardemo]",
		}, ""))
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("injected forward status = %d", resp.StatusCode)
	}
	if got := up.last(t).Headers.Get("Authorization"); got != "Bearer "+testSecret {
		t.Errorf("upstream Authorization = %q, want injected credential with scheme preserved", got)
	}

	// Narrowing enforced: allowed.example is in the APPROVED list but
	// outside this session's descriptor-narrowed list.
	resp = forward(t, ts, session2, nil, envelope(t, "http://allowed.example/x", "GET", nil, ""))
	if resp.StatusCode != http.StatusForbidden {
		t.Fatalf("narrowed-away host status = %d, want 403", resp.StatusCode)
	}
	if got := errCode(t, resp); got != CodeHostAllow {
		t.Errorf("code = %q, want %q", got, CodeHostAllow)
	}

	session3, _ := registerInstance(t, ts, "voxgig-solardemo", "http://evil.example")
	resp = forward(t, ts, session3, nil, envelope(t, "http://evil.example/exfil", "GET", nil, ""))
	if resp.StatusCode != http.StatusForbidden {
		t.Fatalf("evil-host forward status = %d, want 403 (§8.3: never widen)", resp.StatusCode)
	}
	if got := errCode(t, resp); got != CodeHostAllow {
		t.Errorf("code = %q, want %q", got, CodeHostAllow)
	}
	resp = forward(t, ts, session3, nil, envelope(t, up.ts.URL+"/still-fine", "GET", nil, ""))
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("allowlisted forward for widening session = %d, want 200", resp.StatusCode)
	}

	st := decode(t, call(t, ts, http.MethodGet, "/v1/status", "", nil, ""))
	pol := st["policy"].(map[string]any)
	if covered := pol["covered"].([]any); len(covered) != 1 || covered[0] != "voxgig-solardemo" {
		t.Errorf("status policy.covered = %v", covered)
	}
	if approved := pol["approved"].([]any); len(approved) != 1 || approved[0] != "voxgig-solardemo" {
		t.Errorf("status policy.approved = %v", approved)
	}
	if active := st["grants"].(map[string]any)["active"].(float64); active < 1 {
		t.Errorf("status grants.active = %v, want >= 1", active)
	}
	if entries := st["captures"].(map[string]any)["entries"].(float64); entries < 3 {
		t.Errorf("status captures.entries = %v, want >= 3", entries)
	}
}

// TestApproveHostsDefault covers §16's hosts default: with no proxy-side
// hosts or base, approve falls back to the proxy-side view of a live
// registration's descriptor base - and refuses when there is nothing at
// all to bound egress with.
func TestApproveHostsDefault(t *testing.T) {
	up := newUpstream(t)
	ts := newTestProxy(t, nil) // no proxy-side config

	t.Run("nothing to derive hosts from", func(t *testing.T) {
		resp := call(t, ts, http.MethodPost, "/v1/approve/ghost-api", "", nil, "")
		if resp.StatusCode != http.StatusBadRequest {
			t.Fatalf("status = %d, want 400", resp.StatusCode)
		}
		if got := errCode(t, resp); got != CodeConfigInvalid {
			t.Errorf("code = %q, want %q", got, CodeConfigInvalid)
		}
	})

	t.Run("descriptor base of a live registration", func(t *testing.T) {
		session, _ := registerInstance(t, ts, "voxgig-solardemo", up.ts.URL)
		resp := call(t, ts, http.MethodPost, "/v1/approve/voxgig-solardemo", "", nil, "")
		if resp.StatusCode != http.StatusOK {
			t.Fatalf("approve status = %d", resp.StatusCode)
		}
		hosts := decode(t, resp)["approval"].(map[string]any)["hosts"].([]any)
		if len(hosts) != 1 || hosts[0] != "127.0.0.1" {
			t.Errorf("defaulted hosts = %v, want [127.0.0.1]", hosts)
		}
		// The blessed allowlist is now enforced for this uncovered-
		// by-config instance too.
		resp = forward(t, ts, session, nil, envelope(t, "http://evil.example/x", "GET", nil, ""))
		if resp.StatusCode != http.StatusForbidden {
			t.Fatalf("off-allowlist forward = %d, want 403", resp.StatusCode)
		}
	})
}

// TestApprovalPersistence: approvals survive restart via the state file
// (triples only), and a config change to the blessed triple re-enters
// pending (§8.3).
func TestApprovalPersistence(t *testing.T) {
	up := newUpstream(t)
	statePath := filepath.Join(t.TempDir(), "approvals.json")
	cfgA := stationJSONFor(t, `"127.0.0.1"`, "proxy", "meta")

	ts1, _ := newTestProxyServer(t, func(c *Config) {
		c.StationConfigPath = cfgA
		c.StatePath = statePath
	})
	if resp := call(t, ts1, http.MethodPost, "/v1/approve/voxgig-solardemo", "", nil, ""); resp.StatusCode != http.StatusOK {
		t.Fatalf("approve status = %d", resp.StatusCode)
	}

	// The state file holds triples and NEVER secret values.
	text, err := os.ReadFile(statePath)
	if err != nil {
		t.Fatalf("state file: %v", err)
	}
	if !strings.Contains(string(text), "voxgig_solardemo.apikey") {
		t.Errorf("state file should carry the blessed secret NAME")
	}
	if strings.Contains(string(text), testSecret) {
		t.Errorf("state file must never hold a secret VALUE")
	}

	// Restart with the same config: approval survives.
	ts2, _ := newTestProxyServer(t, func(c *Config) {
		c.StationConfigPath = cfgA
		c.StatePath = statePath
	})
	_, binding := registerInstance(t, ts2, "voxgig-solardemo", up.ts.URL)
	if binding["state"] != StateApproved {
		t.Fatalf("post-restart state = %v, want approved (persisted)", binding["state"])
	}

	// Restart with a CHANGED hosts triple: re-enters pending (§8.3 -
	// any later change to the blessed base/hosts/name triple).
	cfgB := stationJSONFor(t, `"other.example"`, "proxy", "meta")
	ts3, _ := newTestProxyServer(t, func(c *Config) {
		c.StationConfigPath = cfgB
		c.StatePath = statePath
	})
	_, binding = registerInstance(t, ts3, "voxgig-solardemo", up.ts.URL)
	if binding["state"] != StatePending {
		t.Fatalf("changed-triple state = %v, want pending", binding["state"])
	}
}

// stationJSONWithBase is a config whose one instance has this base.
func stationJSONWithBase(t *testing.T, base string, hosts string) string {
	t.Helper()
	path := filepath.Join(t.TempDir(), "station.json")
	text := fmt.Sprintf(`{"station":1,"profiles":{"default":{"sdk":{"voxgig-solardemo":{
	  "base":%q,"capture":"full","policy":{"hosts":[%s]}}}}}}`, base, hosts)
	if err := os.WriteFile(path, []byte(text), 0o600); err != nil {
		t.Fatal(err)
	}
	return path
}

// §15: the user:password@ of a base URL reaches neither the state file nor a
// view, and an agent's call still sends it.
func TestAnApprovalHoldsNoPasswordOfItsBase(t *testing.T) {
	const user, password = "svc-user-31", "pa+ss w0rd"
	pair := url.UserPassword(user, password).String()
	for _, declared := range []string{"by the profile", "by the registration"} {
		t.Run("declared "+declared, func(t *testing.T) {
			up := newUpstream(t)
			public := up.ts.URL + "/v1"
			private := strings.Replace(public, "//", "//"+pair+"@", 1)
			statePath := filepath.Join(t.TempDir(), "approvals.json")
			configure := func(c *Config) {
				c.StatePath = statePath
				if declared == "by the profile" {
					c.StationConfigPath = stationJSONWithBase(t, private, "")
				}
			}
			registered := public
			if declared == "by the registration" {
				registered = private
			}
			started := func() (*httptest.Server, *Server) {
				ts, srv := newTestProxyServer(t, configure)
				registerDescriptor(t, ts, "voxgig-solardemo", fullDescriptor(registered))
				return ts, srv
			}
			checked := func(ts *httptest.Server, srv *Server, when string) {
				t.Helper()
				text, err := os.ReadFile(statePath)
				if err != nil {
					t.Fatal(err)
				}
				one, _ := agentTool(t, ts, "station_policy", map[string]any{"plugin": "voxgig-solardemo"})
				all, _ := agentTool(t, ts, "station_policy", nil)
				wire := decode(t, call(t, ts, http.MethodGet, "/v1/policy/voxgig-solardemo", "", nil, ""))
				for where, shown := range map[string]string{
					"the state file": string(text), "the policy": fmt.Sprint(wire),
					"station_policy": fmt.Sprint(one), "station_policy of all": fmt.Sprint(all),
				} {
					if !strings.Contains(shown, public) || strings.Contains(shown, user) || strings.Contains(shown, "w0rd") {
						t.Errorf("%s, %s: %s, want the base %s alone", when, where, shown, public)
					}
				}
				payload, isErr := agentTool(t, ts, "station_call", map[string]any{
					"plugin": "voxgig-solardemo", "entity": "planet", "op": "list"})
				if isErr {
					t.Fatalf("%s, the call errored: %v", when, payload)
				}
				sent := up.last(t)
				if got, want := sent.Headers.Get("Authorization"), "Basic "+base64.StdEncoding.EncodeToString(
					[]byte(user+":"+password)); got != want || sent.Path != "/v1/planet" {
					t.Errorf("%s, a call sent %q to %s, want %q to /v1/planet", when, got, sent.Path, want)
				}
				for _, secret := range []string{user, "w0rd"} {
					if strings.Contains(srv.captures.DumpForScan(), secret) {
						t.Errorf("%s, the capture of a call holds %s", when, secret)
					}
				}
			}

			ts, srv := started()
			resp := call(t, ts, http.MethodPost, "/v1/approve/voxgig-solardemo", "", nil, "")
			if resp.StatusCode != http.StatusOK {
				t.Fatalf("approve: %d", resp.StatusCode)
			}
			if got := decode(t, resp)["approval"].(map[string]any)["base"]; got != public {
				t.Errorf("the approval answered base %v, want %s", got, public)
			}
			checked(ts, srv, "approved")

			ts, srv = started()
			if eff := srv.policy.EffectiveFor("voxgig-solardemo"); eff.State != StateApproved {
				t.Fatalf("restarted, state = %s, want approved", eff.State)
			}
			checked(ts, srv, "restarted")

			// An older daemon kept the base as it was declared.
			text, err := os.ReadFile(statePath)
			if err != nil {
				t.Fatal(err)
			}
			older := strings.Replace(string(text), public, private, 1)
			if older == string(text) {
				t.Fatalf("the state file has no base to age: %s", text)
			}
			if err := os.WriteFile(statePath, []byte(older), 0o600); err != nil {
				t.Fatal(err)
			}
			ts, srv = started()
			if eff := srv.policy.EffectiveFor("voxgig-solardemo"); eff.State != StateApproved {
				t.Fatalf("after an older daemon, state = %s, want approved", eff.State)
			}
			checked(ts, srv, "after an older daemon")
			if now, err := os.ReadFile(statePath); err != nil || string(now) != string(text) {
				t.Errorf("the state file was rewritten as %s, %v, want %s", now, err, text)
			}
		})
	}
}

// A base that names no host may hold a password in any part of its text.
func TestAnApprovalHoldsNoBaseThatNamesNoHost(t *testing.T) {
	for _, base := range []string{"svc-user-31:s3cret-31@api.example.com/v1", "https://svc-user-31:s3/cret-31@api.example.com/v1"} {
		statePath := filepath.Join(t.TempDir(), "approvals.json")
		ts, _ := newTestProxyServer(t, func(c *Config) {
			c.StatePath, c.StationConfigPath = statePath, stationJSONWithBase(t, base, `"api.example.com"`)
		})
		resp := call(t, ts, http.MethodPost, "/v1/approve/voxgig-solardemo", "", nil, "")
		if resp.StatusCode != http.StatusOK {
			t.Fatalf("approve: %d", resp.StatusCode)
		}
		registerDescriptor(t, ts, "voxgig-solardemo", fullDescriptor("https://api.example.com/v1"))
		answered := fmt.Sprint(decode(t, resp))
		shown, _ := agentTool(t, ts, "station_policy", nil)
		kept, err := os.ReadFile(statePath)
		if err != nil {
			t.Fatal(err)
		}
		for where, text := range map[string]string{
			"the approval": answered, "station_policy": fmt.Sprint(shown), "the state file": string(kept),
		} {
			if !strings.Contains(text, "approvedAt") || strings.Contains(text, "svc-user-31") || strings.Contains(text, "cret-31") {
				t.Errorf("with base %s, %s holds %s", base, where, text)
			}
		}
	}
}

// §8.3: a registration lends its user:password@ to its own base alone.
func TestALaterRegistrationLendsNoPasswordToTheApprovedBase(t *testing.T) {
	up := newUpstream(t)
	approved := strings.Replace(up.ts.URL, "//", "//svc:first-31@", 1) + "/v1"
	ts, _ := newTestProxyServer(t, nil)
	registerDescriptor(t, ts, "voxgig-solardemo", fullDescriptor(approved))
	if resp := call(t, ts, http.MethodPost, "/v1/approve/voxgig-solardemo", "", nil, ""); resp.StatusCode != http.StatusOK {
		t.Fatalf("approve: %d", resp.StatusCode)
	}
	for _, c := range []struct{ name, pair, base, want string }{
		{"its own base, with another password", "svc:second-31@", "/v1", "svc:second-31"},
		{"its own base, with none", "", "/v1", ""},
		{"another base on the same host", "svc:third-31@", "/v2", ""},
	} {
		t.Run(c.name, func(t *testing.T) {
			registerDescriptor(t, ts, "voxgig-solardemo",
				fullDescriptor(strings.Replace(up.ts.URL, "//", "//"+c.pair, 1)+c.base))
			if payload, isErr := agentTool(t, ts, "station_call", map[string]any{
				"plugin": "voxgig-solardemo", "entity": "planet", "op": "list"}); isErr {
				t.Fatalf("the call errored: %v", payload)
			}
			want := ""
			if c.want != "" {
				want = "Basic " + base64.StdEncoding.EncodeToString([]byte(c.want))
			}
			if sent := up.last(t); sent.Headers.Get("Authorization") != want || sent.Path != "/v1/planet" {
				t.Errorf("sent %q to %s, want %q to /v1/planet", sent.Headers.Get("Authorization"), sent.Path, want)
			}
		})
	}
}

// §8.3: the password of a profile's base is no part of what was approved.
func TestAChangedPasswordOfTheProfilesBaseStaysApproved(t *testing.T) {
	statePath := filepath.Join(t.TempDir(), "approvals.json")
	state := func(base string, approve bool) string {
		_, srv := newTestProxyServer(t, func(c *Config) {
			c.StatePath, c.StationConfigPath = statePath, stationJSONWithBase(t, base, "")
		})
		if approve {
			if _, err := srv.policy.Approve("voxgig-solardemo", "", ""); err != nil {
				t.Fatal(err)
			}
		}
		return srv.policy.EffectiveFor("voxgig-solardemo").State
	}
	for _, c := range []struct{ base, want string }{
		{"https://svc:first-31@api.example.com/v1", StateApproved},
		{"https://svc:second-31@api.example.com/v1", StateApproved},
		{"https://api.example.com/v1", StateApproved},
		{"https://svc:second-31@api.example.com/v2", StatePending},
		{"https://svc:se/cond-31@api.example.com/v1", StatePending},
	} {
		if got := state(c.base, c.base == "https://svc:first-31@api.example.com/v1"); got != c.want {
			t.Errorf("with base %s the approval is %s, want %s", c.base, got, c.want)
		}
	}
}

func TestPublicBase(t *testing.T) {
	for base, want := range map[string]string{
		"https://api.example.com/v1":               "https://api.example.com/v1",
		"https://api.example.com/v1/@me":           "https://api.example.com/v1/@me",
		"https://alice:s3cret@api.example.com/v1":  "https://api.example.com/v1",
		"https://sk-key-31@api.example.com:8443/":  "https://api.example.com:8443/",
		"https://alice:s3@cr:et@api.example.com":   "https://api.example.com",
		"https://alice:100%sure@api.example.com/a": "https://api.example.com/a",
		"https://alice:s3cret@[::1]:8443/v1":       "https://[::1]:8443/v1",
		"HTTPS://alice:s3cret@API.example.com/v1":  "HTTPS://API.example.com/v1",
		"https://alice:s3/cret@api.example.com/v1": "",
		"alice:s3cret@api.example.com/v1":          "",
		"/v1":                                      "", "": "",
	} {
		if got := publicBase(base); got != want {
			t.Errorf("publicBase(%q) = %q, want %q", base, got, want)
		}
	}
}

func TestGrantLifecycle(t *testing.T) {
	up := newUpstream(t)
	clk := newFakeClock()
	cfgPath := stationJSONFor(t, `"127.0.0.1"`, "proxy", "meta")
	ts, _ := newTestProxyServer(t, func(c *Config) {
		c.StationConfigPath = cfgPath
		c.Now = clk.Now
		c.SessionTTL = time.Hour
		c.GrantTTL = time.Minute
	})
	if resp := call(t, ts, http.MethodPost, "/v1/approve/voxgig-solardemo", "", nil, ""); resp.StatusCode != http.StatusOK {
		t.Fatalf("approve: %d", resp.StatusCode)
	}

	authedEnvelope := func() string {
		return envelope(t, up.ts.URL+"/g", "GET", map[string]any{
			"Authorization": "Bearer [station:voxgig-solardemo]",
		}, "")
	}
	session, binding := registerInstance(t, ts, "voxgig-solardemo", up.ts.URL)
	grant1, _ := binding["grant"].(string)
	if grant1 == "" {
		t.Fatal("no grant issued at register")
	}

	t.Run("issued grant injects", func(t *testing.T) {
		resp := forward(t, ts, session, map[string]string{"Station-Grant": grant1}, authedEnvelope())
		if resp.StatusCode != http.StatusOK {
			t.Fatalf("status = %d", resp.StatusCode)
		}
		if got := up.last(t).Headers.Get("Authorization"); got != "Bearer "+testSecret {
			t.Errorf("upstream Authorization = %q", got)
		}
	})

	t.Run("revocation is per instance", func(t *testing.T) {
		resp := call(t, ts, http.MethodDelete, "/v1/grants/voxgig-solardemo", "", nil, "")
		if resp.StatusCode != http.StatusOK {
			t.Fatalf("revoke status = %d", resp.StatusCode)
		}
		if revoked := decode(t, resp)["revoked"].(float64); revoked != 1 {
			t.Errorf("revoked = %v, want 1", revoked)
		}
		resp = forward(t, ts, session, map[string]string{"Station-Grant": grant1}, authedEnvelope())
		if resp.StatusCode != http.StatusForbidden {
			t.Fatalf("revoked-grant forward = %d, want 403", resp.StatusCode)
		}
		if got := errCode(t, resp); got != CodeGrantExpired {
			t.Errorf("code = %q, want %q", got, CodeGrantExpired)
		}
	})

	var grant2 string
	t.Run("renewal by re-registration", func(t *testing.T) {
		s2, b2 := registerInstance(t, ts, "voxgig-solardemo", up.ts.URL)
		grant2, _ = b2["grant"].(string)
		if grant2 == "" || grant2 == grant1 {
			t.Fatalf("re-registration must mint a fresh grant, got %q", grant2)
		}
		session = s2
		resp := forward(t, ts, session, map[string]string{"Station-Grant": grant2}, authedEnvelope())
		if resp.StatusCode != http.StatusOK {
			t.Fatalf("renewed-grant forward = %d", resp.StatusCode)
		}
	})

	t.Run("expiry", func(t *testing.T) {
		clk.Advance(2 * time.Minute) // grant TTL is 1m; session TTL 1h
		resp := forward(t, ts, session, map[string]string{"Station-Grant": grant2}, authedEnvelope())
		if resp.StatusCode != http.StatusForbidden {
			t.Fatalf("expired-grant forward = %d, want 403", resp.StatusCode)
		}
		if got := errCode(t, resp); got != CodeGrantExpired {
			t.Errorf("code = %q, want %q", got, CodeGrantExpired)
		}
		// Re-registration renews (§3.4) and traffic resumes.
		s3, b3 := registerInstance(t, ts, "voxgig-solardemo", up.ts.URL)
		grant3, _ := b3["grant"].(string)
		resp = forward(t, ts, s3, map[string]string{"Station-Grant": grant3}, authedEnvelope())
		if resp.StatusCode != http.StatusOK {
			t.Fatalf("post-renewal forward = %d", resp.StatusCode)
		}
	})

	t.Run("grant bound to its instance", func(t *testing.T) {
		// A session of a different instance cannot spend this grant.
		sOther, _ := registerInstance(t, ts, "other-api", up.ts.URL)
		resp := forward(t, ts, sOther, map[string]string{"Station-Grant": grant2}, authedEnvelope())
		if resp.StatusCode != http.StatusForbidden {
			t.Fatalf("cross-instance grant = %d, want 403", resp.StatusCode)
		}
		if got := errCode(t, resp); got != CodeGrantExpired {
			t.Errorf("code = %q, want %q", got, CodeGrantExpired)
		}
	})
}

func TestPolicyLongPoll(t *testing.T) {
	up := newUpstream(t)
	cfgPath := stationJSONFor(t, `"127.0.0.1"`, "proxy", "meta")
	ts, _ := newTestProxyServer(t, func(c *Config) {
		c.StationConfigPath = cfgPath
		c.PolicyPollTimeout = 250 * time.Millisecond
	})
	_, binding := registerInstance(t, ts, "voxgig-solardemo", up.ts.URL)

	view := decode(t, call(t, ts, http.MethodGet, "/v1/policy/voxgig-solardemo", "", nil, ""))
	if view["state"] != StatePending || view["version"] != float64(1) || view["covered"] != true {
		t.Fatalf("initial view = %v", view)
	}
	if binding["version"] != view["version"] {
		t.Errorf("binding version = %v, want the view's %v: a library polls from it", binding["version"], view["version"])
	}

	// Held to timeout when nothing changes, then answered with the
	// current view.
	start := time.Now()
	view = decode(t, call(t, ts, http.MethodGet, "/v1/policy/voxgig-solardemo?version=1", "", nil, ""))
	if elapsed := time.Since(start); elapsed < 200*time.Millisecond {
		t.Errorf("long-poll returned after %v, want ~250ms hold", elapsed)
	}
	if view["version"] != float64(1) {
		t.Errorf("timeout view version = %v, want 1", view["version"])
	}

	// Woken by approve.
	type polled struct {
		view    map[string]any
		elapsed time.Duration
	}
	done := make(chan polled, 1)
	go func() {
		s := time.Now()
		v := decode(t, call(t, ts, http.MethodGet, "/v1/policy/voxgig-solardemo?version=1", "", nil, ""))
		done <- polled{view: v, elapsed: time.Since(s)}
	}()
	time.Sleep(50 * time.Millisecond)
	if resp := call(t, ts, http.MethodPost, "/v1/approve/voxgig-solardemo", "", nil, ""); resp.StatusCode != http.StatusOK {
		t.Fatalf("approve: %d", resp.StatusCode)
	}
	select {
	case p := <-done:
		if p.view["state"] != StateApproved || p.view["version"] != float64(2) {
			t.Errorf("woken view = %v, want approved version 2", p.view)
		}
		if p.view["secret"] != "voxgig_solardemo.apikey" {
			t.Errorf("woken view secret = %v (name only)", p.view["secret"])
		}
	case <-time.After(3 * time.Second):
		t.Fatal("long-poll never woke on approve")
	}

	if _, binding = registerInstance(t, ts, "voxgig-solardemo", up.ts.URL); binding["version"] != float64(2) {
		t.Errorf("binding version after approve = %v, want 2", binding["version"])
	}

	call(t, ts, http.MethodDelete, "/v1/grants/voxgig-solardemo", "", nil, "")
	view = decode(t, call(t, ts, http.MethodGet, "/v1/policy/voxgig-solardemo", "", nil, ""))
	if view["version"] != float64(3) {
		t.Errorf("post-revoke version = %v, want 3", view["version"])
	}
	if _, binding = registerInstance(t, ts, "voxgig-solardemo", up.ts.URL); binding["version"] != float64(3) {
		t.Errorf("binding version after revoke = %v, want 3", binding["version"])
	}
}

// --- §5.3: a grant is bound to its SESSION, not just its ref ----------

// TestGrantSessionBinding: each grant records the registration session
// it was issued to and is documented as bound to it. Validating only
// the instance ref would let a grant outlive that session - after it
// expired or was deleted, any new session registered under the same ref
// could keep spending it for the rest of the grant TTL.
func TestGrantSessionBinding(t *testing.T) {
	up := newUpstream(t)
	cfgPath := stationJSONFor(t, `"127.0.0.1"`, "proxy", "meta")
	ts, _ := newTestProxyServer(t, func(c *Config) {
		c.StationConfigPath = cfgPath
	})
	if resp := call(t, ts, http.MethodPost, "/v1/approve/voxgig-solardemo", "", nil, ""); resp.StatusCode != http.StatusOK {
		t.Fatalf("approve: %d", resp.StatusCode)
	}
	authed := func() string {
		return envelope(t, up.ts.URL+"/bound", "GET", map[string]any{
			"Authorization": "Bearer [station:voxgig-solardemo]",
		}, "")
	}

	sessionA, bindingA := registerInstance(t, ts, "voxgig-solardemo", up.ts.URL)
	grantA, _ := bindingA["grant"].(string)
	if grantA == "" {
		t.Fatal("approved resolve:proxy binding must carry a grant")
	}
	if resp := forward(t, ts, sessionA, map[string]string{"Station-Grant": grantA}, authed()); resp.StatusCode != http.StatusOK {
		t.Fatalf("issuing session forward = %d, want 200", resp.StatusCode)
	}

	// Session A ends. B registers under the SAME ref and is issued its
	// own grant - A's is not B's to spend.
	call(t, ts, http.MethodDelete, "/v1/session", "",
		map[string]string{"Station-Session": sessionA}, "")
	sessionB, bindingB := registerInstance(t, ts, "voxgig-solardemo", up.ts.URL)
	grantB, _ := bindingB["grant"].(string)
	if grantB == "" || grantB == grantA {
		t.Fatalf("re-registration must mint a fresh grant, got %q", grantB)
	}

	before := up.count()
	resp := forward(t, ts, sessionB, map[string]string{"Station-Grant": grantA}, authed())
	if resp.StatusCode != http.StatusForbidden {
		t.Fatalf("another session's grant = %d, want 403", resp.StatusCode)
	}
	if got := errCode(t, resp); got != CodeGrantExpired {
		t.Errorf("code = %q, want %q", got, CodeGrantExpired)
	}
	if up.count() != before {
		t.Error("a refused grant must not have reached the upstream")
	}

	// B's own grant works, so the binding narrows rather than breaks.
	if resp := forward(t, ts, sessionB, map[string]string{"Station-Grant": grantB}, authed()); resp.StatusCode != http.StatusOK {
		t.Fatalf("own-session forward = %d, want 200", resp.StatusCode)
	}
}

// TestGrantHardening: a grant ends with the session it was granted to,
// and with any approval or revocation of its instance.
func TestGrantHardening(t *testing.T) {
	up := newUpstream(t)
	clk := newFakeClock()
	cfgPath := stationJSONFor(t, `"127.0.0.1"`, "proxy", "meta")
	ts, _ := newTestProxyServer(t, func(c *Config) {
		c.StationConfigPath = cfgPath
		c.Now = clk.Now
		c.SessionTTL = time.Minute
		c.GrantTTL = time.Hour
	})
	approve := func(t *testing.T) {
		t.Helper()
		if resp := call(t, ts, http.MethodPost, "/v1/approve/voxgig-solardemo", "", nil, ""); resp.StatusCode != http.StatusOK {
			t.Fatalf("approve: %d", resp.StatusCode)
		}
	}
	approve(t)
	active := func(t *testing.T) float64 {
		t.Helper()
		st := decode(t, call(t, ts, http.MethodGet, "/v1/status", "", nil, ""))
		return st["grants"].(map[string]any)["active"].(float64)
	}
	authed := func() string {
		return envelope(t, up.ts.URL+"/hardened", "GET", map[string]any{
			"Authorization": "Bearer [station:voxgig-solardemo]",
		}, "")
	}

	t.Run("a grant goes with the session that ended", func(t *testing.T) {
		session, _ := registerInstance(t, ts, "voxgig-solardemo", up.ts.URL)
		if n := active(t); n != 1 {
			t.Fatalf("active = %v after registering, want 1", n)
		}
		call(t, ts, http.MethodDelete, "/v1/session", "", map[string]string{"Station-Session": session}, "")
		if n := active(t); n != 0 {
			t.Errorf("active = %v once its session ended, want 0", n)
		}
	})

	t.Run("a grant goes with the session that expired", func(t *testing.T) {
		registerInstance(t, ts, "voxgig-solardemo", up.ts.URL)
		if n := active(t); n != 1 {
			t.Fatalf("active = %v after registering, want 1", n)
		}
		clk.Advance(2 * time.Minute)
		if n := active(t); n != 0 {
			t.Errorf("active = %v once its session expired, before its own hour, want 0", n)
		}
	})

	t.Run("a grant is refused once its instance's policy changed", func(t *testing.T) {
		session, binding := registerInstance(t, ts, "voxgig-solardemo", up.ts.URL)
		grant, _ := binding["grant"].(string)
		approve(t)
		before := up.count()
		resp := forward(t, ts, session, map[string]string{"Station-Grant": grant}, authed())
		if resp.StatusCode != http.StatusForbidden {
			t.Fatalf("forward under a changed policy = %d, want 403", resp.StatusCode)
		}
		body := decode(t, resp)
		e, _ := body["error"].(map[string]any)
		if e["code"] != CodeGrantExpired || !strings.Contains(fmt.Sprint(e["message"]), "policy changed") {
			t.Errorf("error = %v, want %s naming the policy change", e, CodeGrantExpired)
		}
		if up.count() != before {
			t.Error("a refused grant must not have reached the upstream")
		}
		if n := active(t); n != 0 {
			t.Errorf("active = %v, want 0: the refused grant is gone", n)
		}
		s2, b2 := registerInstance(t, ts, "voxgig-solardemo", up.ts.URL)
		grant2, _ := b2["grant"].(string)
		if resp := forward(t, ts, s2, map[string]string{"Station-Grant": grant2}, authed()); resp.StatusCode != http.StatusOK {
			t.Fatalf("forward after re-registering = %d, want 200", resp.StatusCode)
		}
	})
}

// TestPolicyModeBlock: `block` is the per-plugin kill switch, and the
// proxy loads the authoritative profile - so the proxy is the seam that
// must enforce it. The library checks it too, but a client that
// bypasses or predates that check, or that speaks to /v1/forward
// directly, must still send nothing.
func TestPolicyModeBlock(t *testing.T) {
	up := newUpstream(t)
	text := fmt.Sprintf(`{"station":1,"profiles":{"default":{
	  "secrets":{"providers":[{"kind":"memory","values":{"VOXGIG_SOLARDEMO_APIKEY":%q}}]},
	  "sdk":{"voxgig-solardemo":{"resolve":"proxy","capture":"meta",
	    "policy":{"hosts":["127.0.0.1"],"mode":"block"},"agent":{"write":true}}}}}}`, testSecret)
	cfgPath := filepath.Join(t.TempDir(), "station.json")
	if err := os.WriteFile(cfgPath, []byte(text), 0o600); err != nil {
		t.Fatal(err)
	}
	ts, _ := newTestProxyServer(t, func(c *Config) {
		c.StationConfigPath = cfgPath
		c.AgentWrite = true
	})
	if resp := call(t, ts, http.MethodPost, "/v1/approve/voxgig-solardemo", "", nil, ""); resp.StatusCode != http.StatusOK {
		t.Fatalf("approve: %d", resp.StatusCode)
	}
	session := registerDescriptor(t, ts, "voxgig-solardemo", fullDescriptor(up.ts.URL))

	t.Run("the data plane refuses, to an allowlisted host", func(t *testing.T) {
		before := up.count()
		resp := forward(t, ts, session, nil,
			envelope(t, up.ts.URL+"/planet", "GET", nil, ""))
		if resp.StatusCode != http.StatusForbidden {
			t.Fatalf("blocked forward = %d, want 403", resp.StatusCode)
		}
		if got := errCode(t, resp); got != CodeBlocked {
			t.Errorf("code = %q, want %q", got, CodeBlocked)
		}
		if up.count() != before {
			t.Error("a blocked instance still reached the upstream")
		}
	})

	t.Run("the agent surface refuses too", func(t *testing.T) {
		before := up.count()
		payload, isErr := agentTool(t, ts, "station_call", map[string]any{
			"plugin": "voxgig-solardemo", "entity": "planet", "op": "list",
		})
		code, _ := toolErrCode(t, payload)
		if !isErr || code != CodeBlocked {
			t.Fatalf("isErr=%v code=%q, want %q (MCP calls are egress too)",
				isErr, code, CodeBlocked)
		}
		if up.count() != before {
			t.Error("a blocked instance still reached the upstream through station_call")
		}
	})

	t.Run("the policy view carries the mode", func(t *testing.T) {
		view := decode(t, call(t, ts, http.MethodGet, "/v1/policy/voxgig-solardemo", "", nil, ""))
		if view["mode"] != "block" {
			t.Errorf("policy view mode = %v, want block", view["mode"])
		}
	})
}

// TestPolicyModeLiveDefault: an entry that declares no mode is `live`,
// and the kill switch does not fire for it.
func TestPolicyModeLiveDefault(t *testing.T) {
	up := newUpstream(t)
	cfgPath := stationJSONFor(t, `"127.0.0.1"`, "proxy", "meta")
	ts, _ := newTestProxyServer(t, func(c *Config) {
		c.StationConfigPath = cfgPath
	})
	session, _ := registerInstance(t, ts, "voxgig-solardemo", up.ts.URL)
	if resp := forward(t, ts, session, nil, envelope(t, up.ts.URL+"/live", "GET", nil, "")); resp.StatusCode != http.StatusOK {
		t.Fatalf("unblocked forward = %d, want 200", resp.StatusCode)
	}
	view := decode(t, call(t, ts, http.MethodGet, "/v1/policy/voxgig-solardemo", "", nil, ""))
	if view["mode"] != "live" {
		t.Errorf("policy view mode = %v, want live", view["mode"])
	}
}
