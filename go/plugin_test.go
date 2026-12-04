package station_test

import (
	"encoding/json"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"testing"

	"github.com/voxgig/station/go/station"
)

func resolvedNames(t *testing.T, merged map[string]any, declared []string) string {
	t.Helper()
	rows, err := station.ResolveOrder(merged, declared)
	if nil != err {
		t.Fatal(err)
	}
	return strings.Join(station.FeatureNames(rows), ",")
}

func TestANameOutsideTheRefGrammarOrdersLikeAnyOther(t *testing.T) {
	got := resolvedNames(t, map[string]any{
		"two words": map[string]any{"order": map[string]any{"after": "Cache!"}},
		"Cache!":    map[string]any{},
		"retry":     map[string]any{"order": map[string]any{"before": "two words"}},
	}, []string{"two words", "Cache!", "retry"})
	if "Cache!,retry,two words" != got {
		t.Fatalf("order: %s", got)
	}

	_, err := station.ResolveOrder(map[string]any{
		"x y": map[string]any{"order": map[string]any{"after": "z!"}},
		"z!":  map[string]any{"order": map[string]any{"after": "x y"}},
	}, []string{"x y", "z!"})
	serr := expectCode(t, "station_feature_order", err)
	if "feature ordering constraints form a cycle among [x y, z!]" != serr.Message {
		t.Fatalf("message: %s", serr.Message)
	}
}

func TestABandOrdersByItsValueAndKeepsIt(t *testing.T) {
	rows, err := station.ResolveOrder(map[string]any{
		"test":    map[string]any{},
		"station": map[string]any{},
		"retry":   map[string]any{"order": map[string]any{"band": 0.5}},
		"cache":   map[string]any{"order": map[string]any{"band": -3}},
		"log":     map[string]any{},
		"far":     map[string]any{"order": map[string]any{"band": 1e12}},
	}, []string{"far", "test", "station", "retry", "cache", "log"})
	if nil != err {
		t.Fatal(err)
	}
	got := []string{}
	for _, row := range rows {
		got = append(got, row.Name+"="+station.CanonicalSerialize(row.Band))
	}
	want := "cache=-3,log=0,retry=0.5,station=100,test=200,far=1000000000000"
	if want != strings.Join(got, ",") {
		t.Fatalf("order: %s", strings.Join(got, ","))
	}
}

type greeter struct{ name string }

func (g *greeter) Hello() string { return "hi " + g.name }

func TestACodeSuppliedBlockHandsTheSDKItsValuesAsGiven(t *testing.T) {
	provideFake(t, "fakepad", nil)
	agent := &greeter{name: "live"}
	calls := 0
	count := func() { calls++ }
	st, err := station.New(&station.Options{
		NoConfig: true,
		Profile:  "live",
		Config: map[string]any{"station": 1, "profiles": map[string]any{
			"default": map[string]any{"api": map[string]any{"fakepad": map[string]any{
				"options": map[string]any{"agent": &greeter{name: "base"}},
			}}},
			"live": map[string]any{"sdk": map[string]any{"fakepad": map[string]any{
				"options": map[string]any{
					"agent": agent, "count": count, "nested": map[string]any{"agent": agent},
				},
			}}},
		}},
	})
	if nil != err {
		t.Fatal(err)
	}

	client, err := st.SDK("fakepad")
	if nil != err {
		t.Fatal(err)
	}
	options := client.(*fakeClient).options
	if agent != options["agent"] {
		t.Fatalf("agent: %#v", options["agent"])
	}
	if fn, is := options["count"].(func()); !is {
		t.Fatalf("count: %#v", options["count"])
	} else if fn(); 1 != calls {
		t.Fatalf("count called %d", calls)
	}
	nested, _ := options["nested"].(map[string]any)
	if agent != nested["agent"] {
		t.Fatalf("nested agent: %#v", nested["agent"])
	}
	if "hi live" != options["agent"].(*greeter).Hello() {
		t.Fatal("agent lost its methods")
	}
}

func TestAProfileResolvedWithoutValidationRefusesAKeyNoRefCanBe(t *testing.T) {
	for _, one := range []struct{ kind, key string }{{"sdk", "bad key"}, {"api", "a b"}} {
		_, err := station.ResolveProfile(map[string]any{"station": 1, "profiles": map[string]any{
			"default": map[string]any{one.kind: map[string]any{one.key: map[string]any{}}},
		}}, "default")
		serr := expectCode(t, "station_instance_api", err)
		want := "profile \"default\" " + one.kind + " \"" + one.key + "\""
		if !strings.HasPrefix(serr.Message, want) {
			t.Fatalf("message: %s", serr.Message)
		}
	}
}

func TestEveryMapValuedBlockKeyReplacesAndOnlyThose(t *testing.T) {
	raw, err := os.ReadFile(filepath.Join("..", "spec", "config-shape.json"))
	if nil != err {
		t.Fatal(err)
	}
	var shape map[string]any
	if err := json.Unmarshal(raw, &shape); nil != err {
		t.Fatal(err)
	}
	child := func(node any, key string) map[string]any {
		out, _ := node.(map[string]any)[key].(map[string]any)
		return out
	}
	block := child(child(child(child(shape, "profiles"), "`$CHILD`"), "sdk"), "`$CHILD`")

	var mapish func(val any) bool
	mapish = func(val any) bool {
		switch v := val.(type) {
		case string:
			return "`$MAP`" == v
		case map[string]any:
			return true
		case []any:
			if 2 < len(v) && "`$NOF`" == v[0] {
				for _, alt := range v[2:] {
					if mapish(alt) {
						return true
					}
				}
			}
		}
		return false
	}

	want := []string{}
	for key, val := range block {
		if mapish(val) {
			want = append(want, key)
		}
	}
	sort.Strings(want)

	got := []string{}
	for key, val := range station.BlockShape() {
		got = append(got, key)
		if `{"$MERGE":"replace"}` != station.CanonicalSerialize(val) {
			t.Fatalf("%s: %v", key, val)
		}
	}
	sort.Strings(got)

	// Plugin merges a map deeply unless the shape says otherwise, so a
	// map-valued key missing here would widen an overlay silently.
	if strings.Join(want, ",") != strings.Join(got, ",") {
		t.Fatalf("block shape %v, map-valued block keys %v", got, want)
	}
}
