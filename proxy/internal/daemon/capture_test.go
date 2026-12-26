package daemon

import (
	"encoding/base64"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"net/url"
	"regexp"
	"slices"
	"strings"
	"testing"
)

// --- §8.5/§15: capture redaction, replayability, truncation ------------

// TestCaptureScrubInjected: after an R2-injected exchange where the
// upstream echoes the credential back (the §7 caveat: a 401 diagnostic,
// a token exchange), the secret bytes appear NOWHERE in the capture
// store - not in headers, not in bodies, not anywhere.
func TestCaptureScrubInjected(t *testing.T) {
	up := newUpstream(t)
	cfgPath := stationJSONFor(t, `"127.0.0.1"`, "proxy", "full")
	ts, srv := newTestProxyServer(t, func(c *Config) {
		c.StationConfigPath = cfgPath
	})
	if resp := call(t, ts, http.MethodPost, "/v1/approve/voxgig-solardemo", "", nil, ""); resp.StatusCode != http.StatusOK {
		t.Fatalf("approve: %d", resp.StatusCode)
	}
	session, binding := registerInstance(t, ts, "voxgig-solardemo", up.ts.URL)
	grant := binding["grant"].(string)

	up.respond = func(w http.ResponseWriter, r *http.Request) {
		// A hostile-ish upstream echoing the injected credential in a
		// header and the body.
		w.Header().Set("X-Echo", "seen: "+testSecret)
		w.Header().Add("Set-Cookie", "auth="+testSecret)
		w.WriteHeader(http.StatusUnauthorized)
		fmt.Fprintf(w, `{"diagnostic":"bad key %s"}`, testSecret)
	}
	resp := forward(t, ts, session, map[string]string{"Station-Grant": grant},
		envelope(t, up.ts.URL+"/echo", "GET", map[string]any{
			"Authorization": "Bearer [station:voxgig-solardemo]",
		}, ""))
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("forward status = %d", resp.StatusCode)
	}

	dump := srv.captures.DumpForScan()
	if strings.Contains(dump, testSecret) {
		t.Fatal("the injected secret appears in the capture store")
	}
	if !strings.Contains(dump, redactedMarker) {
		t.Error("expected redaction markers in the capture store")
	}

	entries := srv.captures.Snapshot()
	last := entries[len(entries)-1]
	if last.Depth != "full" || last.Degraded {
		t.Errorf("depth = %q degraded=%v, want full/false (proxy can scrub its own injection)", last.Depth, last.Degraded)
	}
	if got := last.ReqHeaders["Authorization"]; len(got) != 1 || got[0] != redactedMarker {
		t.Errorf("captured Authorization = %v, want [%s]", got, redactedMarker)
	}
	if !strings.Contains(last.ResBody, redactedMarker) {
		t.Errorf("captured response body should carry the redaction marker: %q", last.ResBody)
	}
	// No request body, redaction touched only headers/response: the
	// capture stays replayable (§8.5's auth-header exception).
	if !last.Replayable {
		t.Errorf("replayable = false (%s), want true", last.Reason)
	}
	if last.Status != 401 {
		t.Errorf("captured status = %d, want 401", last.Status)
	}
}

// TestCaptureScrubStationRedact: the §15 R1-attached case - the LIBRARY
// resolved the credential and named its envelope header in
// Station-Redact; the proxy scrubs it from the capture (headers AND an
// upstream body echo) while holding it only transiently.
func TestCaptureScrubStationRedact(t *testing.T) {
	const libSecret = "sk-lib-resolved-42"
	up := newUpstream(t)
	cfgPath := stationJSONFor(t, `"127.0.0.1"`, "library", "full")
	ts, srv := newTestProxyServer(t, func(c *Config) {
		c.StationConfigPath = cfgPath
	})
	session, _ := registerInstance(t, ts, "voxgig-solardemo", up.ts.URL)

	up.respond = func(w http.ResponseWriter, r *http.Request) {
		fmt.Fprintf(w, "echo %s back", libSecret)
	}
	resp := forward(t, ts, session,
		map[string]string{"Station-Redact": "Authorization"},
		envelope(t, up.ts.URL+"/lib", "GET", map[string]any{
			"Authorization": "Bearer " + libSecret,
		}, ""))
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("forward status = %d", resp.StatusCode)
	}

	dump := srv.captures.DumpForScan()
	if strings.Contains(dump, libSecret) {
		t.Fatal("the library-resolved secret appears in the capture store")
	}

	entries := srv.captures.Snapshot()
	last := entries[len(entries)-1]
	if last.Degraded || last.Depth != "full" {
		t.Errorf("marked exchange should capture at full, got depth=%q degraded=%v", last.Depth, last.Degraded)
	}
	if !strings.Contains(last.ResBody, redactedMarker) {
		t.Errorf("response body echo not scrubbed: %q", last.ResBody)
	}
	// Redacted AUTH HEADERS are the exception (§8.5): replay restores
	// them through the credential path, so this capture is replayable.
	if !last.Replayable {
		t.Errorf("replayable = false (%s), want true - header redaction is the exception", last.Reason)
	}

	// A scheme with no key after it leaves nothing to scrub.
	forward(t, ts, session, map[string]string{"Station-Redact": "Authorization"},
		envelope(t, up.ts.URL+"/lib?type=Bearer", "GET", map[string]any{"Authorization": "Bearer "}, ""))
	if bare := srv.captures.Snapshot()[1]; !bare.Replayable || !strings.HasSuffix(bare.ReqURL, "?type=Bearer") {
		t.Errorf("replayable = %v, URL %s", bare.Replayable, bare.ReqURL)
	}

	// And the value was held transiently: it never joined the broker's
	// persistent scrub set (§15: discarded unwritten after the exchange).
	for _, v := range srv.broker.heldValues() {
		if strings.Contains(v, libSecret) {
			t.Error("Station-Redact value leaked into the persistent broker set")
		}
	}
}

