package main

import (
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"

	"github.com/voxgig/station/proxy/internal/daemon"
)

// approve shows the operator the kind the approval records and, for
// Basic, the second name, beside the hosts and the first.
func TestApprovePrintsTheKindAndBothNames(t *testing.T) {
	answer := ""
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/v1/health" {
			w.Header().Set("Station-Proof", daemon.Proof(testToken, r.URL.Query().Get("nonce")))
			return
		}
		_, _ = w.Write([]byte(answer))
	}))
	t.Cleanup(srv.Close)

	cases := []struct{ answer, want, not string }{
		{`{"ok":true,"approval":{"ref":"lob","hosts":["api.lob.com"],"secret":"lob.apikey",
		  "secrets":["lob.apikey","lob.secret"],"kind":"basic"}}`,
			"  kind:   basic\n  second: lob.secret", ""},
		{`{"ok":true,"approval":{"ref":"lob","hosts":["api.lob.com"],"secret":"lob.apikey",
		  "secrets":["lob.apikey","lob.secret"],"kind":"hmac"}}`,
			"  kind:   hmac (the SDK signs each request; the proxy places nothing)", "second:"},
		{`{"ok":true,"approval":{"ref":"lob","hosts":["api.lob.com"],"secret":"lob.apikey"}}`,
			"  kind:   none recorded", "second:"},
	}
	for _, c := range cases {
		answer = c.answer
		out := captureStdout(t)
		if err := approveCmd([]string{"lob", "--url", srv.URL, "--token", testToken}); err != nil {
			t.Fatal(err)
		}
		if !strings.Contains(out.String(), "  secret: lob.apikey") || !strings.Contains(out.String(), c.want) ||
			(c.not != "" && strings.Contains(out.String(), c.not)) {
			t.Errorf("output = %q, want %q", out.String(), c.want)
		}
	}
}
