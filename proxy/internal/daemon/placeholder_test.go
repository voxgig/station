package daemon

import (
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"
)

const acmeKey = "acme-prod-key"

// acmeStation writes a profile whose acme$prod resolves as resolve says,
// beside the instances extra declares.
func acmeStation(t *testing.T, resolve string, extra string) string {
	t.Helper()
	text := fmt.Sprintf(`{"station":1,"profiles":{"default":{
	  "secrets":{"providers":[{"kind":"memory","values":{"ACME_PROD_APIKEY":%q}}]},
	  "sdk":{"acme$prod":{"resolve":%q,"capture":"full","policy":{"hosts":["127.0.0.1"]}}%s}}}}`,
		acmeKey, resolve, extra)
	path := filepath.Join(t.TempDir(), "station.json")
	if err := os.WriteFile(path, []byte(text), 0o600); err != nil {
		t.Fatal(err)
	}
	return path
}

// registerAcme registers instance with an API key descriptor for base and
// returns the session and the grant its binding carries.
func registerAcme(t *testing.T, ts *httptest.Server, instance string, base string) (string, string) {
	t.Helper()
	desc := fmt.Sprintf(`{"station":1,"name":"acme","slug":"acme","base":%q,
	  "auth":{"active":true,"prefix":"Bearer","kind":"apikey"},
	  "entities":{"thing":{"fields":{},"ops":{"list":{"points":[{"method":"GET","path":"/thing"}]}}}}}`, base)
	body := fmt.Sprintf(`{"descriptor":%s,"process":{"pid":7,"lang":"go","app":"placeholder-test"},"instance":%q}`,
		desc, instance)
	resp := call(t, ts, http.MethodPost, "/v1/register", body, nil, "")
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("register %s: %d", instance, resp.StatusCode)
	}
	m := decode(t, resp)
	session, _ := m["session"].(string)
	binding, _ := m["binding"].(map[string]any)
	grant, _ := binding["grant"].(string)
	return session, grant
}

func approveRef(t *testing.T, ts *httptest.Server, ref string) {
	t.Helper()
	if resp := call(t, ts, http.MethodPost, "/v1/approve/"+ref, "", nil, ""); resp.StatusCode != http.StatusOK {
		t.Fatalf("approve %s: %d", ref, resp.StatusCode)
	}
}

// queryParam is a parameter's value as the upstream received its bytes.
func queryParam(rawQuery string, name string) string {
	for _, pair := range strings.Split(rawQuery, "&") {
		if value, found := strings.CutPrefix(pair, name+"="); found {
			return value
		}
	}
	return ""
}

// The grant's value, or the library's under R1, goes into the instance's
// own placeholder and a create() clone's. Any other goes upstream as sent:
// a sibling's would act as the wrong account. A clone puts its placeholder
// in every place, as the library does; a held case keeps the instance's own
// in the credential's place, so that the forward still goes.
func TestForwardSwapsOnlyItsOwnPlaceholders(t *testing.T) {
	const declared = `,"acme$spare":{"policy":{"hosts":["127.0.0.1"]}},"acme$7":{"policy":{"hosts":["127.0.0.1"]}}`
	cases := []struct {
		name, probe, extra, approve string
		swapped                     bool
	}{
		{"the clone acme$1 is swapped", "acme$1", declared, "", true},
		{"a declared acme$spare is held", "acme$spare", declared, "", false},
		{"an undeclared acme$spare is held", "acme$spare", "", "", false},
		{"a declared acme$7 is held", "acme$7", declared, "", false},
		{"an approved acme$7 is held", "acme$7", "", "acme$7", false},
		{"another api's placeholder is held", "other", declared, "", false},
	}
	for _, rung := range []string{"R1", "R2"} {
		for _, c := range cases {
			t.Run(rung+": "+c.name, func(t *testing.T) {
				up := newUpstream(t)
				resolve := map[string]string{"R1": "library", "R2": "proxy"}[rung]
				ts := newTestProxy(t, func(cfg *Config) { cfg.StationConfigPath = acmeStation(t, resolve, c.extra) })
				if c.approve != "" {
					registerAcme(t, ts, c.approve, up.ts.URL)
					approveRef(t, ts, c.approve)
				}

				probe, own := placeholderFor(c.probe), placeholderFor("acme$prod")
				if c.swapped {
					own = probe
				}
				headers := map[string]any{"X-Probe": probe}
				query := "probe=" + encodeQueryValue(probe)
				hdr := map[string]string{}
				value := acmeKey
				if rung == "R2" {
					approveRef(t, ts, "acme$prod")
					headers["Authorization"] = "Bearer " + own
				} else {
					value = "r1-key"
					hdr["Station-Credential"] = value
					query += "&token=" + encodeQueryValue(own)
				}
				session, grant := registerAcme(t, ts, "acme$prod", up.ts.URL)
				if rung == "R2" {
					hdr["Station-Grant"] = grant
				}

				resp := forward(t, ts, session, hdr, envelope(t, up.ts.URL+"/thing?"+query, "GET", headers, ""))
				if got := resp.Header.Get("Station-Status"); got != "200" {
					t.Fatalf("forward: status %d, Station-Status %q", resp.StatusCode, got)
				}
				got := up.last(t)
				if rung == "R2" && got.Headers.Get("Authorization") != "Bearer "+acmeKey {
					t.Errorf("Authorization = %q, want the instance's value", got.Headers.Get("Authorization"))
				}
				if rung == "R1" && queryParam(got.Query, "token") != value {
					t.Errorf("token = %q, want the instance's value", queryParam(got.Query, "token"))
				}
				wantHeader, wantQuery := probe, encodeQueryValue(probe)
				if c.swapped {
					wantHeader, wantQuery = value, encodeQueryValue(value)
				}
				if h := got.Headers.Get("X-Probe"); h != wantHeader {
					t.Errorf("X-Probe = %q, want %q", h, wantHeader)
				}
				if q := queryParam(got.Query, "probe"); q != wantQuery {
					t.Errorf("probe = %q, want %q", q, wantQuery)
				}
			})
		}
	}
}

