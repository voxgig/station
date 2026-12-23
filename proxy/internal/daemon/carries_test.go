package daemon

import (
	"bytes"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"reflect"
	"strings"
	"sync"
	"testing"
)

// --- what the envelope carries beyond text and header credentials ------

func TestBindingCarries(t *testing.T) {
	ts := newTestProxy(t, nil)
	_, binding := registerInstance(t, ts, "voxgig-solardemo", "http://127.0.0.1:1")
	got, _ := binding["carries"].([]any)
	if !reflect.DeepEqual(got, []any{"body", "url"}) {
		t.Fatalf("binding carries = %v, want [body url]", binding["carries"])
	}
}

// The query cases follow the libraries' `substitute` section, so a
// credential the proxy places lands where the library would have put it.
// Each case names the instance whose value it places.
func TestSwapQuery(t *testing.T) {
	cases := []struct {
		name, ref, url, value, want string
	}{
		{"percent-encoded", "joplin", "http://h/notes?token=%5Bstation%3Ajoplin%5D", "s3cret",
			"http://h/notes?token=s3cret"},
		{"lower-case hex", "joplin", "http://h/notes?token=%5bstation%3ajoplin%5d", "s3cret",
			"http://h/notes?token=s3cret"},
		{"raw", "joplin", "http://h/notes?token=[station:joplin]", "s3cret",
			"http://h/notes?token=s3cret"},
		{"tagged instance", "joplin$spare", "http://h/notes?token=%5Bstation%3Ajoplin%24spare%5D", "s3cret",
			"http://h/notes?token=s3cret"},
		{"mixed encoding", "joplin$spare", "http://h/notes?token=%5Bstation%3Ajoplin$spare%5D", "s3cret",
			"http://h/notes?token=s3cret"},
		{"scoped name", "@acme/pets$prod", "http://h/x?k=%5Bstation%3A%40acme%2Fpets%24prod%5D", "v",
			"http://h/x?k=v"},
		{"other parameters byte-identical", "joplin",
			"http://h/notes?fields=id%2Ctitle&token=%5Bstation%3Ajoplin%5D&limit=10", "s3cret",
			"http://h/notes?fields=id%2Ctitle&token=s3cret&limit=10"},
		{"value encoded strictly", "k", "http://h/x?key=%5Bstation%3Ak%5D", "a&b=c d/é!*'()~",
			"http://h/x?key=a%26b%3Dc%20d%2F%C3%A9%21%2A%27%28%29~"},
		{"prefix survives", "k", "http://h/x?auth=Bearer%20%5Bstation%3Ak%5D", "s3cret",
			"http://h/x?auth=Bearer%20s3cret"},
		{"every occurrence", "k", "http://h/x?a=%5Bstation%3Ak%5D&b=[station:k]", "v",
			"http://h/x?a=v&b=v"},
		{"a dollar in the value stays literal", "k", "http://h/x?k=%5Bstation%3Ak%5D", "p$1${x}",
			"http://h/x?k=p%241%24%7Bx%7D"},
		{"query before fragment", "joplin", "http://h/x?token=%5Bstation%3Ajoplin%5D#top", "s3cret",
			"http://h/x?token=s3cret#top"},
		{"empty value", "joplin", "http://h/x?token=%5Bstation%3Ajoplin%5D", "",
			"http://h/x?token="},
		{"a create() clone of the instance", "joplin", "http://h/notes?token=%5Bstation%3Ajoplin%241%5D", "v",
			"http://h/notes?token=v"},
		{"a create() clone of a tagged instance", "acme$prod", "http://h/x?k=%5Bstation%3Aacme%2412%5D", "v",
			"http://h/x?k=v"},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			got, swapped := swapQuery(c.url, takesPlaceholder(c.ref, knowsJoplin7), c.value)
			if got != c.want || !swapped {
				t.Fatalf("swapQuery = %q, %v; want %q, true", got, swapped, c.want)
			}
		})
	}

	untouched := []struct{ name, ref, url string }{
		{"path", "joplin", "http://h/%5Bstation%3Ajoplin%5D/notes/[station:joplin]"},
		{"path with a query", "joplin", "http://h/[station:joplin]/x?a=1"},
		{"fragment", "joplin", "http://h/x?a=1#%5Bstation%3Ajoplin%5D"},
		{"question mark in the fragment", "k", "https://h/x#view?token=%5Bstation%3Ak%5D"},
		{"truncated escape", "joplin", "http://h/x?t=%5Bstation%3Ajoplin%5"},
		{"bad escape", "joplin", "http://h/x?t=%5Bstation%3Ajoplin%ZZ"},
		{"no placeholder", "joplin", "http://h/x?a=%5B1%5D&b=2"},
		{"no name", "k", "http://h/x?t=%5Bstation%3A%5D"},
		{"never across a parameter", "k", "http://h/x?a=[station:k&b=c]"},
		{"never across an escaped separator", "k", "http://h/x?a=%5Bstation%3Ak%26b%5D"},
		{"no query", "joplin", "http://h/x"},
		{"a sibling instance", "joplin", "http://h/notes?token=%5Bstation%3Ajoplin%24spare%5D"},
		{"the untagged sibling of a tagged instance", "joplin$spare", "http://h/notes?token=%5Bstation%3Ajoplin%5D"},
		{"an empty tag", "joplin", "http://h/notes?token=%5Bstation%3Ajoplin%24%5D"},
		{"a tag not all digits", "joplin", "http://h/notes?token=%5Bstation%3Ajoplin%241a%5D"},
		{"a digits tag of another api", "joplin", "http://h/notes?token=%5Bstation%3Ajoplinx%241%5D"},
		{"a digits tag this proxy knows as an instance", "joplin", "http://h/notes?token=%5Bstation%3Ajoplin%247%5D"},
		{"another api", "joplin", "http://h/notes?token=[station:other]"},
	}
	for _, c := range untouched {
		t.Run("untouched: "+c.name, func(t *testing.T) {
			if got, swapped := swapQuery(c.url, takesPlaceholder(c.ref, knowsJoplin7), "s3cret"); got != c.url || swapped {
				t.Fatalf("swapQuery = %q, %v; want the URL unchanged", got, swapped)
			}
		})
	}

	t.Run("a sibling's placeholder stays as sent", func(t *testing.T) {
		got, _ := swapQuery("http://h/notes?a=%5Bstation%3Ajoplin%5D&b=%5Bstation%3Ajoplin%24spare%5D",
			takesPlaceholder("joplin", knowsJoplin7), "v")
		if got != "http://h/notes?a=v&b=%5Bstation%3Ajoplin%24spare%5D" {
			t.Fatalf("swapQuery = %q", got)
		}
	})
}

