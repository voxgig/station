//go:build unix

package main

import (
	"bytes"
	"errors"
	"log"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"sync"
	"syscall"
	"testing"
	"time"
)

func TestSocketForReadsTheFlag(t *testing.T) {
	for _, tc := range []struct {
		flag string
		want socketSpec
	}{
		{"", socketSpec{path: "/home/u/.voxgig/station/station.sock"}},
		{"off", socketSpec{}},
		{"/run/st.sock", socketSpec{path: "/run/st.sock", explicit: true}},
	} {
		if got := socketFor(tc.flag, "/home/u/.voxgig/station/token"); got != tc.want {
			t.Errorf("--socket %q = %+v, want %+v", tc.flag, got, tc.want)
		}
	}
}

func TestListenSocket(t *testing.T) {
	t.Run("a socket for its owner alone, gone once closed", func(t *testing.T) {
		path := filepath.Join(t.TempDir(), "s.sock")
		ln, err := listenSocket(path)
		if err != nil {
			t.Fatal(err)
		}
		info, err := os.Lstat(path)
		if err != nil {
			t.Fatal(err)
		}
		if info.Mode()&os.ModeSocket == 0 || info.Mode().Perm() != 0o600 {
			t.Errorf("mode = %v, want a socket at 0600", info.Mode())
		}
		ln.Close()
		if _, err := os.Lstat(path); !errors.Is(err, os.ErrNotExist) {
			t.Errorf("the socket outlived its listener: %v", err)
		}
	})

	t.Run("a socket nothing answers on is replaced", func(t *testing.T) {
		path := filepath.Join(t.TempDir(), "s.sock")
		stale, err := net.Listen("unix", path)
		if err != nil {
			t.Fatal(err)
		}
		stale.(*net.UnixListener).SetUnlinkOnClose(false)
		stale.Close()
		ln, err := listenSocket(path)
		if err != nil {
			t.Fatalf("a stale socket was not replaced: %v", err)
		}
		defer ln.Close()
		if !socketAnswers(path) {
			t.Error("the new socket does not answer")
		}
	})

	t.Run("a live socket is refused, and goes on answering", func(t *testing.T) {
		path := filepath.Join(t.TempDir(), "s.sock")
		live, err := net.Listen("unix", path)
		if err != nil {
			t.Fatal(err)
		}
		defer live.Close()
		if ln, err := listenSocket(path); err == nil {
			ln.Close()
			t.Fatal("a live socket was taken over")
		} else if !strings.Contains(err.Error(), "already listens") {
			t.Errorf("error = %v, want it to say a daemon already listens", err)
		}
		if !socketAnswers(path) {
			t.Error("the live socket was removed")
		}
	})

	t.Run("a file of another kind is refused, and kept", func(t *testing.T) {
		path := filepath.Join(t.TempDir(), "s.sock")
		if err := os.WriteFile(path, []byte("keep"), 0o600); err != nil {
			t.Fatal(err)
		}
		if ln, err := listenSocket(path); err == nil {
			ln.Close()
			t.Fatal("a regular file was taken for a socket")
		} else if !strings.Contains(err.Error(), "not a socket") {
			t.Errorf("error = %v, want it to say the file is not a socket", err)
		}
		if text, err := os.ReadFile(path); err != nil || string(text) != "keep" {
			t.Errorf("the file was not kept: %q, %v", text, err)
		}
	})
}

type syncBuffer struct {
	mu sync.Mutex
	b  bytes.Buffer
}

func (s *syncBuffer) Write(p []byte) (int, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.b.Write(p)
}

func (s *syncBuffer) String() string {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.b.String()
}

func writeStationJSON(t *testing.T, dir string) string {
	t.Helper()
	config := filepath.Join(dir, "station.json")
	if err := os.WriteFile(config, []byte(`{"station":1,"profiles":{"default":{
	  "sdk":{"acme":{"policy":{"hosts":["api.acme.test"]}}}}}}`), 0o600); err != nil {
		t.Fatal(err)
	}
	return config
}

func startRun(t *testing.T, args ...string) (tokenPath string, logs *syncBuffer, listen string, done chan error) {
	t.Helper()
	return startRunIn(t, t.TempDir(), args...)
}