// TestCaptureReplayableBodyScrub: redaction that replaces REQUEST-body
// bytes makes the capture non-replayable (§8.5).
func TestCaptureReplayableBodyScrub(t *testing.T) {
	const libSecret = "sk-in-the-body-7"
	up := newUpstream(t)
	cfgPath := stationJSONFor(t, `"127.0.0.1"`, "library", "full")
	ts, srv := newTestProxyServer(t, func(c *Config) {
		c.StationConfigPath = cfgPath
	})
	session, _ := registerInstance(t, ts, "voxgig-solardemo", up.ts.URL)

	resp := forward(t, ts, session,
		map[string]string{"Station-Redact": "Authorization"},
		envelope(t, up.ts.URL+"/token", "POST", map[string]any{
			"Authorization": "Bearer " + libSecret,
		}, `grant_type=refresh&token=`+libSecret))
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("forward status = %d", resp.StatusCode)
	}

	entries := srv.captures.Snapshot()
	last := entries[len(entries)-1]
	if strings.Contains(last.ReqBody, libSecret) {
		t.Fatal("request body kept the secret")
	}
	if last.Replayable {
		t.Error("replayable = true, want false: redaction replaced request-body bytes")
	}
	if !strings.Contains(last.Reason, "redaction") {
		t.Errorf("reason = %q, want a redaction reason", last.Reason)
	}
}

func TestCaptureTruncation(t *testing.T) {
	up := newUpstream(t)
	cfgPath := stationJSONFor(t, `"127.0.0.1"`, "library", "full")
	ts, srv := newTestProxyServer(t, func(c *Config) {
		c.StationConfigPath = cfgPath
		c.CaptureBodyLimit = 16
	})
	session, _ := registerInstance(t, ts, "voxgig-solardemo", up.ts.URL)
	up.respond = func(w http.ResponseWriter, r *http.Request) {
		fmt.Fprint(w, strings.Repeat("R", 40))
	}

	t.Run("request body truncated", func(t *testing.T) {
		resp := forward(t, ts, session, nil,
			envelope(t, up.ts.URL+"/big", "POST", nil, strings.Repeat("Q", 40)))
		if resp.StatusCode != http.StatusOK {
			t.Fatalf("forward status = %d", resp.StatusCode)
		}
		entries := srv.captures.Snapshot()
		last := entries[len(entries)-1]
		if !last.ReqTruncated || len(last.ReqBody) != 16 {
			t.Errorf("req: truncated=%v len=%d, want true/16", last.ReqTruncated, len(last.ReqBody))
		}
		if last.ReqBodyBytes != 40 {
			t.Errorf("reqBodyBytes = %d, want the true size 40", last.ReqBodyBytes)
		}
		if !last.ResTruncated || len(last.ResBody) != 16 || last.ResBodyBytes != 40 {
			t.Errorf("res: truncated=%v len=%d bytes=%d, want true/16/40",
				last.ResTruncated, len(last.ResBody), last.ResBodyBytes)
		}
		if last.Replayable {
			t.Error("truncated request body must not be replayable")
		}
	})

	t.Run("response truncation alone stays replayable", func(t *testing.T) {
		resp := forward(t, ts, session, nil, envelope(t, up.ts.URL+"/get", "GET", nil, ""))
		if resp.StatusCode != http.StatusOK {
			t.Fatalf("forward status = %d", resp.StatusCode)
		}
		entries := srv.captures.Snapshot()
		last := entries[len(entries)-1]
		if !last.ResTruncated {
			t.Error("response should be truncated")
		}
		if !last.Replayable {
			t.Errorf("replayable = false (%s), want true - replay re-issues the request, not the response", last.Reason)
		}
	})
}

// TestCaptureDegrade: §15's missing-marker rule - a real credential in a
// redact-list envelope header, unnamed by Station-Redact and not this
// exchange's injection, means the proxy cannot scrub bodies; capture
// degrades full -> headers and says so.
func TestCaptureDegrade(t *testing.T) {
	const unmarked = "sk-unmarked-99"
	up := newUpstream(t)
	cfgPath := stationJSONFor(t, `"127.0.0.1"`, "library", "full")
	ts, srv := newTestProxyServer(t, func(c *Config) {
		c.StationConfigPath = cfgPath
	})
	session, _ := registerInstance(t, ts, "voxgig-solardemo", up.ts.URL)
	up.respond = func(w http.ResponseWriter, r *http.Request) {
		fmt.Fprintf(w, "leaky echo %s", unmarked)
	}

	resp := forward(t, ts, session, nil, // no Station-Redact marker
		envelope(t, up.ts.URL+"/old-lib", "POST", map[string]any{
			"Authorization": "Bearer " + unmarked,
		}, "some request body"))
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("forward status = %d", resp.StatusCode)
	}

	entries := srv.captures.Snapshot()
	last := entries[len(entries)-1]
	if last.Depth != "headers" || !last.Degraded {
		t.Fatalf("depth=%q degraded=%v, want headers/true", last.Depth, last.Degraded)
	}
	if last.ReqBody != "" || last.ResBody != "" {
		t.Error("degraded capture must not store bodies")
	}
	if strings.Contains(srv.captures.DumpForScan(), unmarked) {
		t.Fatal("unmarked credential leaked into the capture store")
	}
	st := decode(t, call(t, ts, http.MethodGet, "/v1/status", "", nil, ""))
	if got := st["captures"].(map[string]any)["degraded"].(float64); got != 1 {
		t.Errorf("status captures.degraded = %v, want 1", got)
	}
}

