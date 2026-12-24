package main

import (
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"reflect"
	"strings"
	"testing"

	"github.com/voxgig/station/proxy/internal/daemon"
)

type toolCall struct {
	Name string
	Args map[string]any
}

// fakeDaemon proves the token, then answers each tools/call with what
// answer returns, recording the calls it was sent.
func fakeDaemon(t *testing.T, answer func(toolCall) (any, bool)) (string, *[]toolCall) {
	calls := []toolCall{}
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/v1/health" {
			w.Header().Set("Station-Proof", daemon.Proof(testToken, r.URL.Query().Get("nonce")))
			return
		}
		if r.URL.Path != "/v1/mcp" || r.Header.Get("Authorization") != "Bearer "+testToken {
			http.Error(w, "no", http.StatusUnauthorized)
			return
		}
		var req struct {
			Method string
			Params struct {
				Name      string
				Arguments map[string]any
			}
		}
		if err := json.NewDecoder(r.Body).Decode(&req); err != nil || req.Method != "tools/call" {
			t.Errorf("want one tools/call, got %+v (%v)", req, err)
		}
		call := toolCall{req.Params.Name, req.Params.Arguments}
		calls = append(calls, call)
		payload, isError := answer(call)
		text, _ := json.Marshal(payload)
		_ = json.NewEncoder(w).Encode(map[string]any{"jsonrpc": "2.0", "id": 1, "result": map[string]any{
			"content": []any{map[string]any{"type": "text", "text": string(text)}}, "isError": isError,
		}})
	}))
	t.Cleanup(srv.Close)
	return srv.URL, &calls
}

func captureStdout(t *testing.T) *strings.Builder {
	out := &strings.Builder{}
	saved := stdout
	stdout = out
	t.Cleanup(func() { stdout = saved })
	return out
}

func TestCallSendsTheOpAsOneToolCall(t *testing.T) {
	url, calls := fakeDaemon(t, func(toolCall) (any, bool) {
		return map[string]any{"status": 201, "body": `{"id":"p4"}`}, false
	})
	out := captureStdout(t)
	err := callCmd([]string{"solardemo", "planet", "create", "--query", "planet_id=p2",
		"--query", "q=a=b", "--data", `{"name":"Mars"}`, "--url", url, "--token", testToken})
	if err != nil {
		t.Fatal(err)
	}
	want := toolCall{"station_call", map[string]any{
		"plugin": "solardemo", "entity": "planet", "op": "create",
		"query": map[string]any{"planet_id": "p2", "q": "a=b"},
		"data":  map[string]any{"name": "Mars"},
	}}
	if len(*calls) != 1 || !reflect.DeepEqual((*calls)[0], want) {
		t.Fatalf("calls = %+v, want %+v", *calls, want)
	}
	if !strings.Contains(out.String(), `"status": 201`) {
		t.Errorf("output %q does not show the payload", out.String())
	}
}

func TestJSONIsSentAndPrintedAsItIs(t *testing.T) {
	var sent string
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/v1/health" {
			w.Header().Set("Station-Proof", daemon.Proof(testToken, r.URL.Query().Get("nonce")))
			return
		}
		body, _ := io.ReadAll(r.Body)
		sent = string(body)
		_, _ = w.Write([]byte(`{"jsonrpc":"2.0","id":1,"result":{"content":[{"type":"text","text":` +
			`"{\"reqUrl\":\"http://h/x?a=1&b=<2>\",\"id\":12345678901234567890}"}]}}`))
	}))
	t.Cleanup(srv.Close)
	out := captureStdout(t)
	data := `{"name":"<Mars> & co","id":12345678901234567890,"a":1.0}`
	if err := callCmd([]string{"solardemo", "planet", "create", "--data", data, "--url", srv.URL, "--token", testToken}); err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(sent, `"data":`+data) {
		t.Errorf("sent %s, want its data to be %s", sent, data)
	}
	if want := "{\n  \"id\": 12345678901234567890,\n  \"reqUrl\": \"http://h/x?a=1&b=<2>\"\n}\n"; out.String() != want {
		t.Errorf("printed %s, want %s", out.String(), want)
	}
}

func TestCallRefusesBadArgumentsBeforeDialling(t *testing.T) {
	for _, args := range [][]string{
		{"solardemo", "planet"},
		{"solardemo", "planet", "create", "--data", "{nope"},
	} {
		if err := callCmd(append(args, "--url", "http://127.0.0.1:1", "--token", testToken)); err == nil ||
			strings.Contains(err.Error(), "127.0.0.1:1") {
			t.Errorf("%q: want a refusal before the daemon is dialled, got %v", args, err)
		}
	}
}

func TestAToolErrorNamesItsCodeAndCandidates(t *testing.T) {
	url, _ := fakeDaemon(t, func(toolCall) (any, bool) {
		return map[string]any{"error": map[string]any{"code": "station_no_entity",
			"message": `plugin "solardemo" has no entity "planets"`, "candidates": []string{"moon", "planet"}}}, true
	})
	err := describeCmd([]string{"solardemo", "planets", "--url", url, "--token", testToken})
	if err == nil || err.Error() !=
		`station_no_entity: plugin "solardemo" has no entity "planets" (candidates: moon, planet)` {
		t.Fatalf("err = %v", err)
	}
}

func TestDescribeTakesAnOptionalEntity(t *testing.T) {
	url, calls := fakeDaemon(t, func(toolCall) (any, bool) { return map[string]any{}, false })
	captureStdout(t)
	for _, args := range [][]string{{"solardemo"}, {"solardemo", "planet"}} {
		if err := describeCmd(append(args, "--url", url, "--token", testToken)); err != nil {
			t.Fatal(err)
		}
	}
	want := []toolCall{
		{"station_describe", map[string]any{"plugin": "solardemo"}},
		{"station_describe", map[string]any{"plugin": "solardemo", "entity": "planet"}},
	}
	if !reflect.DeepEqual(*calls, want) {
		t.Fatalf("calls = %+v, want %+v", *calls, want)
	}
	if err := describeCmd([]string{"a", "b", "c", "--url", url, "--token", testToken}); err == nil {
		t.Error("three positionals must be refused")
	}
}

