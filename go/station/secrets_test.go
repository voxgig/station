package station

import "testing"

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
