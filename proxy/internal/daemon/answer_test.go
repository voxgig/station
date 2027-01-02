package daemon

import (
	"fmt"
	"io"
	"net/http"
	"slices"
	"strings"
	"testing"
)

func TestCredentialNamed(t *testing.T) {
	for by, names := range map[naming][]string{
		named: {"access_token", "accessToken", "ACCESS_TOKEN", "csrf-token", "client_secret", "client_assertion",
			"authorization", "Proxy-Authorization", "bearer", "aws_credential", "id_jwt", "password", "db_passwd",
			"passcode", "passphrase", "SecretAccessKey", "x-api-key", "apikey", "api key", "auth_key", "private_key",
			"secretKey", "signing_key", "user[password]"},
		likelyNamed: {"tokens", "client_secrets", "Credentials", "passwords", "apiKeys", "user[tokens]"},
		unnamed: {"", "token_type", "expires_in", "password_hint", "secretary", "tokenizer", "key", "publicKey",
			"primary_key", "token2", "after_token", "beforeToken", "continuationToken", "continue_token", "cursor_token",
			"@odata.deltaToken", "nextToken", "offset_token", "next_page_token", "paging-token", "pagination_token",
			"previousToken", "prev_token", "resumptionToken", "resume_token", "scroll_token", "$skiptoken",
			"startToken", "sync token"},
	} {
		for _, name := range names {
			if got := credentialNamed(name); got != by {
				t.Errorf("credentialNamed(%q) = %d, want %d", name, got, by)
			}
		}
	}
}

