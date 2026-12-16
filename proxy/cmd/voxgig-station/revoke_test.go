package main

import (
	"net/http"
	"net/http/httptest"
	"reflect"
	"strings"
	"testing"

	"github.com/voxgig/station/proxy/internal/daemon"
)

func TestRevokeEndsAnInstancesGrants(t *testing.T) {
	var got []string
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		got = append(got, r.Method+" "+r.URL.EscapedPath())
		if r.URL.Path == "/v1/health" {
			w.Header().Set("Station-Proof", daemon.Proof(testToken, r.URL.Query().Get("nonce")))
			return
		}
		if r.Header.Get("Authorization") != "Bearer "+testToken {
			http.Error(w, "no", http.StatusUnauthorized)
			return
		}
		_, _ = w.Write([]byte(`{"ok":true,"revoked":2}`))
	}))
	t.Cleanup(srv.Close)

	if _, ok := verbs["revoke"]; !ok {
		t.Fatal("revoke is not a verb")
	}
	out := captureStdout(t)
	if err := revokeCmd([]string{"team/solar demo", "--url", srv.URL, "--token", testToken}); err != nil {
		t.Fatal(err)
	}
	if !reflect.DeepEqual(got, []string{"GET /v1/health", "DELETE /v1/grants/team%2Fsolar%20demo"}) {
		t.Errorf("requests = %v, want the proof, then the one DELETE, the ref escaped", got)
	}
	if !strings.HasPrefix(out.String(), "revoked 2 grants of team/solar demo\n") ||
		!strings.Contains(out.String(), "policy mode block") {
		t.Errorf("output = %q, want the count, and what stops the instance", out.String())
	}

	for _, args := range [][]string{{}, {"a", "b"}} {
		if err := revokeCmd(append(args, "--url", srv.URL, "--token", testToken)); err == nil ||
			!strings.Contains(err.Error(), "usage") {
			t.Errorf("%q: want a usage error, got %v", args, err)
		}
	}
	if len(got) != 2 {
		t.Errorf("requests = %v, want none for a usage error", got)
	}
}
