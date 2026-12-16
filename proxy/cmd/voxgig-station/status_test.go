package main

import (
	"strings"
	"testing"
	"time"
)

func TestStatusPrintsModeRungAndSecrets(t *testing.T) {
	out := captureStdout(t)
	printStatus(map[string]any{
		"plugins": []any{
			map[string]any{"plugin": "solardemo", "state": "pending", "mode": "live", "rung": "none", "sessions": float64(1)},
			map[string]any{"plugin": "taskpad", "state": "approved", "mode": "block", "rung": "R2", "sessions": float64(2)},
		},
		"secretResolution": map[string]any{
			"taskpad":   "resolved by env",
			"solardemo": "none: the SDK sends no credential, so there is no secret to place",
		},
	})
	for _, want := range []string{
		"\n  solardemo                      pending   live  none sessions:1\n",
		"\n  taskpad                        approved  block R2   sessions:2\n",
		"\nsecrets (2):\n" +
			"  solardemo                      none: the SDK sends no credential, so there is no secret to place\n" +
			"  taskpad                        resolved by env\n",
	} {
		if !strings.Contains(out.String(), want) {
			t.Errorf("status output lacks %q:\n%s", want, out.String())
		}
	}
}

func TestStatusPrintsTheCaptureFile(t *testing.T) {
	out := captureStdout(t)
	printStatus(map[string]any{
		"captures": map[string]any{
			"entries": float64(2), "store": "sqlite", "file": "/home/u/.voxgig/station/captures.db",
			"restored": float64(2), "maxAgeSeconds": float64(3600), "expired": float64(1),
			"fileFailures": float64(1), "lastFileFailure": "disk full",
		},
	})
	for _, want := range []string{
		"\n  age bound 3600s, expired 1\n",
		"\n  kept in /home/u/.voxgig/station/captures.db too: restored 2 at start, 1 writes failed\n",
		"\n  last failure: disk full\n",
	} {
		if !strings.Contains(out.String(), want) {
			t.Errorf("status output lacks %q:\n%s", want, out.String())
		}
	}
}

func TestRunFlagsReachTheCaptureStore(t *testing.T) {
	f := newDaemonFlags("run", "127.0.0.1:8299", "")
	if err := f.fs.Parse([]string{"--capture-file", "/tmp/c.db", "--capture-age", "2h"}); err != nil {
		t.Fatal(err)
	}
	cfg := f.config("127.0.0.1:8299", "/tmp/token", "")
	if cfg.CaptureFile != "/tmp/c.db" || cfg.CaptureMaxAge != 2*time.Hour {
		t.Errorf("capture file %q, age %s, want /tmp/c.db and 2h", cfg.CaptureFile, cfg.CaptureMaxAge)
	}
}
