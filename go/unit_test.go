package station_test

import (
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"math"
	"net/http"
	"net/http/httptest"
	"net/url"
	"reflect"
	"strings"
	"testing"

	"github.com/voxgig/station/go/station"
)

// --- a miniature generated-SDK seam ---

type fakeClient struct {
	mode    string
	fetcher station.TransportFunc
	options map[string]any
}

func fakeConfig(slug string, name string, auth bool) map[string]any {
	options := map[string]any{
		"base":   "http://localhost:8920",
		"entity": map[string]any{"todo": map[string]any{}},
	}
	if auth {
		options["auth"] = map[string]any{"prefix": ""}
	}
	return map[string]any{
		"main": map[string]any{
			"name": name, "slug": slug, "version": "0.0.1", "target": "go",
		},
		"feature": map[string]any{"station": map[string]any{}, "test": map[string]any{}},
		"options": options,
		"entity": map[string]any{
			"todo": map[string]any{
				"fields": []any{map[string]any{"name": "title", "kind": "String"}},
				"op": map[string]any{
					"list": map[string]any{"points": []any{map[string]any{
						"method": "GET", "orig": "/api/todo", "parts": []any{"api", "todo"},
					}}},
				},
			},
		},
	}
}

type harness struct {
	client  *fakeClient
	options map[string]any
	binding *station.FeatureBinding
}

// bindOne runs the adapter's Init-time translation against a station,
// mirroring the generated tm/go template exactly. streams, when given, says
// whether an operation takes its success body raw, as the template reads it
// from the operation's point.
func bindOne(t *testing.T, st *station.Station, slug string,
	names []string, base station.TransportFunc, resident string, streams ...func(any) bool) *harness {
	t.Helper()
	return bindConfig(t, st, fakeConfig(slug, "FakeSDK", true), names, base, resident, streams...)
}

func bindConfig(t *testing.T, st *station.Station, config map[string]any,
	names []string, base station.TransportFunc, resident string, streams ...func(any) bool) *harness {
	t.Helper()

	client := &fakeClient{mode: "live", fetcher: base}

	// Constructed as station constructs it (§3.6): with the placeholder its
	// construction plants, or with a resident key it took out.
	options := map[string]any{"apikey": "", "feature": map[string]any{}}
	fopts := map[string]any{"active": true, "calleropts": map[string]any{}}
	if nil != st {
		slug, _ := config["main"].(map[string]any)["slug"].(string)
		options["apikey"] = station.PlaceholderFor(slug)
		fopts["station"] = st
		if "" != resident {
			options = st.Options(map[string]any{"apikey": resident})
			fopts = options["feature"].(map[string]any)["station"].(map[string]any)
		}
	}
	options["feature"].(map[string]any)["station"] = fopts

	inner := client.fetcher
	spec := &station.BindSpec{
		Client:       client,
		Config:       config,
		SDKOptions:   options,
		FeatureOpts:  fopts,
		FeatureNames: names,
		Mode:         func() string { return client.mode },
		Fetch: func(opctx any, fullurl string, fetchdef map[string]any) (any, error) {
			return inner(opctx, fullurl, fetchdef)
		},
		SetFetch: func(next station.TransportFunc) {
			client.fetcher = next
		},
	}
	for _, each := range streams {
		spec.Streams = each
	}
	binding := station.Bind(spec)

	return &harness{client: client, options: options, binding: binding}
}

func okResponse() station.TransportFunc {
	return func(opctx any, fullurl string, fetchdef map[string]any) (any, error) {
		return map[string]any{
			"status":  200,
			"headers": map[string]any{"content-length": "12"},
		}, nil
	}
}

func newStation(t *testing.T, values map[string]string) *station.Station {
	t.Helper()
	st, err := station.New(&station.Options{
		NoConfig: true,
		Config: map[string]any{
			"station": 1,
			"profiles": map[string]any{
				"default": map[string]any{
					"secrets": map[string]any{"providers": []any{
						map[string]any{"kind": "memory", "values": values},
					}},
				},
			},
		},
	})
	if nil != err {
		t.Fatalf("station: %v", err)
	}
	return st
}

func filterEvents(events []station.Event, kind string) []station.Event {
	out := []station.Event{}
	for _, event := range events {
		if kind == event.Kind {
			out = append(out, event)
		}
	}
	return out
}

func expectPanicCode(t *testing.T, code string, run func()) {
	t.Helper()
	defer func() {
		recovered := recover()
		if nil == recovered {
			t.Fatalf("expected panic %s", code)
		}
		serr, is := recovered.(*station.Error)
		if !is || code != serr.Code {
			t.Fatalf("expected %s, got %v", code, recovered)
		}
	}()
	run()
}

// --- the binding ---

func TestBindInjectsAndStaysPlaceholderSafe(t *testing.T) {
	st := newStation(t, map[string]string{"FAKEPAD_APIKEY": "real-key-1"})

	var seen map[string]any
	base := func(opctx any, fullurl string, fetchdef map[string]any) (any, error) {
		seen = fetchdef
		return okResponse()(opctx, fullurl, fetchdef)
	}

	h := bindOne(t, st, "fakepad", []string{"station"}, base, "")
	if nil == h.binding {
		t.Fatal("expected a binding")
	}

	// The binding writes nothing into the SDK's options (design §3.6).
	if "[station:fakepad]" != h.options["apikey"] {
		t.Fatalf("options changed: %v", h.options["apikey"])
	}

	// A prepared fetchdef carries the placeholder; the wire gets the
	// real value; the caller's fetchdef object never does
	// (copy-on-inject).
	fetchdef := map[string]any{
		"method":  "GET",
		"headers": map[string]any{"authorization": "[station:fakepad]"},
	}
	type opctxkey struct{ int }
	opctx := &opctxkey{}
	h.binding.PrePoint(opctx)
	if _, err := h.client.fetcher(opctx, "http://localhost:8920/api/todo", fetchdef); nil != err {
		t.Fatal(err)
	}
	if "real-key-1" != seen["headers"].(map[string]any)["authorization"] {
		t.Fatalf("injection missed: %v", seen["headers"])
	}
	if "[station:fakepad]" != fetchdef["headers"].(map[string]any)["authorization"] {
		t.Fatalf("copy-on-inject violated: %v", fetchdef["headers"])
	}
	h.binding.PreDone(opctx, station.OpInfo{Entity: "todo", Op: "list", Outcome: "ok"})

	// Correlated op + http events (design §3 item 3).
	events := st.Events()
	https := filterEvents(events, "http")
	ops := filterEvents(events, "op")
	if 1 != len(https) || 1 != len(ops) {
		t.Fatalf("expected 1 http + 1 op event, got %d + %d", len(https), len(ops))
	}
	if "" == https[0].Corr || https[0].Corr != ops[0].Corr {
		t.Fatalf("uncorrelated: %q vs %q", https[0].Corr, ops[0].Corr)
	}
	if 200 != https[0].HTTP.Status || 12 != https[0].HTTP.Bytes {
		t.Fatalf("http event wrong: %+v", https[0].HTTP)
	}
	if "ok" != ops[0].Op.Outcome || "todo" != ops[0].Op.Entity {
		t.Fatalf("op event wrong: %+v", ops[0].Op)
	}

	// No event holds the real value.
	dump, _ := json.Marshal(events)
	if strings.Contains(string(dump), "real-key-1") {
		t.Fatal("credential leaked into events")
	}
}