// Replay places the credential by the forward's rule.
func TestReplaySwapsOnlyItsOwnPlaceholders(t *testing.T) {
	sibling, clone := "[station:voxgig-solardemo$spare]", "[station:voxgig-solardemo$3]"

	t.Run("a sibling's placeholder is held and a clone's swapped", func(t *testing.T) {
		rig := newReplayRig(t, "proxy", "full", "", fullDescriptor)
		original := rig.forward(t, map[string]string{"Station-Grant": rig.grant},
			envelope(t, rig.up.ts.URL+"/planet?sibling="+encodeQueryValue(sibling)+"&clone="+encodeQueryValue(clone),
				"GET", map[string]any{
					"Authorization": "Bearer [station:voxgig-solardemo]", "X-Sibling": sibling, "X-Clone": clone,
				}, ""))
		if payload, isErr := rig.replay(t, map[string]any{"id": original.ID}); isErr {
			t.Fatalf("replay errored: %v", payload)
		}
		got := rig.up.last(t)
		if got.Headers.Get("X-Sibling") != sibling || queryParam(got.Query, "sibling") != encodeQueryValue(sibling) {
			t.Errorf("the sibling's placeholder went as %q and %q, want it as sent",
				got.Headers.Get("X-Sibling"), queryParam(got.Query, "sibling"))
		}
		if got.Headers.Get("X-Clone") != testSecret || queryParam(got.Query, "clone") != encodeQueryValue(testSecret) {
			t.Errorf("the clone's placeholder went as %q and %q, want the value",
				got.Headers.Get("X-Clone"), queryParam(got.Query, "clone"))
		}
	})

	t.Run("at depth meta a sibling's placeholder names no credential header", func(t *testing.T) {
		rig := newReplayRig(t, "proxy", "meta", "", fullDescriptor)
		original := rig.forward(t, map[string]string{"Station-Grant": rig.grant},
			envelope(t, rig.up.ts.URL+"/planet", "GET", map[string]any{
				"Authorization": "Bearer [station:voxgig-solardemo]", "X-Key": sibling,
			}, ""))
		if !reflect.DeepEqual(original.CredentialHeaders, []string{"Authorization"}) {
			t.Fatalf("credential headers = %v, want Authorization alone", original.CredentialHeaders)
		}
		if payload, isErr := rig.replay(t, map[string]any{"id": original.ID}); isErr {
			t.Fatalf("replay errored: %v", payload)
		}
		got := rig.up.last(t)
		if got.Headers.Get("Authorization") != "Bearer "+testSecret || got.Headers.Get("X-Key") != "" {
			t.Errorf("upstream headers = %v, want the credential alone", got.Headers)
		}
	})
}