// registerWithAuth registers voxgig-solardemo with a descriptor whose auth
// block is given, and answers the session and its grant, if any.
func registerWithAuth(t *testing.T, ts *httptest.Server, base string, auth string) (string, string) {
	t.Helper()
	if auth == "" {
		auth = "null"
	}
	resp := call(t, ts, http.MethodPost, "/v1/register", fmt.Sprintf(
		`{"descriptor":{"station":1,"name":"Solardemo","slug":"voxgig-solardemo","base":%q,"auth":%s},`+
			`"process":{"pid":7,"lang":"go","app":"t"},"instance":"voxgig-solardemo"}`, base, auth), nil, "")
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("register: status %d", resp.StatusCode)
	}
	m := decode(t, resp)
	grant, _ := m["binding"].(map[string]any)["grant"].(string)
	return m["session"].(string), grant
}

// A header where the descriptor puts the credential names one only where the
// request holds a value there: another instance's placeholder is not.
func TestCredentialHeaderNames(t *testing.T) {
	x := &exchange{auth: &mcpAuth{Active: true, Name: "X-Acme-Key"}}
	takes := takesPlaceholder("acme", func(string) bool { return true })
	for value, want := range map[string][]string{
		"k7":              {"X-Acme-Key"},
		"[station:acme]":  {"X-Acme-Key"},
		"[station:other]": nil,
		"":                nil,
	} {
		headers := http.Header{"X-Acme-Key": {value}, "X-Trace": {"t1"}}
		if got := x.credentialHeaderNames(headers, takes); !slices.Equal(got, want) {
			t.Errorf("%q: got %v, want %v", value, got, want)
		}
	}
}

