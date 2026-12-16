//go:build unix

package main

import (
	"io"
	"net/http"
	"testing"
	"time"
)

func TestRunStopsAtOnceWithATapOpen(t *testing.T) {
	tokenPath, _, listen, done := startRun(t, "--socket", "off")
	c, err := resolveClient("http://"+listen, "", tokenPath)
	if err != nil {
		t.Fatal(err)
	}
	req, err := http.NewRequest(http.MethodGet, c.base+"/v1/tap", nil)
	if err != nil {
		t.Fatal(err)
	}
	req.Header.Set("Station-Protocol", "1")
	req.Header.Set("Authorization", "Bearer "+c.token)
	resp, err := c.http.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("tap = %d, want 200", resp.StatusCode)
	}

	start := time.Now()
	stopRun(t, done)
	if took := time.Since(start); took > 2*time.Second {
		t.Errorf("run took %v to stop with a tap open, want it well inside its 5-second grace", took)
	}
	if _, err := io.ReadAll(resp.Body); err != nil {
		t.Errorf("the tap stream was cut off rather than ended: %v", err)
	}
}