// §15: a capture hides the credential that an answer hands out and keeps the
// rest of the answer, which reaches the app as it was sent.
func TestCaptureHidesTheCredentialsAnAnswerNames(t *testing.T) {
	for _, c := range []struct{ name, answer, kept string }{
		{"a token exchange",
			`{"access_token":"ya29.a0-Zx81","refresh_token":"1//0g-Zx82","token_type":"Bearer","expires_in":3599,"scope":"a b"}`,
			`{"access_token":"[redacted]","refresh_token":"[redacted]","token_type":"Bearer","expires_in":3599,"scope":"a b"}`},
		{"a form", "access_token=gho_Zx81%2Bq&scope=repo%2Cgist&token_type=bearer&oauth_token_secret=Zx82",
			"access_token=[redacted]&scope=repo%2Cgist&token_type=bearer&oauth_token_secret=[redacted]"},
		{"a form whose names and values hold more", "user%5Bpassword%5D=Zx81&secret=a_token=Zx82&n=1", "user%5Bpassword%5D=[redacted]&secret=[redacted]&n=1"},
		{"a comparison", `assert(password=="Zx81") and 'token'=='Zx82'`, `assert(password=="[redacted]") and 'token'=='Zx82'`},
		{"a space before a colon", "{\n  \"token\" : \"Zx81\",\n  \"n\" : 1\n}", "{\n  \"token\" : \"[redacted]\",\n  \"n\" : 1\n}"},
		{"any spelling of a name", `{"SecretAccessKey":"Zx81","sessionToken":"Zx82","X-API-Key":"Zx83","client secret":"Zx84","access\u005ftoken":"Zx85"}`,
			`{"SecretAccessKey":"[redacted]","sessionToken":"[redacted]","X-API-Key":"[redacted]","client secret":"[redacted]","access\u005ftoken":"[redacted]"}`},
		{"whatever reads as no key", `{"password":"Zx81 a word","passcode":839281,"secret":"Zx82","a":{"jwt":"Zx83"}}`,
			`{"password":"[redacted]","passcode":"[redacted]","secret":"[redacted]","a":{"jwt":"[redacted]"}}`},
		{"no value", `{"token":null,"secret":true,"password":"","api_key": false,"a":"?token=&password=[redacted]"}`,
			`{"token":null,"secret":true,"password":"","api_key": false,"a":"?token=&password=[redacted]"}`},
		{"a placeholder", `{"authorization":"Bearer [station:a]","token":"[station:b~c]","url":"/?token=[station:d]&n=1"}`,
			`{"authorization":"Bearer [station:a]","token":"[station:b~c]","url":"/?token=[station:d]&n=1"}`},
		{"several, of which a count and a date are none",
			`{"tokens":["tok-Zx81","tok-Zx82"],"total_tokens":123456789,"api_keys":"2027-01-02T10:00:00Z","secrets":["the first one of them"]}`,
			`{"tokens":["[redacted]","[redacted]"],"total_tokens":123456789,"api_keys":"2027-01-02T10:00:00Z","secrets":["the first one of them"]}`},
		{"what an object named for a credential holds",
			`{"api_keys":[{"id":"key_0123456789","value":"tok-Zx81","host":"db-1.example.com"}],"tokens":{"access":"tok-Zx82","Refresh":"tok-Zx83"},` +
				`"secret":{"key":"tok-Zx84","raw":"tok-Zx85","plain":"tok-Zx86","plaintext":"tok-Zx87","raw_id":"id-01234567","an_access":"id-01234568"}}`,
			`{"api_keys":[{"id":"key_0123456789","value":"[redacted]","host":"db-1.example.com"}],"tokens":{"access":"[redacted]","Refresh":"[redacted]"},` +
				`"secret":{"key":"[redacted]","raw":"[redacted]","plain":"[redacted]","plaintext":"[redacted]","raw_id":"id-01234567","an_access":"id-01234568"}}`},
		{"such a name in any other object", `{"cell":{"value":"cell-0123456789","key":"A-1234567"},"token":{"at":{"key":"B-1234567"}}}`,
			`{"cell":{"value":"cell-0123456789","key":"A-1234567"},"token":{"at":{"key":"B-1234567"}}}`},
		{"an item that reads as no key, and what follows the list", `{"token":["read only",42,"tok-Zx81"],"value":"cell-0123456789"}`,
			`{"token":["read only",42,"[redacted]"],"value":"cell-0123456789"}`},
		{"the place in a list", `{"nextPageToken":"CAUQ-0123","next_token":"CAUQ-0124","link":"https://x.test/?$skiptoken=X0123456&page_token=CAUQ-0125"}`,
			`{"nextPageToken":"CAUQ-0123","next_token":"CAUQ-0124","link":"https://x.test/?$skiptoken=X0123456&page_token=CAUQ-0125"}`},
		{"a parameter of a URL", `{"a":"https://x.test/d?token=Zx81&n=1","b":"https:\/\/x.test\/d?a=b\u0026api_key=Zx82#n","c":"go to url=https://x.test/?password=Zx83"}`,
			`{"a":"https://x.test/d?token=[redacted]&n=1","b":"https://x.test/d?a=b&api_key=[redacted]#n","c":"go to url=https://x.test/?password=[redacted]"}`},
		{"JSON in a string", `{"body":"{\"n\":1,\"data\":\"{\\\"token\\\":\\\"Zx81\\\"}\"}","token":"{\"a\":\"Zx82\"}"}`,
			`{"body":"{\"n\":1,\"data\":\"{\\\"token\\\":\\\"[redacted]\\\"}\"}","token":"[redacted]"}`},
		{"a line each", "{\"n\":1,\"token\":\"Zx81\"}\n{\"n\":2,\"token\":\"Zx82\"}\n", "{\"n\":1,\"token\":\"[redacted]\"}\n{\"n\":2,\"token\":\"[redacted]\"}\n"},
		{"an event stream", "event: a\ndata: {\"token\":\"Zx81\"}\n\ndata: [DONE]\n\n", "event: a\ndata: {\"token\":\"[redacted]\"}\n\ndata: [DONE]\n\n"},
		{"the rest of what names it", `{"access_token":"tok-Zx81/b+c","say":"use tok-Zx81/b+c, or tok-Zx81%2Fb%2Bc","n":"tok"}`,
			`{"access_token":"[redacted]","say":"use [redacted], or [redacted]","n":"tok"}`},
		{"a scheme before it", `{"authorization":"Bearer tok-Zx81","say":"tok-Zx81 is new"}`, `{"authorization":"[redacted]","say":"[redacted] is new"}`},
		{"an answer that is cut short", `{"n":1,"access_token":"tok-Zx81` + strings.Repeat("Zx82", 600), `{"n":1,"access_token":"[redacted]`},
		{"text", "a token: 12345678, and the secret of it", "a token: 12345678, and the secret of it"},
	} {
		t.Run(c.name, func(t *testing.T) {
			up := newUpstream(t)
			up.respond = func(w http.ResponseWriter, _ *http.Request) { fmt.Fprint(w, c.answer) }
			ts, srv := newTestProxyServer(t, func(cfg *Config) {
				cfg.StationConfigPath = stationJSONFor(t, `"127.0.0.1"`, "library", "full")
				cfg.CaptureBodyLimit = 2 << 10
			})
			session, _ := registerInstance(t, ts, "voxgig-solardemo", up.ts.URL)
			resp := forward(t, ts, session, nil, envelope(t, up.ts.URL+"/v1/a", "GET", nil, ""))
			if got, err := io.ReadAll(resp.Body); err != nil || string(got) != c.answer {
				t.Errorf("the app got %s, %v, want %s", got, err, c.answer)
			}
			entry := srv.captures.Snapshot()[0]
			if entry.ResBody != c.kept {
				t.Errorf("the capture holds\n%s, want\n%s", entry.ResBody, c.kept)
			}
			if entry.Depth != "full" || !entry.Replayable || entry.ResBodyBytes != int64(len(c.answer)) {
				t.Errorf("depth=%q replayable=%v bytes=%d, want full, true and %d",
					entry.Depth, entry.Replayable, entry.ResBodyBytes, len(c.answer))
			}
		})
	}
}