// knowsJoplin7 stands for a profile that declares joplin$7.
func knowsJoplin7(ref string) bool { return ref == "joplin$7" }

func TestInjectIsLiteral(t *testing.T) {
	h := http.Header{"Authorization": {"Bearer [station:k]"}, "X-Key": {"[station:k]"}}
	sendURL, placed := inject(h, "http://h/x?k=%5Bstation%3Ak%5D", takesPlaceholder("k", knowsJoplin7), "p$1${x}")
	if !placed {
		t.Fatal("inject placed nothing")
	}
	if got := h.Get("Authorization"); got != "Bearer p$1${x}" {
		t.Errorf("Authorization = %q, want the value as given", got)
	}
	if got := h.Get("X-Key"); got != "p$1${x}" {
		t.Errorf("X-Key = %q, want the value as given", got)
	}
	if sendURL != "http://h/x?k=p%241%24%7Bx%7D" {
		t.Errorf("url = %q", sendURL)
	}
}

func TestCredentialHeader(t *testing.T) {
	good := map[string]string{
		"s3cret":                  "s3cret",
		"a%26b%3Dc%20d%2F%C3%A9~": "a&b=c d/é~",
		"":                        "",
		"p%241%24%7Bx%7D":         "p$1${x}",
		"%5Bstation%3Ajoplin%5D":  "[station:joplin]",
		"Zz09-._~":                "Zz09-._~",
		"%25":                     "%",
		"%2B":                     "+",
		"%E2%98%83%F0%9F%94%91":   "☃\U0001F511",
		"%0A%0D":                  "\n\r",
		"x%20y":                   "x y",
		"%00":                     "\x00",
		"%FF":                     "\xff",
	}
	for h, want := range good {
		if got, ok := credentialHeader(h); !ok || got != want {
			t.Errorf("credentialHeader(%q) = %q, %v; want %q", h, got, ok, want)
		}
	}
	for _, h := range []string{"%2b", "a&b", "a b", "a+b", "%zz", "%2", "%", "[station:k]", "é"} {
		if got, ok := credentialHeader(h); ok {
			t.Errorf("credentialHeader(%q) = %q, accepted; want it refused", h, got)
		}
	}
}

// --- R2: the proxy places its own credential in the URL ----------------

type queryUpstream struct {
	ts      *httptest.Server
	mu      sync.Mutex
	queries []string
	auths   []string
	bodies  [][]byte
}