func TestMockModeNeverInjects(t *testing.T) {
	st := newStation(t, map[string]string{"FAKEPAD_APIKEY": "real-key-2"})

	var seen map[string]any
	base := func(opctx any, fullurl string, fetchdef map[string]any) (any, error) {
		seen = fetchdef
		return okResponse()(opctx, fullurl, fetchdef)
	}

	h := bindOne(t, st, "fakepad", []string{"test", "station"}, base, "")
	h.client.mode = "test"

	fetchdef := map[string]any{
		"headers": map[string]any{"authorization": "[station:fakepad]"},
	}
	if _, err := h.client.fetcher(nil, "http://localhost:8920/api/todo", fetchdef); nil != err {
		t.Fatal(err)
	}

	// The placeholder rode through untouched: real credentials never
	// enter in-memory mock stores (design §3.3) - but the http event
	// still saw the mock attempt.
	if "[station:fakepad]" != seen["headers"].(map[string]any)["authorization"] {
		t.Fatalf("mock transport saw an injected value: %v", seen["headers"])
	}
	if 1 != len(filterEvents(st.Events(), "http")) {
		t.Fatal("expected the mock attempt as an http event")
	}
}

func TestHTTPEventKeepsNoUserinfoOfAURLReportedWhole(t *testing.T) {
	st := newStation(t, map[string]string{})
	h := bindOne(t, st, "fakepad", []string{"test", "station"}, okResponse(), "")
	h.client.mode = "test"

	for _, u := range []string{"https://u:s3cret@h x/y", "https://u:p@h:99999/x"} {
		if _, err := h.client.fetcher(nil, u, map[string]any{"method": "GET"}); nil != err {
			t.Fatal(err)
		}
	}
	for _, ev := range filterEvents(st.Events(), "http") {
		shown := ev.HTTP.Host + " " + ev.HTTP.Path
		if strings.Contains(shown, "s3cret") || strings.Contains(shown, "u:p@") {
			t.Errorf("the event keeps the userinfo: %s", shown)
		}
	}
}

func TestHTTPEventUserinfoRunsToTheLastAt(t *testing.T) {
	st := newStation(t, map[string]string{})
	h := bindOne(t, st, "fakepad", []string{"test", "station"}, okResponse(), "")
	h.client.mode = "test"

	cases := []struct{ url, host, path string }{
		{"https://u:p@ss@h/x", "h", "/x"},
	}
	for _, c := range cases {
		if _, err := h.client.fetcher(nil, c.url, map[string]any{"method": "GET"}); nil != err {
			t.Fatal(err)
		}
	}

	https := filterEvents(st.Events(), "http")
	if len(cases) != len(https) {
		t.Fatalf("expected %d http events, got %d", len(cases), len(https))
	}
	for i, c := range cases {
		if c.host != https[i].HTTP.Host || c.path != https[i].HTTP.Path {
			t.Errorf("%s: got host %q path %q, want host %q path %q",
				c.url, https[i].HTTP.Host, https[i].HTTP.Path, c.host, c.path)
		}
	}
}

func TestMissingSecretFailsOnTheOpPath(t *testing.T) {
	st := newStation(t, map[string]string{})

	h := bindOne(t, st, "fakepad", []string{"station"}, okResponse(), "")

	_, err := h.client.fetcher(nil, "http://localhost:8920/api/todo",
		map[string]any{"headers": map[string]any{"authorization": "[station:fakepad]"}})
	serr, is := err.(*station.Error)
	if !is || "station_secret_no_value" != serr.Code {
		t.Fatalf("expected station_secret_no_value, got %v", err)
	}

	errs := filterEvents(st.Events(), "error")
	if 1 != len(errs) || "station_secret_no_value" != errs[0].Err.Code {
		t.Fatalf("expected one station_secret_no_value error event: %+v", errs)
	}
}

func TestStoreErrorIsNotAMiss(t *testing.T) {
	// A chain whose store COULD NOT ANSWER must raise
	// station_secret_error, never fall through (design §5.2). An
	// unreachable vault stands in via a hashicorp provider pointing at
	// a closed port.
	st, err := station.New(&station.Options{
		NoConfig: true,
		Config: map[string]any{
			"station": 1,
			"profiles": map[string]any{
				"default": map[string]any{
					"secrets": map[string]any{"providers": []any{
						map[string]any{"kind": "hashicorp",
							"addr": "https://127.0.0.1:1", "token": "t"},
					}},
				},
			},
		},
	})
	if nil != err {
		t.Fatal(err)
	}

	h := bindOne(t, st, "fakepad", []string{"station"}, okResponse(), "")

	_, ferr := h.client.fetcher(nil, "http://localhost:8920/api/todo",
		map[string]any{"headers": map[string]any{"authorization": "[station:fakepad]"}})
	serr, is := ferr.(*station.Error)
	if !is || "station_secret_error" != serr.Code {
		t.Fatalf("expected station_secret_error, got %v", ferr)
	}
}

func TestHoistOfResidentCredential(t *testing.T) {
	st := newStation(t, map[string]string{})

	var seen map[string]any
	base := func(opctx any, fullurl string, fetchdef map[string]any) (any, error) {
		seen = fetchdef
		return okResponse()(opctx, fullurl, fetchdef)
	}

	h := bindOne(t, st, "fakepad", []string{"station"}, base, "resident-key-3")

	// An unnamed construction takes the key out, and plants nothing (§3.6).
	if _, has := h.options["apikey"]; has {
		t.Fatalf("the SDK still holds the key: %v", h.options["apikey"])
	}

	warns := 0
	for _, event := range filterEvents(st.Events(), "station") {
		if warn, _ := event.Meta["warn"].(string); strings.Contains(warn, "hoisted") {
			warns++
		}
	}
	if 1 != warns {
		t.Fatalf("expected one hoist warning, got %d", warns)
	}

	// The transport places the hoisted value where the SDK put none - and
	// the scrub hides it.
	if _, err := h.client.fetcher(nil, "http://localhost:8920/api/todo",
		map[string]any{"headers": map[string]any{}}); nil != err {
		t.Fatal(err)
	}
	if "resident-key-3" != seen["headers"].(map[string]any)["authorization"] {
		t.Fatalf("hoisted value not injected: %v", seen["headers"])
	}
	if "[redacted]" != st.Redact("resident-key-3") {
		t.Fatal("hoisted value not scrubbed")
	}
}

