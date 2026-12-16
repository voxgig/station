package daemon

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"testing"
	"time"
)

type answered struct {
	status int
	view   map[string]any
	err    error
}

func pollFrom(ts *httptest.Server, path string) <-chan answered {
	out := make(chan answered, 1)
	go func() {
		req, err := http.NewRequest(http.MethodGet, ts.URL+path, nil)
		if err != nil {
			out <- answered{err: err}
			return
		}
		req.Header.Set("Station-Protocol", "1")
		req.Header.Set("Authorization", "Bearer "+testToken)
		resp, err := ts.Client().Do(req)
		if err != nil {
			out <- answered{err: err}
			return
		}
		defer resp.Body.Close()
		a := answered{status: resp.StatusCode}
		a.err = json.NewDecoder(resp.Body).Decode(&a.view)
		out <- a
	}()
	return out
}

func pollHeld(srv *Server, ref string) bool {
	srv.policy.mu.Lock()
	defer srv.policy.mu.Unlock()
	_, ok := srv.policy.waiters[ref]
	return ok
}

// shutdown stops ts as run does, with a grace period a held request
// outlasts unless the stop ends it.
func shutdown(t *testing.T, ts *httptest.Server) {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	if err := ts.Config.Shutdown(ctx); err != nil {
		ts.Config.Close()
		t.Fatalf("shutdown: %v", err)
	}
}

func TestAStopAnswersAHeldPolicyPoll(t *testing.T) {
	up := newUpstream(t)
	cfgPath := stationJSONFor(t, `"127.0.0.1"`, "proxy", "meta")
	ts, srv := newTestProxyServer(t, func(c *Config) {
		c.StationConfigPath = cfgPath
		c.PolicyPollTimeout = time.Minute
	})
	registerInstance(t, ts, "voxgig-solardemo", up.ts.URL)

	polled := pollFrom(ts, "/v1/policy/voxgig-solardemo?version=1")
	waitFor(t, func() bool { return pollHeld(srv, "voxgig-solardemo") })
	shutdown(t, ts)

	select {
	case a := <-polled:
		if a.err != nil || a.status != http.StatusOK {
			t.Fatalf("the held poll got %d (%v), want the policy as it stands", a.status, a.err)
		}
		if a.view["version"] != float64(1) || a.view["state"] != StatePending {
			t.Errorf("the held poll's answer = %v, want version 1, pending", a.view)
		}
	case <-time.After(3 * time.Second):
		t.Fatal("the held poll was never answered")
	}
}

func TestAStopEndsATapStream(t *testing.T) {
	ts := newTestProxy(t, nil)
	lines, _ := tapStream(t, ts, "")
	shutdown(t, ts)

	select {
	case l, ok := <-lines:
		if ok {
			t.Errorf("unexpected tap line %q", l)
		}
	case <-time.After(3 * time.Second):
		t.Fatal("the tap stream did not end")
	}
}