// A URL in an escaped string is read twice, the second time with its marker.
func TestAMarkerIsNoCredentialOfAnAnswer(t *testing.T) {
	var answer answerScan
	if got, want := answer.text(`{"a":"https:\/\/x.test\/?token=tok-Zx81"}`), `{"a":"https://x.test/?token=[redacted]"}`; got != want {
		t.Errorf("the answer reads %s, want %s", got, want)
	}
	if !slices.Contains(answer.secrets, "tok-Zx81") || slices.Contains(answer.secrets, redactedMarker) {
		t.Errorf("its secrets are %q", answer.secrets)
	}
}

func TestCaptureHidesTheCredentialsAnAnswersHeadersName(t *testing.T) {
	up := newUpstream(t)
	up.respond = func(w http.ResponseWriter, _ *http.Request) {
		w.Header().Set("X-Subject-Token", "tok-Zx81")
		w.Header().Set("Location", "https://app.test/back?state=s1#access_token=tok-Zx82&expires_in=3600")
		w.Header().Set("Link", `<https://api.test/v1/a?page_token=CAUQ-0123>; rel="next"`)
		w.Header().Set("X-Ratelimit-Remaining-Tokens", "149984")
		w.Header().Set("X-Seen", "tok-Zx81, tok-Zx82 and tok-Zx83")
		w.WriteHeader(http.StatusCreated)
		fmt.Fprint(w, `{"token":"tok-Zx83","seen":["tok-Zx81","tok-Zx82"]}`)
	}
	for _, depth := range []string{"headers", "full"} {
		t.Run(depth, func(t *testing.T) {
			ts, srv := newTestProxyServer(t, func(c *Config) {
				c.StationConfigPath = stationJSONFor(t, `"127.0.0.1"`, "library", depth)
			})
			session, _ := registerInstance(t, ts, "voxgig-solardemo", up.ts.URL)
			resp := forward(t, ts, session, nil,
				envelope(t, up.ts.URL+"/v1/tokens/tok-Zx83?n=1", "GET", map[string]any{"X-Last": "tok-Zx82"}, ""))
			if got := resp.Header.Get("Station-Up-X-Subject-Token"); got != "tok-Zx81" {
				t.Errorf("the app got the header %q", got)
			}
			entry := srv.captures.Snapshot()[0]
			for name, want := range map[string]string{
				"X-Subject-Token":              "[redacted]",
				"Location":                     "https://app.test/back?state=s1#access_token=[redacted]&expires_in=3600",
				"Link":                         `<https://api.test/v1/a?page_token=CAUQ-0123>; rel="next"`,
				"X-Ratelimit-Remaining-Tokens": "149984",
				"X-Seen":                       "[redacted], [redacted] and [redacted]",
			} {
				if got := strings.Join(entry.ResHeaders[name], ", "); got != want {
					t.Errorf("the answer's %s is %q, want %q", name, got, want)
				}
			}
			if got := entry.ReqHeaders["X-Last"]; len(got) != 1 || got[0] != "[redacted]" {
				t.Errorf("the request's X-Last is %q", got)
			}
			if entry.ReqURL != up.ts.URL+"/v1/tokens/[redacted]?n=1" || entry.Replayable {
				t.Errorf("the URL is %s, replayable %v", entry.ReqURL, entry.Replayable)
			}
			if scan := srv.captures.DumpForScan(); strings.Contains(scan, "Zx8") {
				t.Errorf("the capture holds %s", scan)
			}
		})
	}
}