// startRunIn runs the run verb with dir for its home, token directory
// and station.json, and returns once it serves HTTP, with its log and
// the TCP address it announced.
func startRunIn(t *testing.T, dir string, args ...string) (tokenPath string, logs *syncBuffer, listen string, done chan error) {
	t.Helper()
	t.Setenv("HOME", dir)
	t.Setenv("VOXGIG_STATION_URL", "")
	t.Setenv("VOXGIG_STATION_PROFILE", "")
	config := writeStationJSON(t, dir)
	tokenPath = filepath.Join(dir, "st", "token")
	if err := os.MkdirAll(filepath.Dir(tokenPath), 0o700); err != nil {
		t.Fatal(err)
	}

	logs = &syncBuffer{}
	log.SetOutput(logs)
	t.Cleanup(func() { log.SetOutput(os.Stderr) })

	done = make(chan error, 1)
	all := append([]string{"--listen", "127.0.0.1:0", "--token-file", tokenPath, "--config", config}, args...)
	go func() { done <- runCmd(all) }()
	announced := regexp.MustCompile(`listening on http://(127\.0\.0\.1:\d+)`)
	deadline := time.Now().Add(10 * time.Second)
	for {
		if m := announced.FindStringSubmatch(logs.String()); m != nil {
			return tokenPath, logs, m[1], done
		}
		select {
		case err := <-done:
			t.Fatalf("run stopped before it listened: %v\n%s", err, logs.String())
		case <-time.After(20 * time.Millisecond):
		}
		if time.Now().After(deadline) {
			t.Fatalf("run announced nothing:\n%s", logs.String())
		}
	}
}

func stopRun(t *testing.T, done chan error) {
	t.Helper()
	if err := syscall.Kill(os.Getpid(), syscall.SIGTERM); err != nil {
		t.Fatal(err)
	}
	select {
	case err := <-done:
		if err != nil {
			t.Errorf("run stopped with %v", err)
		}
	case <-time.After(10 * time.Second):
		t.Fatal("run ignored SIGTERM")
	}
}

func status(t *testing.T, c *client) map[string]any {
	t.Helper()
	c.http.Timeout = 10 * time.Second
	if err := c.verifyProof(); err != nil {
		t.Fatalf("proof over %s: %v", c.where, err)
	}
	resp, err := c.do(http.MethodGet, "/v1/status", nil)
	if err != nil {
		t.Fatal(err)
	}
	m, err := decodeOrError(resp)
	if err != nil {
		t.Fatal(err)
	}
	return m
}

func TestRunListensOnTheSocket(t *testing.T) {
	tokenPath, logs, listen, done := startRun(t)
	sock := filepath.Join(filepath.Dir(tokenPath), "station.sock")

	if !strings.Contains(logs.String(), "listening on http://"+listen+" and unix:"+sock+" ") {
		t.Errorf("the announcement does not name the socket:\n%s", logs.String())
	}
	info, err := os.Lstat(sock)
	if err != nil {
		t.Fatal(err)
	}
	if info.Mode()&os.ModeSocket == 0 || info.Mode().Perm() != 0o600 {
		t.Errorf("mode = %v, want a socket at 0600", info.Mode())
	}

	c, err := resolveClient("", "", tokenPath)
	if err != nil {
		t.Fatal(err)
	}
	if c.where != "unix:"+sock {
		t.Fatalf("the client went to %s, want the socket", c.where)
	}
	st := status(t, c)
	if st["socket"] != sock || st["listen"] != listen {
		t.Errorf("status socket %v, listen %v, want %s and %s", st["socket"], st["listen"], sock, listen)
	}
	out := captureStdout(t)
	if err := statusCmd([]string{"--token-file", tokenPath}); err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(out.String(), " at "+listen+" and unix:"+sock+" ") {
		t.Errorf("status does not name the socket:\n%s", out.String())
	}

	tcp, err := resolveClient("http://"+listen, "", tokenPath)
	if err != nil {
		t.Fatal(err)
	}
	if tcp.where != "http://"+listen {
		t.Errorf("--url went to %s, want it over TCP", tcp.where)
	}
	status(t, tcp)
	t.Setenv("VOXGIG_STATION_URL", "http://"+listen)
	env, err := resolveClient("", "", tokenPath)
	if err != nil {
		t.Fatal(err)
	}
	if env.where != "http://"+listen {
		t.Errorf("VOXGIG_STATION_URL went to %s, want it over TCP", env.where)
	}
	t.Setenv("VOXGIG_STATION_URL", "")

	stopRun(t, done)
	if _, err := os.Lstat(sock); !errors.Is(err, os.ErrNotExist) {
		t.Errorf("the socket outlived the daemon: %v", err)
	}
	if err := c.verifyProof(); err == nil || !strings.Contains(err.Error(), "at unix:"+sock+" ") {
		t.Errorf("with the daemon gone, the client said %v, want it to name the socket", err)
	}
	again, err := resolveClient("", "", tokenPath)
	if err != nil {
		t.Fatal(err)
	}
	if again.where != defaultDaemonURL {
		t.Errorf("with no daemon the client went to %s, want %s", again.where, defaultDaemonURL)
	}
}