// §15: a capture keeps no credential its own request carries, wherever the
// SDK or the library put it and however the upstream echoes it, at any depth.
func TestCaptureScrubsTheRequestsOwnCredential(t *testing.T) {
	const key = "sk+own/77=="
	const quoted = `open "sesame", {77}`
	const token = "0f1e2d3c4b5a6978"
	const account = "AC0f1e2d3c4b5a69"
	const address = "jane.doe77@example.com"
	shop := url.QueryEscape("ショッピングセンターニュータウン")
	base := func(pair string) string { return base64.StdEncoding.EncodeToString([]byte(pair)) }
	basic := func(pair string) map[string]any { return map[string]any{"Authorization": "Basic " + base(pair)} }
	bare := func(v any) string {
		text, err := json.Marshal(v)
		if err != nil {
			t.Fatal(err)
		}
		return string(text)
	}
	lowerHex := regexp.MustCompile("%..")
	acmeQuery := `{"active":true,"in":"query","name":"acme"}`
	sidCookie := `{"active":true,"in":"cookie","name":"sid"}`
	for _, tc := range []struct {
		name    string
		auth    string
		resolve string
		redact  string
		pair    string
		query   string
		headers map[string]any
		body    string
		secrets []string
		stays   string
		whole   bool
	}{
		{name: "a listed header", headers: map[string]any{"Authorization": "Bearer " + key}},
		{name: "a listed header under a grant", resolve: "proxy",
			headers: map[string]any{"Authorization": "Bearer " + key}},
		{name: "a key with a space after it", headers: map[string]any{"X-Api-Key": key + " "}},
		{name: "a key after two spaces", headers: map[string]any{"Authorization": "Bearer  " + key}},
		{name: "a key after a second scheme", headers: map[string]any{"Authorization": "Bearer Bearer " + key}},
		{name: "a key that holds a colon", headers: map[string]any{"Authorization": "DeepL-Auth-Key " + key + ":fx"},
			secrets: []string{key + ":fx"}},
		{name: "a key with percent signs", headers: map[string]any{"X-Api-Key": "a7%4f%2Cz9"}, secrets: []string{"a7%4f%2Cz9"}},
		{name: "a marked one", redact: "Authorization", whole: true, headers: map[string]any{"Authorization": "Bearer " + key + " "}},
		{name: "a short marked one", redact: "Authorization", whole: true,
			headers: map[string]any{"Authorization": "Bearer k7 "}, secrets: []string{"k7"}},
		{name: "a key after its name", headers: map[string]any{"Authorization": `Token token="` + key + `"`}},
		{name: "a marked one after its name", redact: "Authorization", whole: true,
			headers: map[string]any{"Authorization": "key=" + key}},
		{name: "a key of words after its name", headers: map[string]any{"Authorization": `key="open sesame 77"`},
			secrets: []string{"open sesame 77"}},
		{name: "a key after its user", stays: "page=2", headers: map[string]any{"X-Api-Key": "page:" + key}},
		{name: "a key of digits after its user", stays: "page=2", headers: map[string]any{"X-Api-Key": "page:" + token},
			secrets: []string{token}},
		{name: "a key among parameters", stays: "of=" + account, headers: map[string]any{
			"Authorization": `MediaBrowser Client="Acme", DeviceId="` + account + `", Token="` + key + `"`}},
		{name: "one among them with no space between", stays: "of=" + address, headers: map[string]any{
			"Authorization": `Token token="` + key + `",email="` + address + `"`}},
		{name: "one among them with no scheme before", stays: "of=" + address, headers: map[string]any{
			"X-Api-Key": `token="` + key + `", email="` + address + `"`}},
		{name: "one before a semicolon", stays: "of=" + address, headers: map[string]any{
			"Authorization": "Token token=" + key + "; email=" + address}},
		{name: "one before a name of two words", stays: "of=Lovelace-20261226", headers: map[string]any{
			"Authorization": "Token token=" + key + "; user=Ada Lovelace-20261226"}},
		{name: "one after a colon", stays: "of=" + address, headers: map[string]any{
			"Authorization": "Token token:" + key + ", email:" + address}},
		{name: "a marked one among them", redact: "Authorization", whole: true, headers: map[string]any{
			"Authorization": `Token token="` + key + `", email="jane@example.com"`}},
		{name: "a list of parameters", stays: "page=2", headers: map[string]any{
			"Authorization": `Digest username="page", realm="api", uri="/p?page=2"`}, secrets: []string{}},
		{name: "a dummy key", stays: "page=2", headers: map[string]any{"Authorization": "Bearer 2"}, secrets: []string{}},
		{name: "a scheme and no key", headers: map[string]any{"Authorization": "Bearer "}, secrets: []string{}},
		{name: "a Basic pair", stays: "page=2", headers: basic("page:" + key), secrets: []string{key, base("page:" + key)}},
		{name: "one after a second scheme", stays: "page=2", headers: map[string]any{
			"Authorization": "Basic Basic " + base("page:"+key)}, secrets: []string{key, base("page:" + key)}},
		{name: "a marked Basic pair", redact: "Authorization", whole: true, stays: "page=2",
			headers: basic("page:" + key), secrets: []string{key, base("page:" + key)}},
		{name: "a Basic pair with the key for a user name", stays: "page=2",
			headers: basic(key + ":2"), secrets: []string{key, base(key + ":2")}},
		{name: "a marked Basic pair with one", redact: "Authorization", whole: true, stays: "page=2",
			headers: basic(key + ":2"), secrets: []string{key, base(key + ":2")}},
		{name: "a Basic pair with some x's for a password", headers: basic(key + ":xxx")},
		{name: "a Basic pair another encoder writes", headers: map[string]any{
			"Authorization": "Basic " + strings.TrimRight(base("me:"+url.QueryEscape(key)), "=")}},
		{name: "a Basic user name", stays: "page=2", headers: basic("page:"), secrets: []string{}},
		{name: "a Basic pair with a word for a password", stays: "of=api_token",
			headers: basic(token + ":api_token"), secrets: []string{token}},
		{name: "a Basic pair with some words for one", headers: basic(token + ":no-password-is-needed"), secrets: []string{token}},
		{name: "a login name and its password", stays: "of=maximilian.mustermann",
			headers: basic("maximilian.mustermann:Sommer2026!"), secrets: []string{"Sommer2026!"}},
		{name: "a login name of 16 or more and a dummy", stays: "of=maximilian.mustermann",
			headers: basic("maximilian.mustermann:test"), secrets: []string{}},
		{name: "a numbered login name and its password", stays: "of=service-account-12",
			headers: basic("service-account-12:Tr0ub4dor+3"), secrets: []string{"Tr0ub4dor+3"}},
		{name: "a numbered login name and a short password", stays: "of=service-account-12",
			headers: basic("service-account-12:1234"), secrets: []string{base("service-account-12:1234")}},
		{name: "a short numbered login name and a dummy", stays: "of=testuser1", headers: basic("testuser1:pass"), secrets: []string{}},
		{name: "two dummies", stays: "of=postgres", headers: basic("postgres:postgres"), secrets: []string{}},
		{name: "a key that was never set", stays: "of=undefined",
			headers: map[string]any{"Authorization": "Bearer undefined"}, secrets: []string{}},
		{name: "a Basic pair of an account and its key", stays: "of=" + account,
			headers: basic(account + ":" + token), secrets: []string{token}},
		{name: "a marked Basic pair of the two", redact: "Authorization", whole: true, stays: "of=" + account,
			headers: basic(account + ":" + token), secrets: []string{token}},
		{name: "a Basic pair of an address and its password", stays: "of=" + address, headers: basic(address + ":" + key)},
		{name: "an address and a dummy", stays: "of=" + address,
			headers: basic(address + ":x"), secrets: []string{base(address + ":x")}},
		{name: "a Basic pair of two words", stays: "of=cats",
			headers: map[string]any{"Authorization": "basic " + base("annie:cats")}, secrets: []string{"annie:cats"}},
		{name: "the descriptor's header", auth: `{"active":true,"prefix":"","name":"X-Acme-Key"}`,
			headers: map[string]any{"x-acme-key": key}},
		{name: "the descriptor's header with a prefix", auth: `{"active":true,"prefix":"Token","name":"X-Acme-Key"}`,
			headers: map[string]any{"X-Acme-Key": "Token " + key}},
		{name: "a key of two words", auth: `{"active":true,"prefix":"Token","name":"X-Acme-Key"}`,
			headers: map[string]any{"X-Acme-Key": "Token open sesame 77"}, secrets: []string{"open sesame 77"}},
		{name: "a short key", auth: `{"active":true,"prefix":"","name":"X-Acme-Key"}`, stays: "page=2",
			headers: map[string]any{"X-Acme-Key": "2"}, secrets: []string{}},
		{name: "a pair before the URL's host", pair: "page:sk+own%2F77==@", stays: "page=2", secrets: []string{key, base("page:" + key)}},
		{name: "one there with the key for a user name", pair: "sk%2Bown%2F77%3D%3D:2@", stays: "page=2",
			secrets: []string{key, base(key + ":2")}},
		{name: "a key alone there", pair: "sk%2Bown%2F77%3D%3D@", stays: "page=2"},
		{name: "a short key there and no password", pair: "k7:@", stays: "page=2", secrets: []string{"k7:"}},
		{name: "a pair of two letters there", pair: "a:b@", stays: "page=2", secrets: []string{"a:b"}},
		{name: "a user name there", pair: "page@", stays: "page=2", secrets: []string{}, whole: true},
		{name: "the descriptor's query parameter", auth: `{"active":true,"in":"query","name":"acme key"}`,
			query: "&acme+key=" + url.QueryEscape(key) + "#top", stays: "page=2&acme+key=" + redactedMarker + "#top"},
		{name: "the same as another encoder writes it", auth: acmeQuery,
			query: "&acme=sk%2bown/77%3d%3d", secrets: []string{key, "sk%2bown/77%3d%3d"}},
		{name: "the second of two query values", auth: acmeQuery,
			query: "&acme=%5Bstation%3Avoxgig-solardemo%5D&acme=" + url.QueryEscape(key)},
		{name: "a parameter whose name differs by case", auth: acmeQuery, query: "&Acme=" + token, secrets: []string{},
			stays: "page=2&Acme=" + token, whole: true},
		{name: "one after a second question mark", auth: acmeQuery, query: "?acme=" + token, secrets: []string{token}},
		{name: "one after a bare hash", auth: acmeQuery, query: "&color=#fff&acme=" + token, secrets: []string{token}},
		{name: "one that holds a question mark", auth: acmeQuery, query: "&acme=open?sesame", secrets: []string{"open?sesame"}},
		{name: "a short one", auth: acmeQuery, query: "&my.acme=2nd&acme=2", secrets: []string{},
			stays: "page=2&my.acme=2nd" + redactedMarker},
		{name: "a word there", auth: acmeQuery, query: "&acme=undefined&of=undefined", secrets: []string{},
			stays: "page=2" + redactedMarker + "&of=undefined"},
		{name: "the descriptor's cookie", auth: sidCookie, headers: map[string]any{"Cookie": `page=2; sid="` + key + `"; b=2`}},
		{name: "a cookie whose name differs by case", auth: sidCookie, stays: "of=2026-12-26",
			headers: map[string]any{"Cookie": "Sid=2026-12-26"}, secrets: []string{}},
		{name: "a short cookie", auth: sidCookie, stays: "page=2", headers: map[string]any{"Cookie": "sid=2; b=2"}, secrets: []string{}},
		{name: "the descriptor's cookie, marked", auth: sidCookie, redact: "cookie", whole: true,
			headers: map[string]any{"Cookie": "page=2; sid=" + key}},
		{name: "a marked cookie the descriptor does not name", redact: "cookie", whole: true,
			headers: map[string]any{"Cookie": "page=2; sid=" + key}, secrets: []string{"sid=" + key}},
		{name: "a cookie beside the proxy's", auth: sidCookie, resolve: "proxy",
			headers: map[string]any{"Cookie": "sid=[station:voxgig-solardemo]; session=" + token}, secrets: []string{token}},
		{name: "a word beside the proxy's", auth: sidCookie, resolve: "proxy", stays: "page=2",
			headers: map[string]any{"Cookie": "sid=[station:voxgig-solardemo]; b=2"}, secrets: []string{}, whole: true},
		{name: "words beside the proxy's", auth: sidCookie, resolve: "proxy", stays: "of=America/Los_Angeles",
			headers: map[string]any{"Cookie": "sid=[station:voxgig-solardemo]; tz=America%2FLos_Angeles"}, secrets: []string{}, whole: true},
		{name: "a cookie nothing names", headers: map[string]any{"Cookie": "page=2; session=s%3a0f1e2d3c4b5a69"},
			secrets: []string{"s:0f1e2d3c4b5a69", "s%3a0f1e2d3c4b5a69"}},
		{name: "one with a bare percent sign", headers: map[string]any{"Cookie": "page=2; session=100%sure-key-0f1e2d"},
			secrets: []string{"100%sure-key-0f1e2d"}},
		{name: "a word nothing names", stays: "of=light-mode-2026", headers: map[string]any{"Cookie": "theme=light-mode-2026"}, secrets: []string{}},
		{name: "a name nothing names", stays: "of=J%C3%BCrgen+M%C3%BCller-L%C3%BCdenscheid",
			headers: map[string]any{"Cookie": "name=J%C3%BCrgen+M%C3%BCller-L%C3%BCdenscheid"}, secrets: []string{}},
		{name: "a short one in percent-encodings", stays: "of=M%C3%BCller+2026",
			headers: map[string]any{"Cookie": "name=M%C3%BCller+2026"}, secrets: []string{}},
		{name: "a word of another script", stays: "of=" + shop, headers: map[string]any{"Cookie": "store=" + shop}, secrets: []string{}},
		{name: "an idempotency key", stays: "of=" + token, headers: map[string]any{"Idempotency-Key": token}, secrets: []string{}, whole: true},
		{name: "a form field", headers: map[string]any{"Content-Type": "application/x-www-form-urlencoded"},
			body: "page=2&client_secret=" + url.QueryEscape(key)},
		{name: "a JSON field", headers: map[string]any{"Content-Type": "application/json"},
			body: `{"page":2,"password":` + bare(quoted) + `}`, secrets: []string{quoted}},
		{name: "a JSON number", headers: map[string]any{"Content-Type": "application/json"},
			body: `{"page":2,"passcode":4711471147}`, secrets: []string{"4711471147"}},
		{name: "a field of a connection string", body: `{"dsn":"Server=db; Password=` + key + `; Database=page"}`},
		{name: "a field with more before its name", headers: map[string]any{"Content-Type": "application/yaml"},
			body: "db-user: page\ndb-password: " + key + "\n"},
		{name: "a word in a body's prose", stays: "of=messages",
			body: `{"content":"{ token: string, secret: messages }"}`, secrets: []string{}},
		{name: "a number in a body's prose", stays: "of=order-20261226-42",
			body: `{"text":"The customer lost the password: order-20261226-42"}`, secrets: []string{}},
		{name: "one after a sentence there", stays: "of=order-20261226-42",
			body: `{"text":"It is lost. Password: order-20261226-42"}`, secrets: []string{}},
		{name: "a number in a body's code", stays: "of=order-20261226-42",
			body: `{"sql":"UPDATE t SET token=order-20261226-42;"}`, secrets: []string{}},
		{name: "a body field too short to scrub", stays: "page=2", body: `{"token":"2"}`, secrets: []string{}},
	} {
		if tc.secrets == nil {
			tc.secrets = []string{key}
		}
		if tc.resolve == "" {
			tc.resolve = "library"
		}
		if strings.HasPrefix(tc.stays, "of=") {
			tc.query = "&" + tc.stays
		}
		for _, depth := range []string{"meta", "headers", "full"} {
			for _, answered := range []bool{true, false} {
				t.Run(fmt.Sprintf("%s at %s, answered %v", tc.name, depth, answered), func(t *testing.T) {
					up := newUpstream(t)
					cfgPath := stationJSONFor(t, `"127.0.0.1"`, tc.resolve, depth)
					ts, srv := newTestProxyServer(t, func(c *Config) { c.StationConfigPath = cfgPath })
					if tc.resolve == "proxy" {
						call(t, ts, http.MethodPost, "/v1/approve/voxgig-solardemo", "", nil, "")
					}
					id, grant := registerWithAuth(t, ts, up.ts.URL, tc.auth)
					forms := func(secret string) []string {
						strict, escaped := encodeQueryValue(secret), strings.Trim(bare(secret), `"`)
						return []string{secret, strict, lowerHex.ReplaceAllStringFunc(strict, strings.ToLower), url.User(secret).String(),
							strings.ReplaceAll(secret, " ", "+"), escaped, strings.ReplaceAll(escaped, "/", `\/`), strings.Trim(bare(escaped), `"`)}
					}
					plain := map[string]string{"X-Request-Id": "r-2", "Www-Authenticate": `Bearer realm="api"`}
					up.respond = func(w http.ResponseWriter, r *http.Request) {
						for name, value := range plain {
							w.Header().Set(name, value)
						}
						for _, secret := range tc.secrets {
							for _, form := range forms(secret) {
								w.Header().Add("X-Echo", "seen "+form)
							}
						}
						fmt.Fprintf(w, "seen %s", strings.Join(tc.secrets, " and "))
					}
					if !answered {
						up.ts.Close()
					}
					sent := map[string]string{"Station-Redact": tc.redact}
					if grant != "" {
						sent["Station-Grant"] = grant
					}
					method := http.MethodGet
					if tc.body != "" {
						method = http.MethodPost
					}
					forward(t, ts, id, sent, envelope(t, strings.Replace(up.ts.URL, "//", "//"+tc.pair, 1)+"/p?page=2"+tc.query,
						method, tc.headers, tc.body))

					entries := srv.captures.Snapshot()
					last := entries[len(entries)-1]
					stored := bare(last) + srv.captures.DumpForScan()
					for _, secret := range tc.secrets {
						for _, form := range append(forms(secret), forms(encodeQueryValue(secret))...) {
							if strings.Contains(stored, form) {
								t.Errorf("the capture holds %s: %s", form, bare(last))
							}
						}
					}
					if len(tc.secrets) > 0 && tc.pair != "" && strings.Contains(stored, tc.pair) {
						t.Errorf("the capture holds %s: %s", tc.pair, bare(last))
					}
					want := depth
					if depth == "full" && !tc.whole {
						want = "headers"
					}
					if last.Depth != want || last.Degraded != (want != depth) {
						t.Errorf("depth = %q, degraded = %v, want %q, %v", last.Depth, last.Degraded, want, want != depth)
					}
					var named []string
					for name := range tc.headers {
						if name == "Content-Type" {
							continue
						}
						if depth == "meta" && !isOneTimeHeader(name) {
							named = append(named, http.CanonicalHeaderKey(name))
						}
						if got := http.Header(last.ReqHeaders).Values(name); depth != "meta" && !slices.Equal(got, []string{redactedMarker}) {
							t.Errorf("%s = %q, want it redacted", name, got)
						}
					}
					if !slices.Equal(last.CredentialHeaders, named) {
						t.Errorf("credential headers = %v, want %v", last.CredentialHeaders, named)
					}
					kept := []string{last.ReqURL}
					if !answered {
						kept = append(kept, last.Reason)
					}
					for _, text := range kept {
						if !strings.Contains(text, tc.stays) {
							t.Errorf("the scrub took more than the credential from %s", text)
						}
					}
					lossy := strings.Contains(last.ReqURL, redactedMarker)
					if answered && tc.body == "" && (last.Replayable == lossy || lossy != (last.Reason == lossyURL)) {
						t.Errorf("replayable = %v, reason %q, URL %s", last.Replayable, last.Reason, last.ReqURL)
					}
					if answered && depth != "meta" {
						for name, value := range plain {
							if got := last.ResHeaders[name][0]; got != value {
								t.Errorf("the scrub took more than the credential from %s, %q", name, got)
							}
						}
						for _, echo := range last.ResHeaders["X-Echo"] {
							if echo != "seen "+redactedMarker {
								t.Errorf("the scrub took less than the credential from %q", echo)
							}
						}
					}
				})
			}
		}
	}
}