// A Basic SDK whose credentials are its username and password, bound with
// the station feature's own options.
func bindBasic(st *station.Station, sdkopts map[string]any, fopts map[string]any,
	base station.TransportFunc) *fakeClient {

	config := fakeConfig("lob", "FakeSDK", true)
	config["options"].(map[string]any)["auth"] = map[string]any{"prefix": "Basic"}
	config["needs"] = []any{"username", "password"}
	config["schemes"] = []any{map[string]any{
		"kind": "basic", "name": "BasicAuth", "needs": []any{"username", "password"},
		"auth": map[string]any{"prefix": "Basic"},
	}}
	fopts["station"] = st
	options := map[string]any{"feature": map[string]any{"station": fopts}}
	for key, val := range sdkopts {
		options[key] = val
	}

	client := &fakeClient{mode: "live", fetcher: base}
	station.Bind(&station.BindSpec{
		Client: client, Config: config,
		SDKOptions:   options,
		FeatureOpts:  fopts,
		FeatureNames: []string{"station"},
		Mode:         func() string { return client.mode },
		Fetch:        client.fetcher,
		SetFetch:     func(next station.TransportFunc) { client.fetcher = next },
	})
	return client
}

func TestBasicProfileNamesBothCredentialsByPositionAndTheOptionReplacesThem(t *testing.T) {
	sent := func(secret any, fopts map[string]any) string {
		t.Helper()
		st, err := station.New(&station.Options{
			NoConfig: true,
			Config: map[string]any{"station": 1, "profiles": map[string]any{
				"default": map[string]any{
					"secrets": map[string]any{"providers": []any{map[string]any{
						"kind": "memory", "values": map[string]string{
							"LOB_USER": "alice", "LOB_PASS": "open sesame",
							"LOB_ADMIN": "root", "LOB_SECRET": "derived",
						},
					}}},
					"sdk": map[string]any{"lob": map[string]any{"secret": secret}},
				},
			}},
		})
		if nil != err {
			t.Fatal(err)
		}
		defer st.Close()

		var seen map[string]any
		client := bindBasic(st, nil, fopts,
			func(opctx any, fullurl string, fetchdef map[string]any) (any, error) {
				seen = fetchdef
				return okResponse()(opctx, fullurl, fetchdef)
			})
		if _, err := client.fetcher(nil, "http://localhost:8920/api/todo",
			map[string]any{"headers": map[string]any{}}); nil != err {
			t.Fatal(err)
		}
		placed, _ := seen["headers"].(map[string]any)["authorization"].(string)
		pair, err := base64.StdEncoding.DecodeString(strings.TrimPrefix(placed, "Basic "))
		if nil != err {
			t.Fatalf("not a Basic credential: %q", placed)
		}
		return st.Plugins()[0].Secretname + " " + string(pair)
	}

	for _, one := range []struct {
		secret any
		fopts  map[string]any
		want   string
	}{
		{[]any{"lob.user", "lob.pass"}, map[string]any{}, "lob.user alice:open sesame"},
		{[]any{"lob.user"}, map[string]any{}, "lob.user alice:derived"},
		{"lob.user", map[string]any{}, "lob.user alice:derived"},
		{[]any{"lob.user", "lob.pass"}, map[string]any{"secret": "lob.admin"}, "lob.admin root:derived"},
		{[]any{"lob.user", "lob.pass"}, map[string]any{"secret": ""}, "lob.user alice:open sesame"},
		{"lob.user", map[string]any{"secret": []any{"lob.admin", "lob.pass"}}, "lob.admin root:open sesame"},
		{"lob.user", map[string]any{"secret": []string{"lob.admin", "lob.pass"}}, "lob.admin root:open sesame"},
	} {
		if got := sent(one.secret, one.fopts); one.want != got {
			t.Fatalf("secret %v, options %v: want %q, got %q", one.secret, one.fopts, one.want, got)
		}
	}
}

func TestAStationSecretOptionThatIsNotANameOrAListOfNamesFailsConstruction(t *testing.T) {
	st := newStation(t, map[string]string{})
	defer st.Close()
	where := "instance \"lob\" feature \"station\" option \"secret\": "
	for _, one := range []struct {
		secret any
		want   string
	}{
		{3, "station_secret_name: " + where + "secret name rejected by sekreto: 3"},
		{[]any{"lob.user", 7}, "station_secret_name: " + where + "second secret name rejected by sekreto: 7"},
		{[]any{"a.b", "c.d", "e.f"}, "station_config_invalid: " + where + "secret lists 3 secret names"},
	} {
		func() {
			defer func() {
				err, _ := recover().(*station.Error)
				if nil == err || !strings.HasPrefix(err.Error(), one.want) {
					t.Fatalf("secret %v: want %q, got %v", one.secret, one.want, err)
				}
			}()
			bindBasic(st, nil, map[string]any{"secret": one.secret}, okResponse())
		}()
	}
	// Checked before the rung is chosen, so where auth is switched off too.
	expectPanicCode(t, "station_secret_name", func() {
		bindBasic(st, map[string]any{"auth": nil}, map[string]any{"secret": 3}, okResponse())
	})
	if 0 != len(st.Plugins()) {
		t.Fatalf("a refused option registered an instance: %v", st.Plugins())
	}
}

func TestBoundTwice(t *testing.T) {
	st := newStation(t, map[string]string{})

	h := bindOne(t, st, "fakepad", []string{"station"}, okResponse(), "")
	if nil == h.binding {
		t.Fatal("expected a binding")
	}

	// A genuinely second client of the same SDK fails the slug check.
	expectPanicCode(t, "station_bound_twice", func() {
		bindOne(t, st, "fakepad", []string{"station"}, okResponse(), "")
	})
}

func TestSecondArrivalSameClientIsInert(t *testing.T) {
	st := newStation(t, map[string]string{})

	client := &fakeClient{mode: "live", fetcher: okResponse()}
	options := map[string]any{"apikey": "", "feature": map[string]any{}}
	fopts := map[string]any{"active": true, "station": st}
	options["feature"].(map[string]any)["station"] = fopts

	spec := &station.BindSpec{
		Client: client, Config: fakeConfig("fakepad", "FakeSDK", true),
		SDKOptions: options, FeatureOpts: fopts,
		FeatureNames: []string{"station"},
		Mode:         func() string { return client.mode },
		Fetch:        client.fetcher,
		SetFetch:     func(next station.TransportFunc) { client.fetcher = next },
	}

	if nil == station.Bind(spec) {
		t.Fatal("expected a binding")
	}
	if nil != station.Bind(spec) {
		t.Fatal("second arrival for the same client must be inert")
	}
	if 1 != len(filterEvents(st.Events(), "construct")) {
		t.Fatal("expected exactly one construct event")
	}
}

