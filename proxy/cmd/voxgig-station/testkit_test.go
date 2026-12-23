//go:build unix

package main

import (
	"bufio"
	"encoding/json"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"syscall"
	"testing"
	"time"
)

func TestTestkitVerb(t *testing.T) {
	dir := t.TempDir()
	t.Setenv("HOME", dir)
	t.Setenv("VOXGIG_STATION_URL", "")
	t.Setenv("VOXGIG_STATION_PROFILE", "")
	write := func(name, text string) string {
		path := filepath.Join(dir, name)
		if err := os.WriteFile(path, []byte(text), 0o600); err != nil {
			t.Fatal(err)
		}
		return path
	}
	transcript := write("transcript.json", `{"transcript":1,"exchanges":[
	  {"name":"a","request":{"method":"GET","url":"https://api.acme.test/a"},"response":{}}]}`)
	config := write("station.json", `{"station":1,"profiles":{"default":{
	  "sdk":{"acme":{"policy":{"hosts":["api.acme.test"]}}}}}}`)
	tokenPath := filepath.Join(dir, "kit & co", "token")

	stdout := os.Stdout
	r, w, err := os.Pipe()
	if err != nil {
		t.Fatal(err)
	}
	os.Stdout = w
	t.Cleanup(func() { os.Stdout = stdout })

	done := make(chan error, 1)
	go func() {
		done <- testkitCmd([]string{"--transcript", transcript, "--config", config,
			"--token-file", tokenPath, "--clock", "2030-05-06T07:08:09Z"})
	}()
	lines := make(chan string, 1)
	go func() {
		line, _ := bufio.NewReader(r).ReadString('\n')
		lines <- line
	}()
	var announced testkitAnnouncement
	select {
	case line := <-lines:
		if err := json.Unmarshal([]byte(line), &announced); err != nil {
			t.Fatalf("stdout %q is not the announcement: %v", line, err)
		}
		if !strings.Contains(line, "kit & co") {
			t.Errorf("announced %s, want the path as it is", line)
		}
	case err := <-done:
		t.Fatalf("testkit stopped before listening: %v", err)
	case <-time.After(10 * time.Second):
		t.Fatal("testkit printed nothing")
	}
	if !strings.HasPrefix(announced.URL, "http://127.0.0.1:") || strings.HasSuffix(announced.URL, ":0") {
		t.Errorf("url = %q, want a loopback port the kernel chose", announced.URL)
	}
	if announced.TokenFile != tokenPath {
		t.Errorf("tokenFile = %q, want %q", announced.TokenFile, tokenPath)
	}

	token, err := os.ReadFile(tokenPath)
	if err != nil {
		t.Fatal(err)
	}
	send := func(method, path string) map[string]any {
		t.Helper()
		req, _ := http.NewRequest(method, announced.URL+path, nil)
		req.Header.Set("Station-Protocol", "1")
		req.Header.Set("Authorization", "Bearer "+strings.TrimSpace(string(token)))
		resp, err := http.DefaultClient.Do(req)
		if err != nil {
			t.Fatal(err)
		}
		defer resp.Body.Close()
		var m map[string]any
		if err := json.NewDecoder(resp.Body).Decode(&m); err != nil || resp.StatusCode != http.StatusOK {
			t.Fatalf("%s %s = %d (%v)", method, path, resp.StatusCode, err)
		}
		return m
	}
	state := send(http.MethodGet, "/v1/testkit")
	if state["clock"] != "2030-05-06T07:08:09Z" {
		t.Errorf("clock = %v, want --clock's time", state["clock"])
	}
	if exchanges, _ := state["exchanges"].([]any); len(exchanges) != 1 {
		t.Errorf("exchanges = %v, want --transcript's one", state["exchanges"])
	}
	send(http.MethodPost, "/v1/approve/acme")
	for sub, want := range map[string]string{"": "kit & co,station.json,transcript.json", "kit & co": "token"} {
		entries, _ := os.ReadDir(filepath.Join(dir, sub))
		var names []string
		for _, e := range entries {
			names = append(names, e.Name())
		}
		if got := strings.Join(names, ","); got != want {
			t.Errorf("%s/ holds %s, want %s: testkit keeps approvals in memory", sub, got, want)
		}
	}

	if err := syscall.Kill(os.Getpid(), syscall.SIGTERM); err != nil {
		t.Fatal(err)
	}
	select {
	case err := <-done:
		if err != nil {
			t.Errorf("testkit stopped with %v", err)
		}
	case <-time.After(10 * time.Second):
		t.Fatal("testkit ignored SIGTERM")
	}
}