func newQueryUpstream(t *testing.T, echo func(r *http.Request) string) *queryUpstream {
	t.Helper()
	u := &queryUpstream{}
	u.ts = httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		body, _ := io.ReadAll(r.Body)
		u.mu.Lock()
		u.queries = append(u.queries, r.URL.RawQuery)
		u.auths = append(u.auths, r.Header.Get("Authorization"))
		u.bodies = append(u.bodies, body)
		u.mu.Unlock()
		if echo != nil {
			fmt.Fprint(w, echo(r))
		}
	}))
	t.Cleanup(u.ts.Close)
	return u
}

func (u *queryUpstream) last(t *testing.T) (string, string, []byte) {
	t.Helper()
	u.mu.Lock()
	defer u.mu.Unlock()
	if len(u.queries) == 0 {
		t.Fatal("upstream received no requests")
	}
	n := len(u.queries) - 1
	return u.queries[n], u.auths[n], u.bodies[n]
}

func TestForwardR2PlacesInTheQuery(t *testing.T) {
	up := newQueryUpstream(t, func(r *http.Request) string { return "you sent " + r.URL.RawQuery })
	cfgPath := stationJSONFor(t, `"127.0.0.1"`, "proxy", "full")
	ts, srv := newTestProxyServer(t, func(c *Config) { c.StationConfigPath = cfgPath })
	if resp := call(t, ts, http.MethodPost, "/v1/approve/voxgig-solardemo", "", nil, ""); resp.StatusCode != http.StatusOK {
		t.Fatalf("approve: %d", resp.StatusCode)
	}
	session, binding := registerInstance(t, ts, "voxgig-solardemo", up.ts.URL)
	grant := binding["grant"].(string)

	target := up.ts.URL + "/planets?key=%5Bstation%3Avoxgig-solardemo%5D&page=2"
	resp := forward(t, ts, session, map[string]string{"Station-Grant": grant},
		envelope(t, target, "GET", map[string]any{"Accept": "application/json"}, ""))
	if got := resp.Header.Get("Station-Status"); got != "200" {
		t.Fatalf("Station-Status = %q", got)
	}

	query, auth, _ := up.last(t)
	if query != "key="+testSecret+"&page=2" {
		t.Errorf("upstream query = %q, want the credential placed", query)
	}
	if auth != "" {
		t.Errorf("upstream Authorization = %q, want none: the credential went in the query", auth)
	}

	last := srv.captures.Snapshot()[len(srv.captures.Snapshot())-1]
	if last.ReqURL != target {
		t.Errorf("captured url = %q, want the envelope's, placeholder and all", last.ReqURL)
	}
	if !last.Replayable || last.Degraded {
		t.Errorf("replayable=%v degraded=%v (%s), want a replayable full capture", last.Replayable, last.Degraded, last.Reason)
	}
	if strings.Contains(srv.captures.DumpForScan(), testSecret) {
		t.Fatal("the placed credential appears in the capture store")
	}
}

// --- R1: the library hands the value over for the query ----------------