func TestNoOpenStationIsInert(t *testing.T) {
	station.Reset()
	h := bindOne(t, nil, "fakepad", []string{"station"}, okResponse(), "")
	if nil != h.binding {
		t.Fatal("expected an inert nil binding with no station open")
	}
	// The options were never touched.
	if "" != h.options["apikey"] {
		t.Fatalf("inert binding mutated options: %v", h.options["apikey"])
	}
}

type allowCtx struct{ op *station.OpRef }

func TestPolicyAllowRefusesAtPrePointAndInTheTransport(t *testing.T) {
	st, err := station.New(&station.Options{
		NoConfig: true,
		Config: map[string]any{
			"station": 1,
			"profiles": map[string]any{
				"default": map[string]any{
					"sdk": map[string]any{
						"fakepad": map[string]any{"policy": map[string]any{
							"allow": map[string]any{"op": []any{"load", "todo.list", "direct"}},
						}},
					},
				},
			},
		},
	})
	if nil != err {
		t.Fatal(err)
	}
	defer st.Close()

	sent := 0
	client := &fakeClient{mode: "test"}
	options := map[string]any{"feature": map[string]any{}}
	fopts := map[string]any{"active": true, "station": st}
	binding := station.Bind(&station.BindSpec{
		Client: client, Config: fakeConfig("fakepad", "FakeSDK", true),
		SDKOptions: options, FeatureOpts: fopts,
		FeatureNames: []string{"station"},
		Mode:         func() string { return client.mode },
		Fetch: func(any, string, map[string]any) (any, error) {
			sent++
			return map[string]any{"status": 200}, nil
		},
		SetFetch: func(next station.TransportFunc) { client.fetcher = next },
		OpOf: func(opctx any) *station.OpRef {
			if one, is := opctx.(*allowCtx); is {
				return one.op
			}
			return nil
		},
	})
	op := func(entity string, name string, action string) *allowCtx {
		return &allowCtx{op: &station.OpRef{Entity: entity, Name: name, Action: action}}
	}

	refused := expectCode(t, "station_op_allow", binding.PrePoint(op("todo", "create", "")))
	if `station_op_allow: operation "todo.create" denied by the allow.op policy of plugin "fakepad"` !=
		refused.Error() {
		t.Fatalf("message: %v", refused)
	}
	for _, name := range []string{"load", "list"} {
		if err := binding.PrePoint(op("todo", name, "")); nil != err {
			t.Fatalf("todo.%s refused: %v", name, err)
		}
	}
	acted := expectCode(t, "station_op_allow", binding.PrePoint(op("todo", "create", "launch")))
	if !strings.Contains(acted.Message, `operation "todo.create:launch"`) {
		t.Fatalf("message: %v", acted)
	}

	// Each request is checked in the transport, in test mode too.
	send := func(opctx any) error {
		_, err := client.fetcher(opctx, "http://localhost:8920/api/todo",
			map[string]any{"method": "GET", "headers": map[string]any{}})
		return err
	}
	for _, admitted := range []any{op("todo", "load", ""), op("", "direct", ""), nil} {
		if err := send(admitted); nil != err {
			t.Fatal(err)
		}
	}
	expectCode(t, "station_op_allow", send(op("todo", "remove", "")))
	expectCode(t, "station_op_allow", send(op("", "graphql", "")))
	if 3 != sent {
		t.Fatalf("expected three requests sent, got %d", sent)
	}
	if 4 != len(filterEvents(st.Events(), "error")) {
		t.Fatalf("expected four refusals recorded, got %d", len(filterEvents(st.Events(), "error")))
	}
}

// An older generated feature sets no OpOf.
func TestPolicyAllowWhereTheAdapterNamesNoOperation(t *testing.T) {
	for _, one := range []struct {
		allow  map[string]any
		method string
		code   string
	}{
		{map[string]any{"op": []any{"list", "load"}}, "GET", "station_op_allow"},
		{map[string]any{"op": []any{"*"}}, "GET", "station_op_allow"},
		{map[string]any{"op": []any{"list"}, "method": []any{"GET"}}, "POST", "station_op_allow"},
		{map[string]any{"method": []any{"GET"}}, "POST", "station_method_allow"},
		{map[string]any{"method": []any{"GET"}}, "GET", ""},
		{map[string]any{}, "GET", ""},
	} {
		st, err := station.New(&station.Options{
			NoConfig: true,
			Config: map[string]any{
				"station": 1,
				"profiles": map[string]any{
					"default": map[string]any{
						"sdk": map[string]any{
							"fakepad": map[string]any{"policy": map[string]any{"allow": one.allow}},
						},
					},
				},
			},
		})
		if nil != err {
			t.Fatal(err)
		}
		sent := 0
		client := &fakeClient{mode: "test"}
		binding := station.Bind(&station.BindSpec{
			Client: client, Config: fakeConfig("fakepad", "FakeSDK", true),
			SDKOptions:   map[string]any{"feature": map[string]any{}},
			FeatureOpts:  map[string]any{"active": true, "station": st},
			FeatureNames: []string{"station"},
			Mode:         func() string { return client.mode },
			Fetch: func(any, string, map[string]any) (any, error) {
				sent++
				return map[string]any{"status": 200}, nil
			},
			SetFetch: func(next station.TransportFunc) { client.fetcher = next },
		})

		opctx := &struct{}{}
		if err := binding.PrePoint(opctx); nil != err {
			t.Fatalf("PrePoint names no operation to refuse: %v", err)
		}
		_, err = client.fetcher(opctx, "http://localhost:8920/api/todo",
			map[string]any{"method": one.method, "headers": map[string]any{}})
		if "" == one.code {
			if nil != err || 1 != sent {
				t.Fatalf("%v %s: sent %d, %v", one.allow, one.method, sent, err)
			}
		} else {
			refused := expectCode(t, one.code, err)
			if 0 != sent {
				t.Fatalf("%v %s: a refused request was sent", one.allow, one.method)
			}
			if 1 != len(filterEvents(st.Events(), "error")) {
				t.Fatalf("expected one refusal recorded: %v", st.Events())
			}
			if "station_op_allow" == one.code && `station_op_allow: every operation denied: the `+
				`allow.op policy of plugin "fakepad" cannot be checked, since its SDK was generated `+
				`before station 0.6.0 and names no operation; generate the SDK again` != refused.Error() {
				t.Fatalf("message: %v", refused)
			}
		}
		st.Close()
	}
}

