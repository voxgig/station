package daemon

import (
	"fmt"
	"io"
	"net/http"
	"slices"
	"strings"
	"testing"
	"time"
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

// A credential's value is hidden whole, and what is around it stays.
func TestAnAnswersValueIsHiddenWhole(t *testing.T) {
	for _, c := range []struct{ name, text, shown string }{
		{"a comma in a form", "access_token=Zx81,Zx82&scope=read", "access_token=[redacted]&scope=read"},
		{"any mark in a form", `n=1&password=Zx81;b=Zx82#Zx83'}&m=2`, `n=1&password=[redacted]&m=2`},
		{"any mark in the first of a form", `password=Zx81;b=Zx82#Zx83'}&m=2`, `password=[redacted]&m=2`},
		{"a quote first in a form", `n=1&password=');Zx81&m=2`, `n=1&password=[redacted]&m=2`},
		{"one inside a form's value", "n=a,token=Zx81,b=2&m=3", "n=a,token=[redacted],b=2&m=3"},
		{"the end of a form's line", "n=1&password=Zx81\r\n", "n=1&password=[redacted]\r\n"},
		{"the last of a URL's query", "https://x.test/?n=1&password=Zx81'#n", "https://x.test/?n=1&password=[redacted]#n"},
		{"a URL's fragment", "https://x.test/?n=1#token=Zx81#a,b=Zx82&m=2", "https://x.test/?n=1#token=[redacted]&m=2"},
		{"a URL in text", "see https://x.test/?token=Zx81,a=Zx82&n=1#m, now", "see https://x.test/?token=[redacted]&n=1#m, now"},
		{"the end of a URL in text", "(https://x.test/?token=Zx81), <https://x.test/?token=Zx82#n>", "(https://x.test/?token=[redacted]), <https://x.test/?token=[redacted]#n>"},
		{"a space in quotes", `password="Zx81 Zx82" n`, `password="[redacted]" n`},
		{"a space in single quotes", `password='Zx81 Zx82'; n`, `password='[redacted]'; n`},
		{"a header's parameters", `Bearer realm="a b", token="Zx81 Zx82", error="n"`, `Bearer realm="a b", token="[redacted]", error="n"`},
		{"an escaped quote", `password="Zx81\" Zx82" n`, `password="[redacted]" n`},
		{"a doubled quote", `password='Zx81'' Zx82' and token="Zx83""Zx84 a" n`, `password='[redacted]' and token="[redacted]" n`},
		{"two quotes around it", `"token=""Zx81"" n"`, `"token=[redacted]"" n"`},
		{"quotes that are cut short", `n "token='Zx81 Zx82`, `n "token='[redacted]`},
		{"an escape that is cut short", `password="Zx81 Zx82\`, `password="[redacted]\`},
		{"more than its quotes", `password="Zx81 a"Zx82 n`, `password=[redacted] n`},
		{"quotes at the end of a sentence", `it is password="Zx81 a". And password='Zx82 a'?`, `it is password="[redacted]". And password='[redacted]'?`},
		{"quotes in a string", `{"a":"n\" password=\"Zx81 Zx82\" n"}`, `{"a":"n\" password=\"[redacted]\" n"}`},
		{"quotes after an odd one", `5" n token="Zx81 Zx82" n`, `5" n token="[redacted]" n`},
		{"quotes that a string does not escape", `{"a":"n token="Zx81 Zx82" n"}`, `{"a":"n token="[redacted]" n"}`},
		{"a backslash", `PASSWORD=Zx81\Zx82 n`, `PASSWORD=[redacted] n`},
		{"the marks after it", `{access_token=Zx81, scope=a} [token=Zx82]; n`, `{access_token=[redacted], scope=a} [token=[redacted]]; n`},
		{"a parameter after it", `token=Zx81,scope=a;n="b" sid=1;token=Zx82;n=1`, `token=[redacted],scope=a;n="b" sid=1;token=[redacted];n=1`},
		{"a quoted parameter after it", `['token=Zx81','n=1']`, `['token=[redacted]','n=1']`},
		{"several that end as a parameter does", `tokens=tok-Zx81=,tok-Zx82= n`, `tokens=[redacted] n`},
		{"none in a page", `<a href="https://x.test/?token=">n</a><a href='https://x.test/?token='>n</a> "n" 'n'`, `<a href="https://x.test/?token=">n</a><a href='https://x.test/?token='>n</a> "n" 'n'`},
		{"none in code", `fetch('https://x.test/?token=',{a:'n'})`, `fetch('https://x.test/?token=',{a:'n'})`},
		{"none in JSON", `{"a":"?token=","b":"token=","c":"password=''","d":"it's"}`, `{"a":"?token=","b":"token=","c":"password=''","d":"it's"}`},
		{"none of a list", `x=1,token=,n=a`, `x=1,token=,n=a`},
		{"a string at a time", `{"a":"password='Zx81","b":"n'"}`, `{"a":"password='[redacted]","b":"n'"}`},
		{"the name of a field", `{"https://x.test/?token=Zx81":{"n":1}}`, `{"https://x.test/?token=[redacted]":{"n":1}}`},
		{"a string that JSON would escape", "{\"a\":\"n=1\n&token=Zx81\"}", "{\"a\":\"n=1\n&token=[redacted]\"}"},
		{"a placeholder in text", `see token=[station:a], "token=[station:a]" and token=Zx81`, `see token=[station:a], "token=[station:a]" and token=[redacted]`},
		{"a placeholder in quotes", `secret='n [station:a] token=Zx81' n`, `secret='n [station:a] token=[redacted]' n`},
		{"a marker in text", `see token=[redacted], "token=[redacted]" and token=Zx81`, `see token=[redacted], "token=[redacted]" and token=[redacted]`},
	} {
		if got := new(answerScan).text(c.text); got != c.shown {
			t.Errorf("%s:\n%s reads\n%s, want\n%s", c.name, c.text, got, c.shown)
		}
	}
}

func TestWhatIsScrubbedOfAnAnswersValue(t *testing.T) {
	for text, want := range map[string][]string{
		"access_token=abc-1234,def-5678&scope=read":      {"abc-1234,def-5678", "abc-1234"},
		`{"a":"use token=abc-1234. Or not"}`:             {"abc-1234"},
		`token="abc\"1234 d"`:                            {`abc"1234 d`, "abc"},
		`token='abc-1234'd`:                              {"'abc-1234'd", "abc-1234"},
		`{"a":"https:\/\/x.test\/?token=abc-1234"}`:      {"abc-1234"},
		`{"token":"[redacted]","a":"?token=[redacted]"}`: nil,
	} {
		var answer answerScan
		answer.text(text)
		for _, secret := range want {
			if len(secret) >= guessedLength && !slices.Contains(answer.secrets, secret) {
				t.Errorf("%s: its secrets are %q, want %q", text, answer.secrets, secret)
			}
		}
		if len(want) == 0 && len(answer.secrets) > 0 {
			t.Errorf("%s: its secrets are %q, want none", text, answer.secrets)
		}
	}
}

// An answer is read in a time that grows with its size, not with its square.
func TestACraftedAnswerIsReadInTime(t *testing.T) {
	for _, c := range []struct{ unit, end string }{{"token=", "[station:a]"}, {"tokens=a,", ""}} {
		start := time.Now()
		new(answerScan).text(strings.Repeat(c.unit, 2<<20/len(c.unit)) + c.end)
		if took := time.Since(start); took > 30*time.Second {
			t.Errorf("2 MB of %s take %v", c.unit, took)
		}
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