func TestForwardR1CredentialInTheQuery(t *testing.T) {
	const libSecret = "lib s3cret/$1&é"
	encoded := encodeQueryValue(libSecret)
	up := newQueryUpstream(t, func(r *http.Request) string {
		return "echo " + r.URL.Query().Get("key") + " and " + r.URL.RawQuery
	})
	cfgPath := stationJSONFor(t, `"127.0.0.1"`, "library", "full")
	ts, srv := newTestProxyServer(t, func(c *Config) { c.StationConfigPath = cfgPath })
	session, _ := registerInstance(t, ts, "voxgig-solardemo", up.ts.URL)

	target := up.ts.URL + "/planets?key=%5Bstation%3Avoxgig-solardemo%241%5D"
	resp := forward(t, ts, session, map[string]string{"Station-Credential": encoded},
		envelope(t, target, "GET", nil, ""))
	if got := resp.Header.Get("Station-Status"); got != "200" {
		t.Fatalf("Station-Status = %q", got)
	}
	query, _, _ := up.last(t)
	if query != "key="+encoded {
		t.Errorf("upstream query = %q, want key=%s", query, encoded)
	}

	dump := srv.captures.DumpForScan()
	if strings.Contains(dump, libSecret) || strings.Contains(dump, encoded) {
		t.Fatal("the library's credential appears in the capture store")
	}
	last := srv.captures.Snapshot()[len(srv.captures.Snapshot())-1]
	if last.ReqURL != target {
		t.Errorf("captured url = %q, want the envelope's", last.ReqURL)
	}
	if !strings.Contains(last.ResBody, redactedMarker) {
		t.Errorf("the echoed credential was not scrubbed: %q", last.ResBody)
	}
	if last.Depth != "full" || last.Degraded || !last.Replayable {
		t.Errorf("depth=%q degraded=%v replayable=%v (%s)", last.Depth, last.Degraded, last.Replayable, last.Reason)
	}
	for _, v := range srv.broker.heldValues() {
		if strings.Contains(v, libSecret) {
			t.Error("the R1 value joined the broker's persistent scrub set")
		}
	}

	t.Run("an upstream error never quotes it", func(t *testing.T) {
		resp := forward(t, ts, session, map[string]string{"Station-Credential": encoded},
			envelope(t, "http://127.0.0.1:1/void?key=%5Bstation%3Avoxgig-solardemo%5D", "GET", nil, ""))
		if resp.StatusCode != http.StatusBadGateway {
			t.Fatalf("status = %d, want 502", resp.StatusCode)
		}
		body, _ := io.ReadAll(resp.Body)
		if bytes.Contains(body, []byte(encoded)) || bytes.Contains(body, []byte(libSecret)) {
			t.Fatalf("the upstream error quotes the credential: %s", body)
		}
		if !bytes.Contains(body, []byte(redactedMarker)) {
			t.Errorf("want the quoted URL scrubbed, got %s", body)
		}
		if strings.Contains(srv.captures.DumpForScan(), encoded) {
			t.Fatal("the capture's reason quotes the credential")
		}
	})

	t.Run("an empty value is placed as given", func(t *testing.T) {
		req := forwardRequest(t, ts, session, envelope(t, up.ts.URL+"/x?key=%5Bstation%3Avoxgig-solardemo%5D", "GET", nil, ""))
		req.Header["Station-Credential"] = []string{""}
		resp := do(t, ts, req)
		if got := resp.Header.Get("Station-Status"); got != "200" {
			t.Fatalf("Station-Status = %q", got)
		}
		if query, _, _ := up.last(t); query != "key=" {
			t.Errorf("upstream query = %q, want key=", query)
		}
	})
}

func TestForwardCredentialRefusals(t *testing.T) {
	up := newQueryUpstream(t, nil)
	cfgPath := stationJSONFor(t, `"127.0.0.1"`, "proxy", "full")
	ts, _ := newTestProxyServer(t, func(c *Config) { c.StationConfigPath = cfgPath })
	if resp := call(t, ts, http.MethodPost, "/v1/approve/voxgig-solardemo", "", nil, ""); resp.StatusCode != http.StatusOK {
		t.Fatalf("approve: %d", resp.StatusCode)
	}
	session, binding := registerInstance(t, ts, "voxgig-solardemo", up.ts.URL)
	grant := binding["grant"].(string)
	withPlaceholder := envelope(t, up.ts.URL+"/x?key=%5Bstation%3Avoxgig-solardemo%5D", "GET", nil, "")

	cases := []struct {
		name   string
		header http.Header
		env    string
	}{
		{"lower-case hex", http.Header{"Station-Credential": {"%2b"}}, withPlaceholder},
		{"a reserved character", http.Header{"Station-Credential": {"a&b"}}, withPlaceholder},
		{"a bad escape", http.Header{"Station-Credential": {"%zz"}}, withPlaceholder},
		{"two values", http.Header{"Station-Credential": {"a", "b"}}, withPlaceholder},
		{"with a grant", http.Header{"Station-Credential": {"a"}, "Station-Grant": {grant}}, withPlaceholder},
		{"nowhere to place it", http.Header{"Station-Credential": {"a"}},
			envelope(t, up.ts.URL+"/x?key=1", "GET", map[string]any{"Authorization": "Bearer a"}, "")},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			before := len(up.queries)
			req := forwardRequest(t, ts, session, c.env)
			for k, vs := range c.header {
				req.Header[k] = vs
			}
			resp := do(t, ts, req)
			if resp.StatusCode != http.StatusBadRequest {
				t.Fatalf("status = %d, want 400", resp.StatusCode)
			}
			if got := errCode(t, resp); got != CodeForwardInvalid {
				t.Errorf("code = %q, want %q", got, CodeForwardInvalid)
			}
			if len(up.queries) != before {
				t.Error("a refused envelope reached the upstream")
			}
		})
	}
}

// --- a body of bytes ----------------------------------------------------