// §8.5: a header the scrub changed is no auth header, so no replay restores it.
func TestCaptureReplayableHeaderScrub(t *testing.T) {
	const key = "0f1e2d3c4b5a6978"
	up := newUpstream(t)
	cfgPath := stationJSONFor(t, `"127.0.0.1"`, "library", "headers")
	ts, srv := newTestProxyServer(t, func(c *Config) { c.StationConfigPath = cfgPath })
	id, _ := registerWithAuth(t, ts, up.ts.URL, "")
	const lossy = "its X-Trace header was redacted at capture"
	for _, tc := range []struct{ trace, redact, want string }{
		{"r-1", "", ""}, {key, "", lossy}, {"for " + key, "", lossy}, {key, "X-Trace", ""},
	} {
		headers := map[string]any{"Authorization": "Bearer " + key, "X-Trace": tc.trace}
		forward(t, ts, id, map[string]string{"Station-Redact": tc.redact}, envelope(t, up.ts.URL+"/p", http.MethodGet, headers, ""))
		entries := srv.captures.Snapshot()
		if last := entries[len(entries)-1]; last.Reason != tc.want || last.Replayable != (tc.want == "") {
			t.Errorf("%+v: replayable = %v, reason %q", tc, last.Replayable, last.Reason)
		}
	}
}