func TestRunWithoutItsDefaultSocketServesTCP(t *testing.T) {
	t.Run("a file of another kind there", func(t *testing.T) {
		dir := t.TempDir()
		blocker := filepath.Join(dir, "st", "station.sock")
		if err := os.MkdirAll(filepath.Dir(blocker), 0o700); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(blocker, []byte("keep"), 0o600); err != nil {
			t.Fatal(err)
		}
		tokenPath, logs, listen, done := startRunIn(t, dir)
		if !strings.Contains(logs.String(), "no unix socket ("+blocker+" is not a socket); listening on TCP alone") {
			t.Errorf("no warning names the file:\n%s", logs.String())
		}
		c, err := resolveClient("http://"+listen, "", tokenPath)
		if err != nil {
			t.Fatal(err)
		}
		if st := status(t, c); st["socket"] != "" {
			t.Errorf("status socket = %v, want none", st["socket"])
		}
		stopRun(t, done)
		if text, err := os.ReadFile(blocker); err != nil || string(text) != "keep" {
			t.Errorf("the file was not kept: %q, %v", text, err)
		}
	})

	t.Run("--socket off", func(t *testing.T) {
		tokenPath, logs, _, done := startRun(t, "--socket", "off")
		if strings.Contains(logs.String(), "unix") {
			t.Errorf("run spoke of a socket:\n%s", logs.String())
		}
		if _, err := os.Lstat(filepath.Join(filepath.Dir(tokenPath), "station.sock")); !errors.Is(err, os.ErrNotExist) {
			t.Errorf("--socket off left a socket: %v", err)
		}
		stopRun(t, done)
	})
}

func TestRunLeavesNoSocketWhenItCannotStart(t *testing.T) {
	dir := t.TempDir()
	t.Setenv("HOME", dir)
	t.Setenv("VOXGIG_STATION_URL", "")
	config := filepath.Join(dir, "station.json")
	if err := os.WriteFile(config, []byte(`{"station":`), 0o600); err != nil {
		t.Fatal(err)
	}
	tokenPath := filepath.Join(dir, "st", "token")
	if err := runCmd([]string{"--listen", "127.0.0.1:0", "--token-file", tokenPath, "--config", config}); err == nil {
		t.Fatal("run started on a station.json that does not parse")
	}
	if _, err := os.Lstat(filepath.Join(dir, "st", "station.sock")); !errors.Is(err, os.ErrNotExist) {
		t.Errorf("run left its socket behind: %v", err)
	}
}

func TestRunRefusesASocketItWasGivenAndCannotBind(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "live.sock")
	live, err := net.Listen("unix", path)
	if err != nil {
		t.Fatal(err)
	}
	defer live.Close()
	t.Setenv("HOME", dir)
	t.Setenv("VOXGIG_STATION_URL", "")
	config := writeStationJSON(t, dir)
	done := make(chan error, 1)
	go func() {
		done <- runCmd([]string{"--listen", "127.0.0.1:0", "--token-file", filepath.Join(dir, "st", "token"),
			"--config", config, "--socket", path})
	}()
	select {
	case err := <-done:
		if err == nil || !strings.Contains(err.Error(), "already listens on "+path) {
			t.Errorf("run = %v, want a refusal naming the live socket", err)
		}
	case <-time.After(10 * time.Second):
		stopRun(t, done)
		t.Fatal("run served without the socket it was given")
	}
	if !socketAnswers(path) {
		t.Error("the live socket was removed")
	}
}

// TestResolveClientWithoutAHome: the default token path is read only for
// the token file or the socket, so an address and a token given, or the
// default address, need no home directory.
func TestResolveClientWithoutAHome(t *testing.T) {
	t.Setenv("HOME", "")
	t.Setenv("VOXGIG_STATION_URL", "")

	c, err := resolveClient("http://127.0.0.1:1", testToken, "")
	if err != nil || c.where != "http://127.0.0.1:1" {
		t.Fatalf("--url and --token: where %q, %v", whereOf(c), err)
	}
	t.Setenv("VOXGIG_STATION_URL", "http://127.0.0.1:2")
	if c, err = resolveClient("", testToken, ""); err != nil || c.where != "http://127.0.0.1:2" {
		t.Fatalf("VOXGIG_STATION_URL and --token: where %q, %v", whereOf(c), err)
	}
	t.Setenv("VOXGIG_STATION_URL", "")
	if c, err = resolveClient("", testToken, ""); err != nil || c.where != defaultDaemonURL {
		t.Fatalf("--token alone: where %q, %v, want the default address", whereOf(c), err)
	}

	if _, err = resolveClient("", "", ""); err == nil || !strings.Contains(err.Error(), "home directory") {
		t.Fatalf("no token and no home: %v, want the home directory named", err)
	}

	dir := t.TempDir()
	sock := filepath.Join(dir, "station.sock")
	ln, err := net.Listen("unix", sock)
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()
	if c, err = resolveClient("", testToken, filepath.Join(dir, "token")); err != nil || c.where != "unix:"+sock {
		t.Fatalf("--token-file: where %q, %v, want the socket beside it", whereOf(c), err)
	}
}

func whereOf(c *client) string {
	if c == nil {
		return ""
	}
	return c.where
}