func TestHostsPolicy(t *testing.T) {
	st, err := station.New(&station.Options{
		NoConfig: true,
		Config: map[string]any{
			"station": 1,
			"profiles": map[string]any{
				"default": map[string]any{
					"secrets": map[string]any{"providers": []any{
						map[string]any{"kind": "memory",
							"values": map[string]string{"FAKEPAD_APIKEY": "k"}},
					}},
					"sdk": map[string]any{
						"fakepad": map[string]any{
							"policy": map[string]any{"hosts": []any{"localhost"}},
						},
					},
				},
			},
		},
	})
	if nil != err {
		t.Fatal(err)
	}

	var seen map[string]any
	base := func(opctx any, fullurl string, fetchdef map[string]any) (any, error) {
		seen = fetchdef
		return okResponse()(opctx, fullurl, fetchdef)
	}
	h := bindOne(t, st, "fakepad", []string{"station"}, base, "")

	// On-list egress passes, and rides with manual redirects (§8.2's
	// rule at the library seam).
	if _, err := h.client.fetcher(nil, "http://localhost:8920/api/todo",
		map[string]any{"headers": map[string]any{}}); nil != err {
		t.Fatal(err)
	}
	if "manual" != seen["redirect"] {
		t.Fatalf("expected redirect manual under a hosts policy: %v", seen["redirect"])
	}

	// Off-list egress is denied before the transport runs.
	seen = nil
	_, ferr := h.client.fetcher(nil, "http://evil.example/api/todo",
		map[string]any{"headers": map[string]any{}})
	serr, is := ferr.(*station.Error)
	if !is || "station_host_allow" != serr.Code {
		t.Fatalf("expected station_host_allow, got %v", ferr)
	}
	if nil != seen {
		t.Fatal("denied request reached the transport")
	}
}

// An IPv6 host keeps its brackets, and neither a port nor the userinfo, a
// raw `@` in its password among it, reaches the host.
func TestHostsPolicyComparesTheHostnameURLHostnameReads(t *testing.T) {
	cases := []struct {
		host, url string
		allowed   bool
	}{
		{"[::1]", "http://[::1]:8080/x", true},
		{"[::1]", "http://[::2]:8080/x", false},
		{"api.test", "https://api.test:443/x", true},
		{"api.test", "https://evil.test:443/x", false},
		{"api.test", "https://u:p@ss@api.test/x", true},
		{"api.test", "https://api.test:x@evil.test/x", false},
		{"api.test", "https://API.TEST/x", true},
		{"api.test", "https://EVIL.TEST/x", false},
	}
	for _, c := range cases {
		st, err := station.New(&station.Options{
			NoConfig: true,
			Config: map[string]any{
				"station": 1,
				"profiles": map[string]any{"default": map[string]any{
					"secrets": map[string]any{"providers": []any{
						map[string]any{"kind": "memory",
							"values": map[string]string{"FAKEPAD_APIKEY": "k"}},
					}},
					"sdk": map[string]any{"fakepad": map[string]any{
						"policy": map[string]any{"hosts": []any{c.host}},
					}},
				}},
			},
		})
		if nil != err {
			t.Fatal(err)
		}
		h := bindOne(t, st, "fakepad", []string{"station"}, okResponse(), "")
		_, ferr := h.client.fetcher(nil, c.url, map[string]any{"headers": map[string]any{}})
		serr, denied := ferr.(*station.Error)
		if c.allowed != (nil == ferr) || (!c.allowed && (!denied || "station_host_allow" != serr.Code)) {
			t.Fatalf("%s against %s: %v", c.host, c.url, ferr)
		}
	}
}

func modeRequest(t *testing.T, policy map[string]any, mode string) (error, bool) {
	t.Helper()
	st, err := station.New(&station.Options{
		NoConfig: true,
		Config: map[string]any{
			"station": 1,
			"profiles": map[string]any{"default": map[string]any{
				"secrets": map[string]any{"providers": []any{
					map[string]any{"kind": "memory",
						"values": map[string]string{"FAKEPAD_APIKEY": "k"}},
				}},
				"sdk": map[string]any{"fakepad": map[string]any{"policy": policy}},
			}},
		},
	})
	if nil != err {
		t.Fatal(err)
	}
	called := false
	base := func(opctx any, fullurl string, fetchdef map[string]any) (any, error) {
		called = true
		return okResponse()(opctx, fullurl, fetchdef)
	}
	h := bindOne(t, st, "fakepad", []string{"station"}, base, "")
	h.client.mode = mode
	_, ferr := h.client.fetcher(nil, "http://localhost:8920/api/todo",
		map[string]any{"headers": map[string]any{}})
	if "block" == policy["mode"] && "live" == mode {
		var codes []string
		for _, ev := range st.Events() {
			if "error" == ev.Kind && nil != ev.Err {
				codes = append(codes, ev.Err.Code)
			}
		}
		if 1 != len(codes) || "station_blocked" != codes[0] {
			t.Fatalf("error events %v, want one station_blocked", codes)
		}
	}
	return ferr, called
}

func TestPolicyModeBlockRefusesWithItsOwnCode(t *testing.T) {
	for _, policy := range []map[string]any{
		{"mode": "block"},
		{"mode": "block", "hosts": []any{"localhost"}},
	} {
		ferr, called := modeRequest(t, policy, "live")
		serr, is := ferr.(*station.Error)
		if called || !is || "station_blocked" != serr.Code ||
			!strings.Contains(serr.Error(), `mode "block"`) {
			t.Fatalf("%v: called %v, err %v", policy, called, ferr)
		}
	}
}

func TestPolicyModesThatNeedAProxyFailStationNoProxy(t *testing.T) {
	for _, mode := range []string{"record", "replay", "mock"} {
		ferr, called := modeRequest(t, map[string]any{"mode": mode}, "live")
		serr, is := ferr.(*station.Error)
		if called || !is || "station_no_proxy" != serr.Code {
			t.Fatalf("%s: called %v, err %v", mode, called, ferr)
		}
	}
}

func TestPolicyModeLiveOrAbsentPassesAndOnlyLiveIsGated(t *testing.T) {
	for _, c := range []struct {
		policy map[string]any
		mode   string
	}{
		{map[string]any{"mode": "live"}, "live"},
		{map[string]any{}, "live"},
		{map[string]any{"mode": "block"}, "test"},
	} {
		ferr, called := modeRequest(t, c.policy, c.mode)
		if nil != ferr || !called {
			t.Fatalf("%v in %s: called %v, err %v", c.policy, c.mode, called, ferr)
		}
	}
}

func TestRequireProxyFailsOnTheOpPath(t *testing.T) {
	st, err := station.New(&station.Options{NoConfig: true, Proxy: "require"})
	if nil != err {
		t.Fatal(err)
	}

	// Construction succeeded (§2.1: open is non-blocking; fail-closed
	// means traffic) - the operation fails.
	h := bindOne(t, st, "fakepad", []string{"station"}, okResponse(), "")
	_, ferr := h.client.fetcher(nil, "http://localhost:8920/api/todo",
		map[string]any{"headers": map[string]any{}})
	serr, is := ferr.(*station.Error)
	if !is || "station_no_proxy" != serr.Code {
		t.Fatalf("expected station_no_proxy, got %v", ferr)
	}
}

// --- the ambient instance (design §10.2) ---