// --- §8.5: LRU bounds ---------------------------------------------------

func TestCaptureStoreEntryBound(t *testing.T) {
	cs := NewCaptureStore(3, 1<<30)
	for i := 0; i < 5; i++ {
		cs.Add(&CaptureEntry{ReqMethod: "GET", ReqURL: fmt.Sprintf("http://x/%d", i)})
	}
	st := cs.Stats()
	if st.Entries != 3 || st.Evicted != 2 || st.Total != 5 {
		t.Fatalf("stats = %+v, want entries 3 evicted 2 total 5", st)
	}
	snap := cs.Snapshot()
	if snap[0].ReqURL != "http://x/2" || snap[2].ReqURL != "http://x/4" {
		t.Errorf("oldest-first eviction broken: %s .. %s", snap[0].ReqURL, snap[2].ReqURL)
	}
}

const stampLen = len("2026-01-01T00:00:00.000Z")

func TestCaptureStoreByteBound(t *testing.T) {
	entry := func() *CaptureEntry {
		return &CaptureEntry{ReqBody: strings.Repeat("b", 172-stampLen)}
	}
	cs := NewCaptureStore(100, 700)
	cs.Add(entry())
	cs.Add(entry())
	if st := cs.Stats(); st.Entries != 2 || st.Bytes != 600 || st.Evicted != 0 {
		t.Fatalf("pre-overflow stats = %+v", st)
	}
	cs.Add(entry()) // 900 > 700: evict oldest
	st := cs.Stats()
	if st.Entries != 2 || st.Bytes != 600 || st.Evicted != 1 {
		t.Fatalf("post-overflow stats = %+v, want entries 2 bytes 600 evicted 1", st)
	}
}

