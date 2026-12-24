package station

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestAMemoryStoresNumberIsItsTextAndANullFallsThrough(t *testing.T) {
	profile, err := ResolveProfile(map[string]any{"station": 1, "profiles": map[string]any{
		"default": map[string]any{"secrets": map[string]any{"providers": []any{
			map[string]any{"kind": "memory", "values": map[string]any{"PAD_APIKEY": 1e-7, "ODD_APIKEY": nil}},
			map[string]any{"kind": "memory", "values": map[string]int{"PAD_APIKEY": 1, "ODD_APIKEY": 2}},
		}}},
	}}, "default")
	if nil != err {
		t.Fatal(err)
	}
	broker, err := newSecretBroker(profile.Providers)
	if nil != err {
		t.Fatal(err)
	}
	for name, want := range map[string]string{"pad.apikey": "1e-7", "odd.apikey": "2"} {
		if got, err := broker.value("unit", name, 0); nil != err || want != got {
			t.Errorf("%s = %q (%v), want %q", name, got, err, want)
		}
	}
	if got := broker.scrub("k=1e-7"); "k=[redacted]" != got {
		t.Errorf("scrub gave %q", got)
	}
}

func TestAnEmptyChainAsksNoStore(t *testing.T) {
	t.Setenv("PAD_APIKEY", "from-env")
	for _, one := range []struct {
		secrets map[string]any
		want    string
	}{
		{map[string]any{}, "from-env"},
		{map[string]any{"providers": []any{}}, "station_secret_no_value"},
	} {
		profile, err := ResolveProfile(map[string]any{"station": 1, "profiles": map[string]any{
			"default": map[string]any{"secrets": one.secrets},
		}}, "default")
		if nil != err {
			t.Fatal(err)
		}
		broker, err := newSecretBroker(profile.Providers)
		if nil != err {
			t.Fatal(err)
		}
		got, err := broker.value("pad", "pad.apikey", 0)
		if refused, is := err.(*Error); is {
			got = refused.Code
		}
		if one.want != got {
			t.Errorf("%v gave %q, want %q", one.secrets, got, one.want)
		}
	}
}

func TestAStoreThatCannotBeReadFailsTheLookupAndAnAbsentOneIsAMiss(t *testing.T) {
	dir := t.TempDir()
	for _, at := range []string{"folder/PAD_APIKEY", "folder/.env", "locked/deep"} {
		if err := os.MkdirAll(filepath.Join(dir, at), 0o700); nil != err {
			t.Fatal(err)
		}
	}
	if err := os.Symlink(filepath.Join(dir, "loop"), filepath.Join(dir, "loop")); nil != err {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dir, "plain"), nil, 0o600); nil != err {
		t.Fatal(err)
	}
	if err := os.Chmod(filepath.Join(dir, "locked"), 0); nil != err {
		t.Fatal(err)
	}
	t.Cleanup(func() { os.Chmod(filepath.Join(dir, "locked"), 0o700) })

	unread := map[string]bool{"loop": true, "loop/deep": true, "folder": true}
	if _, err := os.Stat(filepath.Join(dir, "locked/deep")); nil != err { // root enters any folder
		unread["locked"], unread["locked/deep"] = true, true
	}
	places := []string{"absent/deep", "plain", "plain/deep"}
	for at := range unread {
		places = append(places, at)
	}
	for _, at := range places {
		for _, store := range []map[string]any{
			{"kind": "file", "dir": filepath.Join(dir, at)},
			{"kind": "dotenv", "file": filepath.Join(dir, at, ".env")},
			{"kind": "dotenv", "file": filepath.Join(dir, at)},
		} {
			broker, err := newSecretBroker([]any{store,
				map[string]any{"kind": "memory", "values": map[string]any{"PAD_APIKEY": "weaker"}}})
			if nil != err {
				t.Fatal(err)
			}
			got, err := broker.value("pad", "pad.apikey", 0)
			refused, is := err.(*Error)
			if is && "station_secret_error" == refused.Code && strings.Contains(err.Error(), "provider cannot read") {
				got = "refused"
			}
			if want := map[bool]string{true: "refused", false: "weaker"}[unread[at]]; want != got {
				t.Errorf("%v gave %q (%v), want %q", store, got, err, want)
			}
		}
	}
}