func TestAmbientOpenIsIdempotentAndConflictChecked(t *testing.T) {
	station.Reset()
	defer station.Reset()

	st := station.Open(&station.Options{NoConfig: true})
	if st != station.Open(&station.Options{NoConfig: true}) {
		t.Fatal("open must be idempotent")
	}
	if st != station.Current() {
		t.Fatal("current must return the ambient instance")
	}

	expectPanicCode(t, "station_open_conflict", func() {
		station.Open(&station.Options{NoConfig: true, Profile: "prod"})
	})

	st.Close()
	if nil != station.Current() {
		t.Fatal("close of the ambient instance must reset it")
	}
}

// --- events (design §6) ---

func TestEventRingDropsOldestAndTapsSerialize(t *testing.T) {
	st := newStation(t, map[string]string{"FAKEPAD_APIKEY": "k"})
	h := bindOne(t, st, "fakepad", []string{"station"}, okResponse(), "")

	tapped := 0
	unsub := st.Tap(func(event station.Event) { tapped++ })
	panicky := st.Tap(func(event station.Event) { panic("tap gone wrong") })
	defer panicky()

	for i := 0; i < 1200; i++ {
		if _, err := h.client.fetcher(nil, "http://localhost:8920/api/todo",
			map[string]any{"headers": map[string]any{}}); nil != err {
			t.Fatal(err)
		}
	}
	unsub()

	status := st.Status()
	if 1000 != status.Events.Buffered {
		t.Fatalf("ring must cap at 1000, got %d", status.Events.Buffered)
	}
	if 0 >= status.Events.Dropped {
		t.Fatal("drops must be counted")
	}
	if 1200 > tapped {
		t.Fatalf("tap missed events: %d", tapped)
	}
	if "solo" != status.Mode {
		t.Fatalf("status mode: %s", status.Mode)
	}
}

// --- the scrub (design §7 as revised) ---

func TestScrubHasNoLengthFloor(t *testing.T) {
	st := newStation(t, map[string]string{"FAKEPAD_APIKEY": "xy"})
	h := bindOne(t, st, "fakepad", []string{"station"}, okResponse(), "")

	// Resolve the two-character value into the broker.
	if _, err := h.client.fetcher(nil, "http://localhost:8920/api/todo",
		map[string]any{"headers": map[string]any{"authorization": "[station:fakepad]"}}); nil != err {
		t.Fatal(err)
	}

	// sekreto's own Redact has a 4-char readability floor; station's
	// boundary promise is absolute (design §7).
	if "the [redacted] value" != st.Redact("the xy value") {
		t.Fatalf("short value survived the scrub: %q", st.Redact("the xy value"))
	}
}

// --- query-placed credentials ---

const queryValue, querySent = "tok!en 1", "tok%21en%201"

// The URL an SDK generated from an `in: query` security scheme sends.
func queryPlaced() string {
	return "http://localhost:8920/api/todo?fields=id%2Ctitle&token=" +
		url.QueryEscape("[station:fakepad]")
}

func TestQueryPlacedCredentialReachesOnlyTheWire(t *testing.T) {
	st := newStation(t, map[string]string{"FAKEPAD_APIKEY": queryValue})

	var seenurl string
	var seen map[string]any
	base := func(opctx any, fullurl string, fetchdef map[string]any) (any, error) {
		seenurl, seen = fullurl, fetchdef
		return okResponse()(opctx, fullurl, fetchdef)
	}
	h := bindOne(t, st, "fakepad", []string{"station"}, base, "")

	placed := queryPlaced()
	fetchdef := map[string]any{"url": placed, "method": "GET", "headers": map[string]any{}}
	if _, err := h.client.fetcher(nil, placed, fetchdef); nil != err {
		t.Fatal(err)
	}

	sent := "http://localhost:8920/api/todo?fields=id%2Ctitle&token=" + querySent
	if sent != seenurl || sent != seen["url"] {
		t.Fatalf("wire url %q, sent fetchdef url %v", seenurl, seen["url"])
	}
	if placed != fetchdef["url"] {
		t.Fatalf("copy-on-inject violated: %v", fetchdef["url"])
	}
	dump, _ := json.Marshal(st.Events())
	if strings.Contains(string(dump), querySent) || strings.Contains(string(dump), queryValue) {
		t.Fatalf("credential leaked into events: %s", dump)
	}
}

func TestTransportErrorQuotingThePlacedURLIsScrubbed(t *testing.T) {
	st := newStation(t, map[string]string{"FAKEPAD_APIKEY": queryValue})

	var fail func(sendurl string) error
	base := func(opctx any, fullurl string, fetchdef map[string]any) (any, error) {
		return nil, fail(fullurl)
	}
	h := bindOne(t, st, "fakepad", []string{"station"}, base, "")

	send := func() error {
		_, err := h.client.fetcher(nil, queryPlaced(), map[string]any{"headers": map[string]any{}})
		if nil == err || strings.Contains(err.Error(), querySent) ||
			!strings.Contains(err.Error(), "[redacted]") {
			t.Fatalf("transport error not scrubbed: %v", err)
		}
		return err
	}

	// net/http's shape keeps its type.
	fail = func(sendurl string) error {
		return &url.Error{Op: "Get", URL: sendurl, Err: errors.New("connection refused")}
	}
	var urlerr *url.Error
	if err := send(); !errors.As(err, &urlerr) {
		t.Fatalf("*url.Error lost: %T", err)
	}

	fail = func(sendurl string) error { return errors.New("failed: GET " + sendurl) }
	send()

	dump, _ := json.Marshal(st.Events())
	if strings.Contains(string(dump), querySent) {
		t.Fatalf("credential leaked into events: %s", dump)
	}
}

func TestTransportErrorQuotingOnlyTheFetchdefURLIsScrubbed(t *testing.T) {
	st := newStation(t, map[string]string{"FAKEPAD_APIKEY": queryValue})
	base := func(opctx any, fullurl string, fetchdef map[string]any) (any, error) {
		return nil, errors.New("failed: GET " + fetchdef["url"].(string))
	}
	h := bindOne(t, st, "fakepad", []string{"station"}, base, "")

	_, err := h.client.fetcher(nil, "http://localhost:8920/api/todo",
		map[string]any{"url": queryPlaced(), "headers": map[string]any{}})
	if nil == err || strings.Contains(err.Error(), querySent) ||
		!strings.Contains(err.Error(), "[redacted]") {
		t.Fatalf("transport error not scrubbed: %v", err)
	}
}

// fetchFailed reads clean, and wraps the error that quotes the URL.
type fetchFailed struct{ cause error }

func (e *fetchFailed) Error() string { return "fetch failed" }
func (e *fetchFailed) Unwrap() error { return e.cause }

func TestTransportErrorChainIsScrubbed(t *testing.T) {
	st := newStation(t, map[string]string{"FAKEPAD_APIKEY": queryValue})
	base := func(opctx any, fullurl string, fetchdef map[string]any) (any, error) {
		return nil, &fetchFailed{cause: errors.New("GET " + fullurl)}
	}
	h := bindOne(t, st, "fakepad", []string{"station"}, base, "")

	_, err := h.client.fetcher(nil, queryPlaced(), map[string]any{"headers": map[string]any{}})
	if nil == err || "fetch failed" != err.Error() {
		t.Fatalf("transport error: %v", err)
	}
	for link := err; nil != link; link = errors.Unwrap(link) {
		if strings.Contains(link.Error(), querySent) {
			t.Fatalf("the chain still quotes the URL: %v", link)
		}
	}
}