func TestCaptureAccountingCountsMetadata(t *testing.T) {
	t.Run("every retained string is charged", func(t *testing.T) {
		e := &CaptureEntry{
			T: "2026-08-24T09:00:00Z", Session: "sess-1",
			Plugin: "voxgig-solardemo", Corr: "corr-1",
			Depth: "full", ReqMethod: "POST",
		}
		want := int64(128 + len(e.T) + len(e.Session) + len(e.Plugin) +
			len(e.Corr) + len(e.Depth) + len(e.ReqMethod))
		if got := e.accounting(); got != want {
			t.Errorf("accounting = %d, want %d (the metadata strings are retained, so they count)",
				got, want)
		}
	})

	t.Run("a large corr is bounded like a body", func(t *testing.T) {
		entry := func() *CaptureEntry { return &CaptureEntry{Corr: strings.Repeat("c", 172-stampLen)} }
		cs := NewCaptureStore(100, 700)
		cs.Add(entry())
		cs.Add(entry())
		if st := cs.Stats(); st.Entries != 2 || st.Bytes != 600 || st.Evicted != 0 {
			t.Fatalf("pre-overflow stats = %+v, want entries 2 bytes 600 evicted 0", st)
		}
		cs.Add(entry())
		st := cs.Stats()
		if st.Entries != 2 || st.Bytes != 600 || st.Evicted != 1 {
			t.Fatalf("post-overflow stats = %+v, want entries 2 bytes 600 evicted 1 - "+
				"the advertised bound must be the one enforced", st)
		}
	})
}

