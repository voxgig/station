package main

import (
	"strings"
	"testing"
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