// heldStation resolves each value into one station's broker, in order.
func heldStation(t *testing.T, values ...string) *station.Station {
	t.Helper()
	env := map[string]string{}
	for i, value := range values {
		env[fmt.Sprintf("PAD%d_APIKEY", i)] = value
	}
	st := newStation(t, env)
	for i := range values {
		h := bindOne(t, st, fmt.Sprintf("pad%d", i), []string{"station"}, okResponse(), "")
		if _, err := h.client.fetcher(nil, "http://localhost:8920/api/todo",
			map[string]any{"headers": map[string]any{}}); nil != err {
			t.Fatal(err)
		}
	}
	return st
}

func TestScrubFindsAHeldValueInsideAnotherValuesEncodedForm(t *testing.T) {
	for _, held := range [][]string{{"%", "secret!"}, {"secret!", "%"}} {
		if got := heldStation(t, held...).Redact("token=secret%21"); "token=[redacted]" != got {
			t.Fatalf("held %q: %q", held, got)
		}
	}
}

func TestScrubRedactsOverlappingFormsAsOneSpan(t *testing.T) {
	got := heldStation(t, "ab!", "!c").Redact("x=ab%21c&y=!c")
	if "x=[redacted]&y=[redacted]" != got {
		t.Fatalf("overlap: %q", got)
	}
}

func TestSekretoRedactCannotHideAnEncodedForm(t *testing.T) {
	if got := heldStation(t, "abcd", "abcd!x").Redact("k=abcd%21x"); "k=[redacted]" != got {
		t.Fatalf("sekreto first: %q", got)
	}
}

// --- close (design §11) ---

func TestCloseWarnsOnUnmatchedProfilePluginKeys(t *testing.T) {
	st, err := station.New(&station.Options{
		NoConfig: true,
		Config: map[string]any{
			"station": 1,
			"profiles": map[string]any{
				"default": map[string]any{
					"sdk": map[string]any{"typod": map[string]any{"base": "http://x"}},
				},
			},
		},
	})
	if nil != err {
		t.Fatal(err)
	}

	st.Close()
	st.Close() // idempotent

	warned := 0
	for _, event := range filterEvents(st.Events(), "station") {
		if warn, _ := event.Meta["warn"].(string); strings.Contains(warn, "typod") {
			warned++
		}
	}
	if 1 != warned {
		t.Fatalf("expected one unmatched-plugin warning, got %d", warned)
	}
}

// --- the inverted binding options (design §3.1) ---

func TestOptionsBuildsTheActivationEntry(t *testing.T) {
	st := newStation(t, map[string]string{})

	opts := st.Options(map[string]any{"base": "http://x"})
	fopts, _ := opts["feature"].(map[string]any)["station"].(map[string]any)
	if true != fopts["active"] {
		t.Fatal("activation entry missing")
	}
	if nil == fopts["station"] {
		t.Fatal("handle missing")
	}
	if "http://x" != fopts["calleropts"].(map[string]any)["base"] {
		t.Fatal("calleropts missing")
	}
	if "http://x" != opts["base"] {
		t.Fatal("caller opts must ride through")
	}

	// Nil extra works for the two-line quickstart.
	bare := st.Options(nil)
	if nil == bare["feature"] {
		t.Fatal("bare options must carry the activation entry")
	}
}

func TestOptionsActivationEntryKeepsNoCallerKey(t *testing.T) {
	st := newStation(t, map[string]string{})
	const secret = "exposure-key-101"

	opts := st.Options(map[string]any{"apikey": secret})
	if _, has := opts["apikey"]; has {
		t.Fatal("construction takes the key out")
	}
	text, err := json.Marshal(opts)
	if nil != err {
		t.Fatal(err)
	}
	for _, shown := range []string{string(text), fmt.Sprintf("%+v", opts), fmt.Sprintf("%#v", opts)} {
		if strings.Contains(shown, secret) {
			t.Fatalf("the options show the key: %s", shown)
		}
	}
}

// --- base precedence (design §3.5) ---

func TestProfileBaseAppliesWhenCallerSetsNone(t *testing.T) {
	st, err := station.New(&station.Options{
		NoConfig: true,
		Config: map[string]any{
			"station": 1,
			"profiles": map[string]any{
				"default": map[string]any{
					"sdk": map[string]any{
						"fakepad": map[string]any{"base": "http://profile:9"},
					},
				},
			},
		},
	})
	if nil != err {
		t.Fatal(err)
	}
	defer st.Close()

	// Caller set no base: the profile's per-instance base reaches the
	// constructor of a named instance (layer 4 over layer 1).
	if base := st.OptionsFor("fakepad", nil)["base"]; "http://profile:9" != base {
		t.Fatalf("profile base not applied: %v", base)
	}

	// Caller opts (layer 7) beat the profile.
	if base := st.OptionsFor("fakepad",
		map[string]any{"base": "http://caller:7"})["base"]; "http://caller:7" != base {
		t.Fatalf("caller base overridden: %v", base)
	}

	// The binding writes nothing: an SDK reads its options once, when it is
	// constructed (§3.6), so an unnamed construction keeps its own base.
	client := &fakeClient{mode: "live", fetcher: okResponse()}
	options := map[string]any{"base": "http://config:1", "feature": map[string]any{}}
	fopts := map[string]any{"active": true, "station": st, "calleropts": map[string]any{}}
	options["feature"].(map[string]any)["station"] = fopts
	station.Bind(&station.BindSpec{
		Client: client, Config: fakeConfig("fakepad", "FakeSDK", true),
		SDKOptions: options, FeatureOpts: fopts,
		FeatureNames: []string{"station"},
		Mode:         func() string { return client.mode },
		Fetch:        client.fetcher,
		SetFetch:     func(next station.TransportFunc) { client.fetcher = next },
	})
	if "http://config:1" != options["base"] {
		t.Fatalf("the binding wrote the base: %v", options["base"])
	}
}

// --- descriptor surface (design §3.2) ---

func TestDescriptorSurface(t *testing.T) {
	st := newStation(t, map[string]string{})
	bindOne(t, st, "fakepad", []string{"station"}, okResponse(), "")

	descriptor, err := st.DescriptorOf("fakepad")
	if nil != err {
		t.Fatal(err)
	}
	if "FAKEPAD" != descriptor["envtoken"] {
		t.Fatalf("envtoken: %v", descriptor["envtoken"])
	}

	canonical, err := st.CanonicalDescriptor("fakepad")
	if nil != err {
		t.Fatal(err)
	}
	if !strings.HasPrefix(canonical, "{\"auth\":") {
		t.Fatalf("canonical serialization must sort keys: %s", canonical[:24])
	}

	_, err = st.DescriptorOf("nope")
	serr, is := err.(*station.Error)
	if !is || "station_no_plugin" != serr.Code ||
		!strings.Contains(serr.Message, "fakepad") {
		t.Fatalf("unknown plugin must list candidates: %v", err)
	}

	plugins := st.Plugins()
	if 1 != len(plugins) || "R1" != plugins[0].Rung {
		t.Fatalf("plugins surface wrong: %+v", plugins)
	}
}