func TestTrafficPrintsOneLinePerCapture(t *testing.T) {
	url, calls := fakeDaemon(t, func(toolCall) (any, bool) {
		return map[string]any{"captures": []any{map[string]any{
			"id": 12345678, "t": "2026-12-04T03:33:55Z", "plugin": "solardemo", "reqMethod": "GET",
			"reqUrl": "http://127.0.0.1:9/api/planet", "status": 401, "durationMs": 3,
			"depth": "headers", "degraded": true,
		}}, "more": true, "next": 12345678}, false
	})
	out := captureStdout(t)
	err := trafficCmd([]string{"solardemo", "--grep", "401", "--since", "5m", "--limit", "1",
		"--url", url, "--token", testToken})
	if err != nil {
		t.Fatal(err)
	}
	want := toolCall{"station_traffic", map[string]any{
		"plugin": "solardemo", "grep": "401", "since": "5m", "limit": float64(1)}}
	if !reflect.DeepEqual((*calls)[0], want) {
		t.Fatalf("call = %+v, want %+v", (*calls)[0], want)
	}
	lines := strings.Split(strings.TrimSpace(out.String()), "\n")
	if len(lines) != 2 ||
		lines[0] != "12345678  2026-12-04T03:33:55Z  solardemo  GET http://127.0.0.1:9/api/planet  401  3ms  headers  degraded" ||
		lines[1] != "more: --before 12345678" {
		t.Fatalf("output:\n%s", out.String())
	}

	out = captureStdout(t)
	if err := trafficCmd([]string{"--cursor", "0", "--url", url, "--token", testToken}); err != nil {
		t.Fatal(err)
	}
	if want := (toolCall{"station_traffic", map[string]any{"cursor": float64(0)}}); !reflect.DeepEqual((*calls)[1], want) {
		t.Fatalf("call = %+v, want %+v: a cursor of 0 reads forward from the oldest", (*calls)[1], want)
	}
	if !strings.HasSuffix(out.String(), "more: --cursor 12345678\n") {
		t.Fatalf("a forward read pages with --cursor:\n%s", out.String())
	}
	if err := trafficCmd([]string{"--before", "9", "--url", url, "--token", testToken}); err != nil {
		t.Fatal(err)
	}
	if want := (toolCall{"station_traffic", map[string]any{"before": float64(9)}}); !reflect.DeepEqual((*calls)[2], want) {
		t.Fatalf("call = %+v, want %+v", (*calls)[2], want)
	}
	if err := trafficCmd([]string{"a", "--plugin", "b", "--url", url, "--token", testToken}); err == nil {
		t.Error("an instance named twice must be refused")
	}
}

func TestEveryToolHasAVerb(t *testing.T) {
	names := daemon.ToolNames()
	if len(names) == 0 {
		t.Fatal("the daemon lists no tools")
	}
	for _, name := range names {
		if _, ok := verbs[strings.TrimPrefix(name, "station_")]; !ok {
			t.Errorf("tool %s has no CLI verb", name)
		}
	}
}

func TestEachVerbSendsItsTool(t *testing.T) {
	url, calls := fakeDaemon(t, func(toolCall) (any, bool) { return map[string]any{}, false })
	captureStdout(t)
	runs := []struct {
		verb func([]string) error
		args []string
		want toolCall
	}{
		{integrationsCmd, nil, toolCall{"station_integrations", map[string]any{}}},
		{secretsCmd, []string{"taskpad"}, toolCall{"station_secrets", map[string]any{"plugin": "taskpad"}}},
		{secretsCmd, nil, toolCall{"station_secrets", map[string]any{}}},
		{policyCmd, []string{"taskpad"}, toolCall{"station_policy", map[string]any{"plugin": "taskpad"}}},
		{replayCmd, []string{"7", "--mutate"}, toolCall{"station_replay", map[string]any{"id": float64(7), "mutate": true}}},
		{replayCmd, []string{"8"}, toolCall{"station_replay", map[string]any{"id": float64(8)}}},
		{replayCmd, []string{"9", "--set", "query.id=42", "--set", "body.name=Mars", "--set", "body.tags=[1,\"a\"]"},
			toolCall{"station_replay", map[string]any{"id": float64(9), "set": map[string]any{
				"query.id": float64(42), "body.name": "Mars", "body.tags": []any{float64(1), "a"}}}}},
	}
	for _, run := range runs {
		*calls = (*calls)[:0]
		if err := run.verb(append(run.args, "--url", url, "--token", testToken)); err != nil {
			t.Fatalf("%s: %v", run.want.Name, err)
		}
		if len(*calls) != 1 || !reflect.DeepEqual((*calls)[0], run.want) {
			t.Errorf("calls = %+v, want %+v", *calls, run.want)
		}
	}
	for _, bad := range []struct {
		verb func([]string) error
		args []string
	}{
		{integrationsCmd, []string{"x"}},
		{secretsCmd, []string{"a", "b"}},
		{replayCmd, []string{"x"}},
		{replayCmd, []string{"0"}},
		{replayCmd, nil},
	} {
		if err := bad.verb(append(bad.args, "--url", "http://127.0.0.1:1", "--token", testToken)); err == nil ||
			strings.Contains(err.Error(), "127.0.0.1:1") {
			t.Errorf("%q: want a refusal before the daemon is dialled, got %v", bad.args, err)
		}
	}
}