func TestForwardBinaryBody(t *testing.T) {
	up := newQueryUpstream(t, nil)
	cfgPath := stationJSONFor(t, `"127.0.0.1"`, "library", "full")
	ts, srv := newTestProxyServer(t, func(c *Config) { c.StationConfigPath = cfgPath })
	session, _ := registerInstance(t, ts, "voxgig-solardemo", up.ts.URL)

	raw := []byte{0x00, 0x01, 0xfe, 0xff, 'p', 'l', 'u', 't', 'o'}
	env := fmt.Sprintf(`{"url":%q,"method":"PUT","headers":{"Content-Type":"application/octet-stream"},`+
		`"body":{"base64":"AAH+/3BsdXRv"}}`, up.ts.URL+"/upload")
	resp := forward(t, ts, session, nil, env)
	if got := resp.Header.Get("Station-Status"); got != "200" {
		t.Fatalf("Station-Status = %q", got)
	}
	if _, _, body := up.last(t); !bytes.Equal(body, raw) {
		t.Fatalf("upstream body = %x, want %x", body, raw)
	}

	last := srv.captures.Snapshot()[len(srv.captures.Snapshot())-1]
	if last.ReqBody != "" || !last.ReqBinary || last.ReqBodyBytes != int64(len(raw)) {
		t.Errorf("captured body %q binary=%v bytes=%d, want the size alone", last.ReqBody, last.ReqBinary, last.ReqBodyBytes)
	}
	if last.ReqTruncated || last.Degraded || last.Depth != "full" {
		t.Errorf("truncated=%v degraded=%v depth=%q", last.ReqTruncated, last.Degraded, last.Depth)
	}
	if last.Replayable || last.Reason != "request body is bytes, which the capture records by size alone" {
		t.Errorf("replayable=%v reason=%q", last.Replayable, last.Reason)
	}
	text, _ := json.Marshal(last)
	if !bytes.Contains(text, []byte(`"reqBinary":true`)) {
		t.Errorf("traffic entry %s does not say the body was bytes", text)
	}

	t.Run("no bytes", func(t *testing.T) {
		env := fmt.Sprintf(`{"url":%q,"method":"PUT","body":{"base64":""}}`, up.ts.URL+"/empty")
		resp := forward(t, ts, session, nil, env)
		if got := resp.Header.Get("Station-Status"); got != "200" {
			t.Fatalf("Station-Status = %q", got)
		}
		if _, _, body := up.last(t); len(body) != 0 {
			t.Errorf("upstream body = %x, want none", body)
		}
		last := srv.captures.Snapshot()[len(srv.captures.Snapshot())-1]
		if !last.Replayable {
			t.Errorf("an empty body is replayable, got reason %q", last.Reason)
		}
	})

	for _, c := range []struct{ name, body string }{
		{"not padded", `{"base64":"AAE"}`},
		{"a newline", `{"base64":"AA\nEC"}`},
		{"stray bits", `{"base64":"AAF="}`},
		{"url-safe alphabet", `{"base64":"-_8="}`},
		{"another key", `{"base64":"AAEC","type":"x"}`},
		{"only another key", `{"hex":"0001"}`},
		{"not a string", `{"base64":42}`},
		{"a number", `42`},
		{"a list", `["AAEC"]`},
	} {
		t.Run("refused: "+c.name, func(t *testing.T) {
			before := len(up.queries)
			env := fmt.Sprintf(`{"url":%q,"method":"PUT","body":%s}`, up.ts.URL+"/upload", c.body)
			resp := forward(t, ts, session, nil, env)
			if resp.StatusCode != http.StatusBadRequest {
				t.Fatalf("status = %d, want 400", resp.StatusCode)
			}
			if got := errCode(t, resp); got != CodeForwardInvalid {
				t.Errorf("code = %q, want %q", got, CodeForwardInvalid)
			}
			if len(up.queries) != before {
				t.Error("a refused envelope reached the upstream")
			}
		})
	}
}

func forwardRequest(t *testing.T, ts *httptest.Server, session string, env string) *http.Request {
	t.Helper()
	req, err := http.NewRequest(http.MethodPost, ts.URL+"/v1/forward", strings.NewReader(env))
	if err != nil {
		t.Fatal(err)
	}
	req.Header.Set("Station-Protocol", "1")
	req.Header.Set("Authorization", "Bearer "+testToken)
	req.Header.Set("Station-Session", session)
	return req
}

func do(t *testing.T, ts *httptest.Server, req *http.Request) *http.Response {
	t.Helper()
	resp, err := ts.Client().Do(req)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { resp.Body.Close() })
	return resp
}
