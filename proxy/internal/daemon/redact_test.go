package daemon

import (
	"fmt"
	"slices"
	"strings"
	"testing"
	"time"
)

// --- §5.3/§7: one pass over every form of every held value -------------

func TestScrubTextOverlappingValues(t *testing.T) {
	for _, values := range [][]string{{"abcd", "cdef"}, {"cdef", "abcd"}} {
		got, changed := scrubText("x=abcdef", values)
		if got != "x=[redacted]" || !changed {
			t.Fatalf("values %q: got %q (changed %v), want %q", values, got, changed, "x=[redacted]")
		}
	}
}

func TestScrubTextNestedValues(t *testing.T) {
	for _, values := range [][]string{{"ab", "abcd"}, {"abcd", "ab"}} {
		got, _ := scrubText("abcd ab", values)
		if got != "[redacted] [redacted]" {
			t.Fatalf("values %q: got %q", values, got)
		}
	}
}

func TestScrubTextEncodedForm(t *testing.T) {
	got, changed := scrubText("/q?token=tok%21en%201 raw=tok!en 1", []string{"tok!en 1"})
	if got != "/q?token=[redacted] raw=[redacted]" || !changed {
		t.Fatalf("got %q (changed %v)", got, changed)
	}
}

// An upstream's JSON may escape any character of the value it echoes: PHP
// writes / as \/, .NET + as \u002B, Gson = as \u003d and Go & as \u0026.
func TestScrubTextEscapedForm(t *testing.T) {
	for _, c := range []struct{ value, text string }{
		{"a/b+c==", `a\/b+c==`},
		{"a/b+c==", `a/b\u002Bc\u003d\u003D`},
		{"/ab", `\/ab`},
		{"k\"1\\2&\n", `k\"1\\2\u0026\n`},
		{"\t\b\f\r", `\t\b\f\r`},
		{"\U0001f600\u00e9", `\ud83d\uDE00\u00E9`},
		{"tok!en 1", `tok\u002521en%201`},
		{"open sesame 7!", `open+sesame+7%21`},
		{`\u0026`, `\u0026`},
		{`\u0026`, `\\u0026`},
		{`a/\q\u00zz`, `a\/\q\u00zz`},
	} {
		got, changed := scrubText(`{"x":"`+c.text+`"}`, []string{c.value})
		if got != `{"x":"[redacted]"}` || !changed {
			t.Errorf("%q written %s: got %s (changed %v)", c.value, c.text, got, changed)
		}
	}
	for _, text := range []string{`a\/c`, `a\/`, `a\`, `a\u002`, `a\u002g`, `a\\/b`, `a\u002Fc`} {
		if got, changed := scrubText(text, []string{"a/b"}); got != text || changed {
			t.Errorf("%s: got %s (changed %v), which is not a/b", text, got, changed)
		}
	}
	for text, values := range map[string][]string{`a\/b`: {"a/", "/b"}, `\u0026x`: {`\u0026x`, `\u`}} {
		if got, _ := scrubText(text, values); got != "[redacted]" {
			t.Errorf("%s holds %q: got %s", text, values, got)
		}
	}
}

func TestScrubTextTakesTheLongestForm(t *testing.T) {
	values := []string{"key-12", "key-1", "key-123", "key-2"}
	for text, want := range map[string]string{
		"key-1234 key-12 key-1x": redactedMarker + "4 " + redactedMarker + " " + redactedMarker + "x",
		"key-3 key- ke":          "key-3 key- ke",
	} {
		if got, _ := scrubText(text, values); got != want {
			t.Errorf("%s: got %s, want %s", text, got, want)
		}
	}
}

// A request may carry thousands of cookies that start alike, or a parameter that
// repeats throughout its URL, and either may meet a text that starts so too.
func TestScrubStaysFast(t *testing.T) {
	var cookies []string
	for i := range 2000 {
		cookies = append(cookies, fmt.Sprintf("%s%d", strings.Repeat("a", 20), i))
	}
	repeated := "http://h/p" + strings.Repeat("?k=1", 8<<10)
	start := time.Now()
	scrubText(strings.Repeat("a", 32<<10), cookies)
	pairs := queryPairs(repeated, "k")
	got, _ := scrubText(repeated, append(pairs, guesses(pairs...)...))
	if took := time.Since(start); len(pairs) != 1 || got != "http://h/p"+redactedMarker || took > 2*time.Second {
		t.Errorf("%d pairs in %v, left %.40s", len(pairs), took, got)
	}
}

// A held value that is part of another value's encoded form must not
// split it, in either order.
func TestScrubTextPercentInsideAnEncodedForm(t *testing.T) {
	for _, values := range [][]string{{"%", "secret!"}, {"secret!", "%"}} {
		got, _ := scrubText("token=secret%21", values)
		if got != "token=[redacted]" {
			t.Fatalf("values %q: got %q", values, got)
		}
	}
}

func TestScrubTextNothingToReplace(t *testing.T) {
	for _, values := range [][]string{nil, {""}, {"abcd"}} {
		got, changed := scrubText("nothing here", values)
		if got != "nothing here" || changed {
			t.Fatalf("values %q: got %q (changed %v)", values, got, changed)
		}
	}
}

func TestBrokerScrubOverlappingHeldValues(t *testing.T) {
	b, err := newBroker(nil)
	if err != nil {
		t.Fatal(err)
	}
	b.held = []string{"abcd", "cdef"}
	if got := b.scrub("upstream request failed: x=abcdef"); got != "upstream request failed: x=[redacted]" {
		t.Fatalf("got %q", got)
	}
}

// §15: a body credential the scrub will remove, in any form it removes,
// does not degrade the capture.
func TestBodyCredentialCoveredByItsEncodedForm(t *testing.T) {
	body := "client_secret=tok%21en%201"
	if _, found := namedCredentials(body, []string{"tok!en 1"}, false); found {
		t.Fatal("an encoded held value counted as unscrubbable")
	}
	if _, found := namedCredentials(body, nil, false); !found {
		t.Fatal("a body credential with nothing to scrub it counted as covered")
	}
}

// A credential-shaped field is read whole, as written and as it reads. Only a
// value the scrub removes entirely needs no degrade, and one that would shred
// the capture is found but not scrubbed.
func TestNamedCredentials(t *testing.T) {
	none := []string{}
	for body, want := range map[string][]string{
		`{"password":"open, \"sesame\" {7}","n":1}`:         {`open, \"sesame\" {7}`, `open, "sesame" {7}`},
		`{"api_key" : "one\/two\/3"}`:                       {`one\/two\/3`, "one/two/3"},
		`{"token":"7 cut at the bound`:                      {"7 cut at the bound"},
		"client_id=x&client_secret=a%2Fb+c%2Bd+e&page=2":    {"a%2Fb+c%2Bd+e", "a/b+c+d+e", "a/b c+d e"},
		"client_secret=100%sure-key&page=2":                 {"100%sure-key"},
		"client_secret=open'sesame'7":                       {"open'sesame'7"},
		"user[password]=open-sesame-7":                      {"open-sesame-7"},
		"user%5Bpassword%5D=open-sesame-7":                  {"open-sesame-7"},
		`{"token":"held"}`:                                  nil,
		`{"token":"held and 7 more"}`:                       {"held and 7 more"},
		`{"token":"[station:voxgig-solardemo]"}`:            nil,
		`{"token":"","password":"","page":2}`:               nil,
		`{"name":"secretary","tokens":"none of these"}`:     nil,
		`{"passcode":"12345678"}`:                           {"12345678"},
		`{"passcode":"1234567"}`:                            none,
		`{"secret":null}`:                                   none,
		`{"secret":true}`:                                   none,
		`{"secret":false}`:                                  none,
		`{"secret":["a"]}`:                                  none,
		`{"passcode":12345678}`:                             {"12345678"},
		"password: 2correct-horse\nn: 1":                    {"2correct-horse"},
		"db:\n  password: 2correct-horse":                   {"2correct-horse"},
		"- user: me\n\t- password : 2correct-horse":         {"2correct-horse"},
		"spring.datasource.password: 2correct-horse":        {"2correct-horse"},
		"{user: me, token: 2correct-horse}":                 {"2correct-horse"},
		"{ token: 2correct-horse }":                         {"2correct-horse"},
		`{"text":"the password: 2correct-horse"}`:           none,
		`{"text":"It is lost. Password: 2correct-horse"}`:   none,
		`{"my token": 12345678}`:                            {"12345678"},
		"password=2correct;horse":                           {"2correct;horse", "2correct"},
		`{"sql":"UPDATE t SET token=2correct-horse;"}`:      {"2correct-horse;"},
		`{"password":"größe-4"}`:                            none,
		"password=%C3%9Cberpr%C3%BCfung":                    none,
		`{"password":"undefined"}`:                          none,
		`{"password":"correct horse"}`:                      none,
		"password=correct%20horse":                          none,
		`{"api_key":"YOUR_API_KEY"}`:                        none,
		`{"password":"kZrQmWsLxVbN"}`:                       {"kZrQmWsLxVbN"},
		`{"password":"correct horse 7"}`:                    {"correct horse 7"},
		`{"password":"correct horse battery"}`:              {"correct horse battery"},
		`{"content":"{ token: string, secret: messages }"}`: none,
		`{"credential":{"id":1}}`:                           none,
	} {
		got, found := namedCredentials(body, []string{"held"}, false)
		if !slices.Equal(got, want) || found != (want != nil) {
			t.Errorf("%s: got %q, %v, want %q", body, got, found, want)
		}
	}
}

func TestEncodeQueryValue(t *testing.T) {
	for in, want := range map[string]string{
		"tok!en 1": "tok%21en%201",
		"é":        "%C3%A9",
		"-._~aZ09": "-._~aZ09",
		"a/b?c=d":  "a%2Fb%3Fc%3Dd",
	} {
		if got := encodeQueryValue(in); got != want {
			t.Fatalf("%q: got %q, want %q", in, got, want)
		}
	}
}
