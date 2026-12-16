//go:build unix

package daemon

import (
	"context"
	"net"
	"net/http"
	"path/filepath"
	"testing"
)

// TestTheSocketAnswersToLocalhost: on the unix socket the daemon answers
// to Host localhost, whatever its TCP address; over TCP it does not,
// unless that address is a loopback one.
func TestTheSocketAnswersToLocalhost(t *testing.T) {
	srv, err := NewServer(Config{Listen: "192.0.2.10:8299"}, testToken)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { srv.Close() })
	hs := srv.HTTPServer()

	sock := filepath.Join(t.TempDir(), "s.sock")
	uln, err := net.Listen("unix", sock)
	if err != nil {
		t.Fatal(err)
	}
	tln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	go hs.Serve(uln)
	go hs.Serve(tln)
	t.Cleanup(func() { hs.Close() })

	overSocket := &http.Client{Transport: &http.Transport{
		DialContext: func(ctx context.Context, _, _ string) (net.Conn, error) {
			var d net.Dialer
			return d.DialContext(ctx, "unix", sock)
		},
	}}
	overTCP := &http.Client{Transport: &http.Transport{}}
	tcpURL := "http://" + tln.Addr().String()

	for _, tc := range []struct {
		name   string
		client *http.Client
		url    string
		host   string
		want   int
	}{
		{"localhost on the socket", overSocket, "http://localhost", "localhost", http.StatusOK},
		{"LOCALHOST on the socket", overSocket, "http://localhost", "LOCALHOST", http.StatusOK},
		{"the TCP address on the socket", overSocket, "http://localhost", "192.0.2.10:8299", http.StatusOK},
		{"another name on the socket", overSocket, "http://localhost", "rebound.example", http.StatusForbidden},
		{"localhost over TCP", overTCP, tcpURL, "localhost", http.StatusForbidden},
		{"the TCP address over TCP", overTCP, tcpURL, "192.0.2.10:8299", http.StatusOK},
	} {
		req, err := http.NewRequest(http.MethodGet, tc.url+"/v1/health", nil)
		if err != nil {
			t.Fatal(err)
		}
		req.Host = tc.host
		resp, err := tc.client.Do(req)
		if err != nil {
			t.Fatalf("%s: %v", tc.name, err)
		}
		resp.Body.Close()
		if resp.StatusCode != tc.want {
			t.Errorf("%s: health = %d, want %d", tc.name, resp.StatusCode, tc.want)
		}
	}
}