// JavaScript holds no such byte: it reads one as U+FFFD.
func TestAByteThatIsNotUTF8IsWrittenAsTheReplacementCharacter(t *testing.T) {
	want := "{\"a\ufffd\":\"\ufffd\u2028\\\\ufffd\"}"
	if got := station.CanonicalSerialize(map[string]any{"a\xff": "\xff\u2028\\ufffd"}); want != got {
		t.Fatalf("%s, not %s", got, want)
	}
}

// encoding/json alone takes `Kind` for `kind`, which the canonical does not.
func TestAProviderIsReadByItsExactNames(t *testing.T) {
	asked := false
	vault := httptest.NewServer(http.HandlerFunc(func(http.ResponseWriter, *http.Request) { asked = true }))
	defer vault.Close()
	values := map[string]any{"ACME_APIKEY": "v"}
	for _, c := range []struct {
		want     string
		provider map[string]any
	}{
		{"warmed", map[string]any{"kind": "memory", "values": values}},
		{"missed", map[string]any{"kind": "memory", "Values": values}},
		{"refused", map[string]any{"Kind": "memory", "values": values}},
		{"refused", map[string]any{"\u212aind": "memory", "values": values}},
		{"missed", map[string]any{"kind": "hashicorp", "addr": vault.URL, "auth": map[string]any{"Method": "approle"}}},
	} {
		got := "refused"
		st, err := station.New(&station.Options{NoConfig: true, Config: map[string]any{
			"station": 1,
			"profiles": map[string]any{"default": map[string]any{
				"secrets": map[string]any{"providers": []any{c.provider}},
				"sdk":     map[string]any{"acme": map[string]any{}},
			}},
		}})
		if nil == err {
			got = map[bool]string{true: "warmed", false: "missed"}[1 == len(st.Warm(nil).Warmed)]
		}
		if c.want != got || asked {
			t.Fatalf("%v: %s (%v), not %s; vault asked: %v", c.provider, got, err, c.want, asked)
		}
	}
}

func TestANumberIsWrittenAsTheCanonicalWritesIt(t *testing.T) {
	negzero := math.Copysign(0, -1)
	tenth := 0.1
	sum := tenth + 0.2
	for _, c := range []struct {
		value any
		text  string
	}{
		{math.Pow(2, 63), "9223372036854776000"},
		{int64(math.MaxInt64), "9223372036854776000"},
		{uint64(math.MaxUint64), "18446744073709552000"},
		{math.Pow(2, 62), "4611686018427388000"},
		{1e21, "1e+21"},
		{1e20, "100000000000000000000"},
		{1e19, "10000000000000000000"},
		{1e-7, "1e-7"},
		{0.000001, "0.000001"},
		{negzero, "0"},
		{5e-324, "5e-324"},
		{math.MaxFloat64, "1.7976931348623157e+308"},
		{sum, "0.30000000000000004"},
		{100.0, "100"},
		{-1234567.5, "-1234567.5"},
		{math.Ldexp(1, -25), "2.9802322387695312e-8"},
		{82575135323620.125, "82575135323620.12"},
		{math.Ldexp(1, -44), "5.684341886080802e-14"},
		{float32(0.1), "0.10000000149011612"},
		{-42, "-42"},
		{uint8(255), "255"},
		{math.NaN(), "null"},
		{math.Inf(1), "null"},
		{math.Inf(-1), "null"},
		{[]float64{negzero, math.NaN(), 1e21}, "[0,null,1e+21]"},
		{[3]int64{1 << 62, math.MinInt64, 7}, "[4611686018427388000,-9223372036854776000,7]"},
		{map[string]int64{"b": math.MaxInt64, "a": -1}, `{"a":-1,"b":9223372036854776000}`},
		{map[string]any{"list": []uint64{math.MaxUint64}}, `{"list":[18446744073709552000]}`},
	} {
		if got := station.CanonicalSerialize(c.value); c.text != got {
			t.Errorf("%#v: %s, not %s", c.value, got, c.text)
		}
	}

	parsed, _, err := station.ParseConfig([]byte(`{"tiny":5e-324,"limit":9223372036854775807,`+
		`"over":1e400,"under":-1e400,"u64":18446744073709551615,"big":99999999999999999999999,"negzero":-0}`), "")
	if got := station.CanonicalSerialize(parsed); nil != err || `{"big":1e+23,"limit":9223372036854776000,"negzero":0,`+
		`"over":null,"tiny":5e-324,"u64":18446744073709552000,"under":null}` != got {
		t.Errorf("document: %s %v", got, err)
	}

	env := station.EnvelopeOf("http://api.test/", "GET", map[string]any{
		"x-big": math.Pow(2, 63), "x-int": int64(math.MaxInt64), "x-small": 1e-7, "x-zero": negzero,
		"x-nan": math.NaN(), "x-inf": math.Inf(1), "x-over": math.Inf(-1), "x-list": []any{1e21, sum},
	}, nil, nil)
	for name, want := range map[string]any{
		"x-big": "9223372036854776000", "x-int": "9223372036854776000", "x-small": "1e-7", "x-zero": "0",
		"x-nan": "NaN", "x-inf": "Infinity", "x-over": "-Infinity", "x-list": []string{"1e+21", "0.30000000000000004"},
	} {
		if !reflect.DeepEqual(want, env.Headers[name]) {
			t.Errorf("header %s: %v, not %v", name, env.Headers[name], want)
		}
	}

	config := fakeConfig("acme", "Acme", false)
	config["main"].(map[string]any)["version"] = 1234567.5
	config["main"].(map[string]any)["target"] = math.Pow(2, 62)
	config["options"].(map[string]any)["server"] = map[string]any{
		"port": int64(math.MaxInt64), "scale": math.Pow(2, 63), "zero": negzero}
	config["feature"].(map[string]any)["test"] = map[string]any{"transport": 1e-7}
	descriptor, _ := station.NormalizeDescriptor(config, nil)
	canonical := station.CanonicalSerialize(descriptor)
	for _, want := range []string{`"version":"1234567.5"`, `"target":"4611686018427388000"`,
		`{"name":"port","value":"9223372036854776000"}`, `{"name":"scale","value":"9223372036854776000"}`,
		`{"name":"zero","value":"0"}`, `"transport":"1e-7"`} {
		if !strings.Contains(canonical, want) {
			t.Errorf("descriptor lacks %s: %s", want, canonical)
		}
	}
}