func TestCaptureDegradeBodyCredential(t *testing.T) {
	const bodyOnly = "sk-body-only-31"
	up := newUpstream(t)
	cfgPath := stationJSONFor(t, `"127.0.0.1"`, "library", "full")
	ts, srv := newTestProxyServer(t, func(c *Config) {
		c.StationConfigPath = cfgPath
	})
	session, _ := registerInstance(t, ts, "voxgig-solardemo", up.ts.URL)

	t.Run("a body-only credential degrades the capture", func(t *testing.T) {
		up.respond = func(w http.ResponseWriter, r *http.Request) {
			// The exchange's whole point: the response mints another one.
			fmt.Fprintf(w, `{"access_token":"minted-%s"}`, bodyOnly)
		}
		// No Station-Redact: nothing names the body, and no header
		// carries a credential for the header rule to catch.
		resp := forward(t, ts, session, nil,
			envelope(t, up.ts.URL+"/oauth/token", "POST", map[string]any{
				"Content-Type": "application/x-www-form-urlencoded",
			}, "grant_type=client_credentials&client_id=app&client_secret="+bodyOnly))
		if resp.StatusCode != http.StatusOK {
			t.Fatalf("forward status = %d", resp.StatusCode)
		}

		entries := srv.captures.Snapshot()
		last := entries[len(entries)-1]
		if last.Depth != "headers" || !last.Degraded {
			t.Fatalf("depth=%q degraded=%v, want headers/true", last.Depth, last.Degraded)
		}
		if last.ReqBody != "" || last.ResBody != "" {
			t.Error("a degraded capture must not store bodies")
		}
		if strings.Contains(srv.captures.DumpForScan(), bodyOnly) {
			t.Fatal("the body-only credential entered the capture store")
		}
	})

	t.Run("a credential in a body of bytes degrades it too", func(t *testing.T) {
		up.respond = func(w http.ResponseWriter, r *http.Request) {
			up.mu.Lock()
			sent := up.reqs[len(up.reqs)-1].Body
			up.mu.Unlock()
			fmt.Fprintf(w, "rejected: %s", sent)
		}
		// Latin-1 is not UTF-8, so this form post travels as bytes.
		latin1 := "name=Jos\xe9&password=" + bodyOnly
		env := fmt.Sprintf(`{"url":%q,"method":"POST","headers":{"Content-Type":%q},"body":{"base64":%q}}`,
			up.ts.URL+"/signup", "application/x-www-form-urlencoded; charset=iso-8859-1",
			base64.StdEncoding.EncodeToString([]byte(latin1)))
		resp := forward(t, ts, session, nil, env)
		if resp.StatusCode != http.StatusOK {
			t.Fatalf("forward status = %d", resp.StatusCode)
		}

		entries := srv.captures.Snapshot()
		last := entries[len(entries)-1]
		if !last.ReqBinary {
			t.Fatal("the body did not travel as bytes")
		}
		if last.Depth != "headers" || !last.Degraded {
			t.Errorf("depth=%q degraded=%v, want headers/true", last.Depth, last.Degraded)
		}
		if strings.Contains(srv.captures.DumpForScan(), bodyOnly) {
			t.Fatal("the credential echoed from a body of bytes entered the capture store")
		}
	})

	t.Run("an ordinary body still captures at full", func(t *testing.T) {
		up.respond = nil
		resp := forward(t, ts, session, nil,
			envelope(t, up.ts.URL+"/planet", "POST", nil, `{"name":"pluto","mass":1}`))
		if resp.StatusCode != http.StatusOK {
			t.Fatalf("forward status = %d", resp.StatusCode)
		}
		entries := srv.captures.Snapshot()
		last := entries[len(entries)-1]
		if last.Depth != "full" || last.Degraded {
			t.Errorf("depth=%q degraded=%v, want full/false", last.Depth, last.Degraded)
		}
		if !strings.Contains(last.ReqBody, "pluto") {
			t.Errorf("captured request body = %q, want the body verbatim", last.ReqBody)
		}
	})
}
