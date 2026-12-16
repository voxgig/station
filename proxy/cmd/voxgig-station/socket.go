package main

import (
	"context"
	"fmt"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"runtime"
	"time"
)

type socketSpec struct {
	path     string
	explicit bool
}

// socketFor reads run's --socket: a path, off, or nothing for the
// default beside the token file, which Windows goes without.
func socketFor(flagValue string, tokenPath string) socketSpec {
	switch {
	case flagValue == "off":
		return socketSpec{}
	case flagValue != "":
		return socketSpec{path: flagValue, explicit: true}
	case runtime.GOOS == "windows":
		return socketSpec{}
	}
	return socketSpec{path: defaultSocketPath(tokenPath)}
}

func defaultSocketPath(tokenPath string) string {
	return filepath.Join(filepath.Dir(tokenPath), "station.sock")
}

// listenSocket binds path for its owner alone. It replaces a socket
// nothing answers on, and refuses a live one or a file of another kind.
func listenSocket(path string) (net.Listener, error) {
	if info, err := os.Lstat(path); err == nil {
		if info.Mode()&os.ModeSocket == 0 {
			return nil, fmt.Errorf("%s is not a socket", path)
		}
		if socketAnswers(path) {
			return nil, fmt.Errorf("a daemon already listens on %s", path)
		}
		if err := os.Remove(path); err != nil {
			return nil, err
		}
	}
	ln, err := net.Listen("unix", path)
	if err != nil {
		return nil, err
	}
	if err := os.Chmod(path, 0o600); err != nil {
		ln.Close()
		return nil, err
	}
	return ln, nil
}

func socketAnswers(path string) bool {
	conn, err := net.DialTimeout("unix", path, time.Second)
	if err != nil {
		return false
	}
	conn.Close()
	return true
}

func socketHTTPClient(path string) *http.Client {
	c := newDaemonHTTPClient()
	c.Transport = &http.Transport{
		DialContext: func(ctx context.Context, _, _ string) (net.Conn, error) {
			var d net.Dialer
			return d.DialContext(ctx, "unix", path)
		},
	}
	return c
}
