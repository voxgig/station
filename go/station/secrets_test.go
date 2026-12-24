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
