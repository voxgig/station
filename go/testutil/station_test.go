package station_test

import (
	"encoding/hex"
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"reflect"
	"sort"
	"strconv"
	"strings"
	"sync"
	"testing"

	omni "github.com/voxgig/omni/go"
	"github.com/voxgig/sekreto/go/sekreto"
	"github.com/voxgig/station/go/station"
)

// Find the shared spec directory by walking up from the working directory.
func findspec(name string) (string, error) {
	dir, err := os.Getwd()
	if nil != err {
		return "", err
	}

	for i := 0; i < 8; i++ {
		cand := filepath.Join(dir, "spec", name)
		if _, err := os.Stat(cand); nil == err {
			return cand, nil
		}
		dir = filepath.Dir(dir)
	}

	return "", os.ErrNotExist
}

func specfile(t *testing.T, name string) string {
	t.Helper()
	file, err := findspec(name)
	if nil != err {
		t.Fatalf("station: spec not found: %s: %v", name, err)
	}
	return file
}

func entrymap(value any) map[string]any {
	out, _ := value.(map[string]any)
	return out
}

// Spec nulls arrive as omni's NULLMARK sentinel; restore them so the
// subject sees what the spec means.
func denull(value any) any {
	switch v := value.(type) {
	case string:
		if omni.NULLMARK == v {
			return nil
		}
		return v
	case []any:
		out := make([]any, len(v))
		for i, item := range v {
			out[i] = denull(item)
		}
		return out
	case map[string]any:
		out := map[string]any{}
		for k, item := range v {
			out[k] = denull(item)
		}
		return out
	}
	return value
}

func denullmap(value any) map[string]any {
	out, _ := denull(value).(map[string]any)
	return out
}

var (
	orderOnce  sync.Once
	orderIndex = map[string][]string{}
	orderErr   error
)

func mergedOrder(in any) ([]string, bool) {
	orderOnce.Do(func() {
		file, err := findspec("station.json")
		if nil != err {
			orderErr = err
			return
		}
		text, err := os.ReadFile(file)
		if nil != err {
			orderErr = err
			return
		}
		parsed, order, err := station.ParseOrdered(text)
		if nil != err {
			orderErr = err
			return
		}
		set, _ := getpath(parsed, "primary", "station", "feature", "set").([]any)
		setorder := order.At("primary", "station", "feature", "set")
		for i, raw := range set {
			entry, is := raw.(map[string]any)
			if !is {
				continue
			}
			if _, has := entry["in"]; !has {
				continue
			}
			key := station.CanonicalSerialize(entry["in"])
			orderIndex[key] = setorder.Item(i).At("in", "merged").Keys()
		}
	})
	if nil != orderErr {
		return nil, false
	}
	order, has := orderIndex[station.CanonicalSerialize(in)]
	return order, has
}

func errtext(err error) string {
	if nil == err {
		return "none"
	}
	return err.Error()
}

func getpath(node any, path ...string) any {
	at := node
	for _, key := range path {
		asmap, is := at.(map[string]any)
		if !is {
			return nil
		}
		at = asmap[key]
	}
	return at
}

// --- the subjects, adapted to the omni calling convention ---

var (
	SECRETNAME = omni.Subject(func(args ...any) (any, error) {
		entry := entrymap(args[0])
		slug := entry["slug"]
		secretname := ""
		if text, is := slug.(string); is {
			index, _ := entry["index"].(float64)
			named, err := station.SecretnameOf(text, int(index),
				denull(entry["secret"]), denull(entry["option"]))
			if nil != err {
				return nil, err
			}
			secretname = named
		}
		envkey, err := sekreto.EnvKey(secretname, "")
		if nil != err {
			return nil, err
		}
		return map[string]any{
			"envtoken":   station.Envtoken(slug),
			"secretname": secretname,
			"envkey":     envkey,
		}, nil
	})

	PLACEHOLDER = omni.Subject(func(args ...any) (any, error) {
		name, _ := args[0].(string)
		return station.PlaceholderFor(name), nil
	})

	SUBSTITUTE = omni.Subject(func(args ...any) (any, error) {
		entry := entrymap(args[0])
		fullurl, _ := entry["url"].(string)
		placeholder, _ := entry["placeholder"].(string)
		value, _ := entry["value"].(string)
		sent, headers := station.Substitute(
			fullurl, entrymap(entry["headers"]), placeholder, value)
		return map[string]any{"url": sent, "headers": headers}, nil
	})

	CONSTRUCT = omni.Subject(func(args ...any) (any, error) {
		spec := denullmap(args[0])
		return plain(station.Construct(spec, station.PlaceholderFor(textat(spec, "plugin")))), nil
	})

	FILL = omni.Subject(func(args ...any) (any, error) {
		in := denullmap(args[0])
		var place *station.Place
		if at := entrymap(in["place"]); nil != at {
			place = &station.Place{In: textat(at, "in"), Name: textat(at, "name"),
				Prefix: textat(at, "prefix")}
		}
		var defurl *string
		if text, is := in["defurl"].(string); is {
			defurl = &text
		}
		out := station.Fill(place, textat(in, "placeholder"), textat(in, "url"), defurl,
			entrymap(in["headers"]))
		shown := map[string]any{"url": out.URL, "headers": out.Headers}
		if nil != out.Defurl {
			shown["defurl"] = *out.Defurl
		}
		return plain(shown), nil
	})

	ALLOW = omni.Subject(func(args ...any) (any, error) {
		in := denullmap(args[0])
		return station.AllowCheck(in["allow"], opref(in["op"]), textat(in, "method")), nil
	})

	DESCRIPTOR = omni.Subject(func(args ...any) (any, error) {
		entry := entrymap(args[0])
		descriptor, _ := station.NormalizeDescriptor(
			denullmap(entry["config"]), entrymap(entry["feature"]))
		return descriptor, nil
	})

	DESCRIPTORWARNINGS = omni.Subject(func(args ...any) (any, error) {
		entry := entrymap(args[0])
		_, warnings := station.NormalizeDescriptor(
			denullmap(entry["config"]), entrymap(entry["feature"]))
		return len(warnings), nil
	})

	CANONICAL = omni.Subject(func(args ...any) (any, error) {
		return station.CanonicalSerialize(denull(args[0])), nil
	})

	CONFIG = omni.Subject(func(args ...any) (any, error) {
		raw := denull(args[0])
		if text, is := args[0].(string); is {
			parsed, _, err := station.ParseConfig([]byte(text), "")
			if nil != err {
				return nil, err
			}
			raw = parsed
		}
		return station.ValidateConfig(station.NormalizeConfig(raw))
	})

	// The §3.3 merge, and the whole of this port's profile contract. A
	// `ref` asks for the options that named instance is constructed with.
	INSTANCE = omni.Subject(func(args ...any) (any, error) {
		entry := entrymap(args[0])
		profileName, _ := entry["profile"].(string)
		resolved, err := station.ResolveProfile(denullmap(entry["config"]), profileName)
		if nil != err {
			return nil, err
		}
		if ref, named := entry["ref"].(string); named {
			return station.InstanceOptions(
				station.BlockOf(resolved, ref), denullmap(entry["opts"])), nil
		}
		api := map[string]any{}
		for slug, one := range resolved.Api {
			api[slug] = one
		}
		sdk := map[string]any{}
		for ref, one := range resolved.Sdk {
			sdk[ref] = one
		}
		return map[string]any{
			"name":      resolved.Name,
			"providers": resolved.Providers,
			"api":       api,
			"sdk":       sdk,
		}, nil
	})

	// §6.1's `as` rule: pure over (api, opts), so it is corpus-shaped
	// rather than driver-shaped even though it decides a registry key.
	INSTANCEREF = omni.Subject(func(args ...any) (any, error) {
		entry := entrymap(args[0])
		api, _ := entry["api"].(string)
		return station.InstanceRef(api, entrymap(entry["opts"]))
	})

	// §8's pure half: the merge, the §8.4 order resolution, and the §8.5
	// option checker. `check` selects the checker, `merged` the resolver,
	// anything else the merge.
	FEATURE = omni.Subject(func(args ...any) (any, error) {
		entry := entrymap(args[0])
		if raw, has := entry["check"]; has && nil != raw && omni.NULLMARK != raw {
			faults := station.CheckFeatures(denullmap(raw),
				map[string]any{"features": denull(entry["features"])})
			out := []any{}
			for _, f := range faults {
				one := map[string]any{"code": f.Code, "feature": f.Feature}
				if "" != f.Key {
					one["key"] = f.Key
				}
				if true == entry["message"] {
					one["message"] = f.Message
				}
				out = append(out, one)
			}
			return out, nil
		}
		if raw, has := entry["merged"]; has && nil != raw && omni.NULLMARK != raw {
			merged := denullmap(raw)
			declared, found := mergedOrder(entry)
			if !found {
				return nil, errors.New("station: no authored key order for " +
					station.CanonicalSerialize(entry) + " (orderErr: " +
					errtext(orderErr) + ")")
			}
			ordered, err := station.ResolveOrder(merged, declared)
			if nil != err {
				return nil, err
			}
			if err := station.CheckPin(ordered); nil != err {
				return nil, err
			}
			return station.FeatureNames(ordered), nil
		}
		api, _ := entry["api"].(string)
		ref, _ := entry["ref"].(string)
		return station.MergeFeatures(station.FeatureSources(
			denullmap(entry["base"]), denullmap(entry["overlay"]), api, ref)), nil
	})

	ERRORS = omni.Subject(func(args ...any) (any, error) {
		code, _ := args[0].(string)
		return station.IsKnownCode(code), nil
	})

	EVENT = omni.Subject(func(args ...any) (any, error) {
		return eventsOf(denullmap(args[0]))
	})

	INJECT = omni.Subject(func(args ...any) (any, error) {
		return injectOf(denullmap(args[0]))
	})

	ORDER = omni.Subject(func(args ...any) (any, error) {
		return orderOf(denullmap(args[0]))
	})

	SCRUB = omni.Subject(func(args ...any) (any, error) {
		return scrubOf(denullmap(args[0]))
	})

	SOLO = omni.Subject(func(args ...any) (any, error) {
		return soloOf(denullmap(args[0]))
	})

	DEGRADE = omni.Subject(func(args ...any) (any, error) {
		return plain(degrade(denullmap(args[0]))), nil
	})

	ENVELOPE = omni.Subject(func(args ...any) (any, error) {
		out, err := envelope(denullmap(args[0]))
		if nil != err {
			return nil, err
		}
		return plain(out), nil
	})

	REDACT = omni.Subject(func(args ...any) (any, error) {
		in := denullmap(args[0])
		put := station.Placed(textat(in, "rung"), textat(in, "url"),
			entrymap(in["headers"]), textat(in, "placeholder"), textat(in, "value"),
			in["carries"])
		if "" != put.Gap {
			return map[string]any{"gap": put.Gap}, nil
		}
		out := map[string]any{"headers": put.Headers, "redact": put.Redact}
		if nil != put.Credential {
			out["credential"] = *put.Credential
		}
		return plain(out), nil
	})
)

type fakeSDK struct{ fetcher station.TransportFunc }

// An operation the spec names, as the allowlist reads it.
func opref(value any) *station.OpRef {
	op := entrymap(value)
	if nil == op {
		return nil
	}
	return &station.OpRef{Entity: textat(op, "entity"), Name: textat(op, "name"),
		Action: textat(op, "action")}
}

// The station entry of options built through st, whose construction took
// the given credentials out: the registration that binds it hoists them.
func constructed(st *station.Station, credentials map[string]any) map[string]any {
	return entrymap(entrymap(st.Options(credentials)["feature"])["station"])
}

// One instance of a fake SDK, solo: one request through its transport, or one
// operation through its hooks. The events of that kind, less clock and corr.
func eventsOf(in map[string]any) (any, error) {
	st, err := station.New(&station.Options{NoConfig: true})
	if nil != err {
		return nil, err
	}
	defer st.Close()

	slug := textat(in, "plugin")
	client := &fakeSDK{fetcher: func(any, string, map[string]any) (any, error) {
		return map[string]any{"status": 200, "headers": map[string]any{"content-length": "0"}}, nil
	}}
	inner := client.fetcher
	fopts := map[string]any{"active": true, "calleropts": map[string]any{}, "station": st}
	binding := station.Bind(&station.BindSpec{
		Client: client,
		Config: map[string]any{
			"main":    map[string]any{"name": slug, "slug": slug, "version": "1.0.0", "target": "go"},
			"options": map[string]any{},
			"entity":  map[string]any{},
		},
		SDKOptions:   map[string]any{"feature": map[string]any{"station": fopts}},
		FeatureOpts:  fopts,
		FeatureNames: []string{"station"},
		Mode:         func() string { return "test" },
		Fetch: func(opctx any, fullurl string, fetchdef map[string]any) (any, error) {
			return inner(opctx, fullurl, fetchdef)
		},
		SetFetch: func(next station.TransportFunc) { client.fetcher = next },
	})

	kind := "op"
	if http := entrymap(in["http"]); nil != http {
		kind = "http"
		_, err := client.fetcher(nil, textat(http, "url"),
			map[string]any{"method": textat(http, "method")})
		if nil != err {
			return nil, err
		}
	} else {
		op := entrymap(in["op"])
		opctx := &struct{ int }{}
		info := station.OpInfo{Entity: textat(op, "entity"), Op: textat(op, "name")}
		for _, stage := range texts(op["stages"]) {
			hook, outcome, _ := strings.Cut(stage, ":")
			switch hook {
			case "PrePoint":
				binding.PrePoint(opctx)
			case "PreDone":
				info.Outcome = outcome
				binding.PreDone(opctx, info)
			case "PreUnexpected":
				binding.PreUnexpected(opctx, info)
			}
		}
	}

	out := []any{}
	for _, ev := range st.Events() {
		if kind != ev.Kind {
			continue
		}
		shown := map[string]any{"kind": ev.Kind, "plugin": ev.Plugin, "api": ev.API}
		if "http" == kind {
			shown["http"] = map[string]any{"method": ev.HTTP.Method, "host": ev.HTTP.Host,
				"path": ev.HTTP.Path, "status": ev.HTTP.Status}
		} else {
			shown["op"] = map[string]any{"entity": ev.Op.Entity, "op": ev.Op.Op,
				"outcome": ev.Op.Outcome}
		}
		out = append(out, shown)
	}
	return plain(out), nil
}

// One request through a fake SDK's transport, its credentials held by
// position, which construction took out: what the inner transport is
// handed, and what the SDK's own fetchdef and options hold after it.
func injectOf(in map[string]any) (any, error) {
	st, err := station.New(&station.Options{NoConfig: true})
	if nil != err {
		return nil, err
	}
	defer st.Close()

	slug := textat(in, "plugin")
	var sent any
	client := &fakeSDK{fetcher: func(_ any, fullurl string, fetchdef map[string]any) (any, error) {
		sent = plain(map[string]any{
			"url": fullurl, "defurl": fetchdef["url"], "headers": fetchdef["headers"]})
		return map[string]any{"status": 200, "headers": map[string]any{"content-length": "0"}}, nil
	}}
	inner := client.fetcher
	config := map[string]any{}
	for k, v := range entrymap(in["config"]) {
		config[k] = v
	}
	config["main"] = map[string]any{"name": slug, "slug": slug, "version": "1.0.0", "target": "go"}
	config["entity"] = map[string]any{}

	descriptor, _ := station.NormalizeDescriptor(config, nil)
	ids := station.CredentialOptionsOf(entrymap(descriptor["auth"]))
	held := map[string]any{}
	for i, value := range in["held"].([]any) {
		if i < len(ids) {
			held[ids[i]] = value
		}
	}
	fopts := constructed(st, held)

	options := entrymap(plain(in["options"]))
	mode := textat(in, "mode")
	station.Bind(&station.BindSpec{
		Client:       client,
		Config:       config,
		SDKOptions:   options,
		FeatureOpts:  fopts,
		FeatureNames: []string{"station"},
		Mode:         func() string { return mode },
		Fetch: func(opctx any, fullurl string, fetchdef map[string]any) (any, error) {
			return inner(opctx, fullurl, fetchdef)
		},
		SetFetch: func(next station.TransportFunc) { client.fetcher = next },
	})

	fetchdef := entrymap(in["fetchdef"])
	if _, err := client.fetcher(nil, textat(in, "url"), fetchdef); nil != err {
		return nil, err
	}
	return plain(map[string]any{
		"sent": sent,
		"kept": map[string]any{
			"headers": fetchdef["headers"], "options": options, "url": fetchdef["url"]},
	}), nil
}

// One instance of a fake SDK, live with auth, constructed through st with a
// resident credential, which the binding hoists.
func bindResident(st *station.Station, slug string, apikey string,
	fetch station.TransportFunc) *fakeSDK {
	client := &fakeSDK{fetcher: fetch}
	inner := client.fetcher
	fopts := constructed(st, map[string]any{"apikey": apikey})
	station.Bind(&station.BindSpec{
		Client: client,
		Config: map[string]any{
			"main": map[string]any{"name": slug, "slug": slug, "version": "1.0.0", "target": "go"},
			"options": map[string]any{"server": map[string]any{},
				"auth": map[string]any{"prefix": "Bearer"}},
			"entity": map[string]any{},
		},
		SDKOptions:   map[string]any{"feature": map[string]any{"station": fopts}},
		FeatureOpts:  fopts,
		FeatureNames: []string{"station"},
		Mode:         func() string { return "live" },
		Fetch: func(opctx any, fullurl string, fetchdef map[string]any) (any, error) {
			return inner(opctx, fullurl, fetchdef)
		},
		SetFetch: func(next station.TransportFunc) { client.fetcher = next },
	})
	return client
}

// One instance of a fake SDK, live, constructed without station: its config's
// options, needs and schemes as given, else auth with the prefix Bearer, and
// the credential its own options keep.
func bindOwn(st *station.Station, slug string, given map[string]any,
	options map[string]any, fetch station.TransportFunc) *fakeSDK {
	client := &fakeSDK{fetcher: fetch}
	inner := client.fetcher
	config := map[string]any{"options": map[string]any{"server": map[string]any{},
		"auth": map[string]any{"prefix": "Bearer"}}}
	for k, v := range given {
		config[k] = v
	}
	config["main"] = map[string]any{"name": slug, "slug": slug, "version": "1.0.0", "target": "go"}
	config["entity"] = map[string]any{}
	station.Bind(&station.BindSpec{
		Client:       client,
		Config:       config,
		SDKOptions:   options,
		FeatureOpts:  map[string]any{"active": true, "calleropts": map[string]any{}, "station": st},
		FeatureNames: []string{"station"},
		Mode:         func() string { return "live" },
		Fetch: func(opctx any, fullurl string, fetchdef map[string]any) (any, error) {
			return inner(opctx, fullurl, fetchdef)
		},
		SetFetch: func(next station.TransportFunc) { client.fetcher = next },
	})
	return client
}

// A text through the scrub, the held values hoisted; or one request through a
// fake SDK's transport, its credential resident in options.apikey or kept in
// its own options, that fails quoting the URLs it was handed, and a header
// where one is named, or answers: the error the SDK sees, the http and error
// events, and whether every event reads clean.
func scrubOf(in map[string]any) (any, error) {
	st, err := station.New(&station.Options{NoConfig: true})
	if nil != err {
		return nil, err
	}
	defer st.Close()

	if text, ok := in["text"].(string); ok {
		held, _ := in["held"].([]any)
		for i, value := range held {
			bindResident(st, "held"+strconv.Itoa(i), value.(string),
				func(any, string, map[string]any) (any, error) { return nil, nil })
		}
		return st.Redact(text), nil
	}

	answer := entrymap(in["answer"])
	fetch := func(_ any, fullurl string, fetchdef map[string]any) (any, error) {
		if fail, _ := answer["fail"].(bool); fail {
			defurl, _ := fetchdef["url"].(string)
			quoted := ""
			if quote := textat(answer, "quote"); "" != quote {
				quoted = " " + quote + ": " + textat(entrymap(fetchdef["headers"]), quote)
			}
			return nil, errors.New("failed: GET " + fullurl + " (" + defurl + ")" + quoted)
		}
		body := textat(answer, "body")
		return map[string]any{"status": numat(answer, "status"), "body": body,
			"headers": map[string]any{"content-length": strconv.Itoa(len(body))}}, nil
	}
	var client *fakeSDK
	if apikey, resident := in["apikey"].(string); resident {
		client = bindResident(st, textat(in, "plugin"), apikey, fetch)
	} else {
		client = bindOwn(st, textat(in, "plugin"), entrymap(in["config"]),
			entrymap(plain(in["options"])), fetch)
	}

	out := map[string]any{}
	if _, failure := client.fetcher(nil, textat(in, "url"), entrymap(in["fetchdef"])); nil != failure {
		out["err"] = failure.Error()
	}
	every, _ := json.Marshal(st.Events())
	events := []any{}
	for _, ev := range st.Events() {
		switch ev.Kind {
		case "http":
			events = append(events, map[string]any{"kind": "http", "status": ev.HTTP.Status})
		case "error":
			events = append(events, map[string]any{"kind": "error", "message": ev.Err.Message})
		}
	}
	out["events"] = events
	out["clean"] = string(every) == st.Redact(string(every))
	return plain(out), nil
}

type soloCtx struct{ op *station.OpRef }

// One request through a fake SDK's transport with no proxy anywhere, the
// instance's block in the station's profile, as the operation `op` where it
// is given: how many requests reached the wire, the error the SDK gets
// back, and the http and error events.
func soloOf(in map[string]any) (any, error) {
	slug := textat(in, "plugin")
	block := entrymap(in["block"])
	if nil == block {
		block = map[string]any{}
	}
	st, err := station.New(&station.Options{Proxy: textat(in, "proxy"), Config: map[string]any{
		"station":  1,
		"profiles": map[string]any{"default": map[string]any{"sdk": map[string]any{slug: block}}},
	}})
	if nil != err {
		return nil, err
	}
	defer st.Close()

	sent := 0
	client := &fakeSDK{fetcher: func(any, string, map[string]any) (any, error) {
		sent++
		return map[string]any{"status": 200}, nil
	}}
	inner := client.fetcher
	sdkopts := map[string]any{"server": map[string]any{}}
	if auth, _ := in["auth"].(bool); auth {
		sdkopts["auth"] = map[string]any{"prefix": "Bearer"}
	}
	fopts := map[string]any{"active": true, "calleropts": map[string]any{}, "station": st}
	mode := textat(in, "mode")
	station.Bind(&station.BindSpec{
		Client: client,
		Config: map[string]any{
			"main":    map[string]any{"name": slug, "slug": slug, "version": "1.0.0", "target": "go"},
			"options": sdkopts,
			"entity":  map[string]any{},
		},
		SDKOptions:   map[string]any{"feature": map[string]any{"station": fopts}},
		FeatureOpts:  fopts,
		FeatureNames: []string{"station"},
		Mode:         func() string { return mode },
		Fetch: func(opctx any, fullurl string, fetchdef map[string]any) (any, error) {
			return inner(opctx, fullurl, fetchdef)
		},
		SetFetch: func(next station.TransportFunc) { client.fetcher = next },
		OpOf: func(opctx any) *station.OpRef {
			if one, is := opctx.(*soloCtx); is {
				return one.op
			}
			return nil
		},
	})

	var opctx any
	if op := opref(in["op"]); nil != op {
		opctx = &soloCtx{op: op}
	}
	out := map[string]any{}
	fetchdef := map[string]any{"method": "GET", "headers": map[string]any{}}
	if _, failure := client.fetcher(opctx, textat(in, "url"), fetchdef); nil != failure {
		out["err"] = failure.Error()
	}
	events := []any{}
	for _, ev := range st.Events() {
		switch ev.Kind {
		case "http":
			events = append(events, map[string]any{"kind": "http", "status": ev.HTTP.Status})
		case "error":
			events = append(events, map[string]any{
				"kind": "error", "code": ev.Err.Code, "message": ev.Err.Message})
		}
	}
	out["sent"] = sent
	out["events"] = events
	return plain(out), nil
}

// A fake SDK whose features init in the order given, each wrapping the
// transport the one before it left, then each request as one operation: what
// reached the wire, and the http and op events station saw.
func orderOf(in map[string]any) (any, error) {
	st, err := station.New(&station.Options{NoConfig: true})
	if nil != err {
		return nil, err
	}
	defer st.Close()

	slug := textat(in, "plugin")
	features := texts(in["features"])
	statuses, _ := in["statuses"].([]any)
	answer := func(status int) (any, error) {
		return map[string]any{"status": status, "headers": map[string]any{"content-length": "0"}}, nil
	}
	statusOf := func(res any) int {
		status, _ := entrymap(res)["status"].(int)
		return status
	}
	sent := 0
	client := &fakeSDK{fetcher: func(any, string, map[string]any) (any, error) {
		status := 200
		if sent < len(statuses) {
			num, _ := statuses[sent].(float64)
			status = int(num)
		}
		sent++
		return answer(status)
	}}
	mode := "live"
	for _, name := range features {
		if "test" == name {
			mode = "test"
		}
	}

	var binding *station.FeatureBinding
	for _, name := range features {
		inner := client.fetcher
		switch name {
		case "station":
			fopts := map[string]any{"active": true, "calleropts": map[string]any{}, "station": st}
			binding = station.Bind(&station.BindSpec{
				Client: client,
				Config: map[string]any{
					"main":    map[string]any{"name": slug, "slug": slug, "version": "1.0.0", "target": "go"},
					"options": map[string]any{},
					"entity":  map[string]any{},
				},
				SDKOptions:   map[string]any{"feature": map[string]any{"station": fopts}},
				FeatureOpts:  fopts,
				FeatureNames: features,
				Mode:         func() string { return mode },
				Fetch: func(opctx any, fullurl string, fetchdef map[string]any) (any, error) {
					return inner(opctx, fullurl, fetchdef)
				},
				SetFetch: func(next station.TransportFunc) { client.fetcher = next },
			})
		case "test":
			client.fetcher = func(any, string, map[string]any) (any, error) { return answer(200) }
		case "retry":
			client.fetcher = func(opctx any, fullurl string, fetchdef map[string]any) (any, error) {
				res, err := inner(opctx, fullurl, fetchdef)
				for i := 0; i < 2 && nil == err && 503 == statusOf(res); i++ {
					res, err = inner(opctx, fullurl, fetchdef)
				}
				return res, err
			}
		case "cache":
			memo := map[string]any{}
			client.fetcher = func(opctx any, fullurl string, fetchdef map[string]any) (any, error) {
				if res, hit := memo[fullurl]; hit {
					return res, nil
				}
				res, err := inner(opctx, fullurl, fetchdef)
				if nil == err {
					memo[fullurl] = res
				}
				return res, err
			}
		}
	}

	for i := 0; i < numat(in, "requests"); i++ {
		opctx := &struct{ int }{i}
		binding.PrePoint(opctx)
		res, err := client.fetcher(opctx, "https://api.example.com/v1/notes",
			map[string]any{"method": "GET"})
		if nil != err {
			return nil, err
		}
		outcome := "ok"
		if 400 <= statusOf(res) {
			outcome = "err"
		}
		binding.PreDone(opctx, station.OpInfo{Entity: "note", Op: "list", Outcome: outcome})
	}

	events := []any{}
	for _, ev := range st.Events() {
		switch ev.Kind {
		case "http":
			events = append(events, map[string]any{"kind": ev.Kind, "status": ev.HTTP.Status})
		case "op":
			events = append(events, map[string]any{"kind": ev.Kind, "outcome": ev.Op.Outcome})
		}
	}
	return plain(map[string]any{"sent": sent, "events": events}), nil
}

// omni compares maps, lists and numbers only in the types JSON decodes to.
func plain(value any) any {
	text, err := json.Marshal(value)
	if nil != err {
		return value
	}
	var out any
	if nil != json.Unmarshal(text, &out) {
		return value
	}
	return out
}

func textat(node map[string]any, key string) string {
	text, _ := node[key].(string)
	return text
}

func numat(node map[string]any, key string) int {
	num, _ := node[key].(float64)
	return int(num)
}

func texts(value any) []string {
	list, _ := value.([]any)
	out := make([]string, 0, len(list))
	for _, item := range list {
		text, _ := item.(string)
		out = append(out, text)
	}
	return out
}

func decision(next station.Decision) map[string]any {
	out := map[string]any{}
	if "" != next.Then {
		out["then"] = next.Then
	}
	if "" != next.Raise {
		out["raise"] = next.Raise
	}
	if next.Warn {
		out["warn"] = true
	}
	if next.Detach {
		out["detach"] = true
	}
	return out
}

func degrade(entry map[string]any) any {
	if raw, has := entry["open"]; has {
		in := entrymap(raw)
		token, _ := in["token"].(bool)
		opened := station.Opening(textat(in, "proxy"), textat(in, "env"), token)
		out := map[string]any{"link": opened.Link}
		if "off" != opened.Link {
			out["url"] = opened.URL
		}
		if "solo" == opened.Link {
			out["cause"] = opened.Cause
		}
		return out
	}
	if raw, has := entry["probe"]; has {
		in := entrymap(raw)
		call := station.ProbeRequest(textat(in, "token"), textat(in, "nonce"))
		return map[string]any{"method": call.Method, "path": call.Path, "headers": call.Headers}
	}
	if raw, has := entry["handshake"]; has {
		in := entrymap(raw)
		var health *station.Health
		if got := entrymap(in["health"]); nil != got {
			health = &station.Health{Status: numat(got, "status"),
				Proof: textat(got, "proof"), Body: textat(got, "body")}
		}
		judged := station.Verdict(textat(in, "token"), textat(in, "nonce"), health)
		out := map[string]any{"link": judged.Link}
		if "solo" == judged.Link {
			out["cause"] = judged.Cause
		}
		return out
	}
	if raw, has := entry["route"]; has {
		in := entrymap(raw)
		live, _ := in["live"].(bool)
		return decision(station.Route(textat(in, "proxy"), textat(in, "link"),
			textat(in, "rung"), live))
	}
	if raw, has := entry["aside"]; has {
		in := entrymap(raw)
		return decision(station.Aside(textat(in, "proxy"), textat(in, "rung")))
	}
	if raw, has := entry["after"]; has {
		in := entrymap(raw)
		outcome := station.Outcome{Refused: textat(in, "refused")}
		if lost := entrymap(in["lost"]); nil != lost {
			delivered, _ := lost["delivered"].(bool)
			outcome = station.Outcome{Lost: true, Delivered: delivered}
		}
		return decision(station.After(textat(in, "proxy"), textat(in, "rung"),
			numat(in, "attempt"), outcome))
	}
	if raw, has := entry["reprobe"]; has {
		in := entrymap(raw)
		ever, _ := in["ever"].(bool)
		return station.Reprobes(textat(in, "proxy"), ever)
	}
	waits := []int{}
	for wait := station.BackoffMin; len(waits) < numat(entry, "backoff"); wait = station.NextBackoff(wait) {
		waits = append(waits, wait)
	}
	return waits
}

func envelope(entry map[string]any) (any, error) {
	if raw, has := entry["answer"]; has {
		in := entrymap(raw)
		flat := []string{}
		pairs, _ := in["headers"].([]any)
		for _, pair := range pairs {
			flat = append(flat, texts(pair)...)
		}
		var body []byte
		if text, is := in["body"].(string); is {
			body = []byte(text)
		}
		answer := station.AnswerOf(flat, body)
		switch answer.Kind {
		case "response":
			headers := [][]string{}
			for _, pair := range answer.Headers {
				headers = append(headers, []string{pair[0], pair[1]})
			}
			return map[string]any{"response": map[string]any{
				"status": answer.Status, "headers": headers, "empty": answer.Empty}}, nil
		case "refused":
			return map[string]any{"refused": answer.Code, "message": answer.Message}, nil
		}
		return map[string]any{"lost": map[string]any{"delivered": true}}, nil
	}

	in := entrymap(entry["request"])
	body := in["body"]
	if coded, is := entrymap(body)["hex"].(string); is {
		bytes, err := hex.DecodeString(coded)
		if nil != err {
			return nil, err
		}
		body = bytes
	}
	sent := station.EnvelopeOf(textat(in, "url"), textat(in, "method"),
		entrymap(in["headers"]), body, in["carries"])
	if nil == sent {
		return map[string]any{"gap": "body"}, nil
	}
	var grant, credential *string
	if text, is := in["grant"].(string); is {
		grant = &text
	}
	if text, is := in["credential"].(string); is {
		credential = &text
	}
	forward := station.ForwardHeaders(textat(in, "session"), textat(in, "instance"),
		textat(in, "corr"), grant, texts(in["redact"]), credential)
	return map[string]any{
		"headers":  station.WireHeaders(textat(in, "token"), "/v1/forward", forward),
		"envelope": sent,
	}, nil
}

var DRIVERS = []struct {
	name    string
	subject omni.Subject
}{
	{"secretname", SECRETNAME},
	{"placeholder", PLACEHOLDER},
	{"substitute", SUBSTITUTE},
	{"construct", CONSTRUCT},
	{"fill", FILL},
	{"allow", ALLOW},
	{"descriptor", DESCRIPTOR},
	{"descriptorwarnings", DESCRIPTORWARNINGS},
	{"canonical", CANONICAL},
	{"config", CONFIG},
	{"instance", INSTANCE},
	{"instanceref", INSTANCEREF},
	{"feature", FEATURE},
	{"errors", ERRORS},
	{"event", EVENT},
	{"inject", INJECT},
	{"order", ORDER},
	{"scrub", SCRUB},
	{"solo", SOLO},
	{"degrade", DEGRADE},
	{"envelope", ENVELOPE},
	{"redact", REDACT},
}

var PENDING = []struct {
	name   string
	reason string
}{}

func TestSectionsCovered(t *testing.T) {
	text, err := os.ReadFile(specfile(t, "station.json"))
	if nil != err {
		t.Fatalf("station: cannot read spec: %v", err)
	}
	var spec map[string]any
	if err := json.Unmarshal(text, &spec); nil != err {
		t.Fatalf("station: cannot parse spec: %v", err)
	}

	sections, is := getpath(spec, "primary", "station").(map[string]any)
	if !is {
		t.Fatal("station: spec has no primary.station sections")
	}

	present := []string{}
	for name := range sections {
		present = append(present, name)
	}
	sort.Strings(present)

	covered := []string{}
	for _, driver := range DRIVERS {
		covered = append(covered, driver.name)
	}
	for _, pending := range PENDING {
		covered = append(covered, pending.name)
	}
	sort.Strings(covered)

	if !reflect.DeepEqual(present, covered) {
		t.Fatalf("station: corpus sections not covered\n  present: %v\n  covered: %v",
			present, covered)
	}
}

func TestStation(t *testing.T) {
	runner, err := omni.MakeRunner(specfile(t, "station.json"), nil)
	if nil != err {
		t.Fatalf("station: cannot make runner: %v", err)
	}

	R, err := runner("station", nil)
	if nil != err {
		t.Fatalf("station: cannot resolve spec: %v", err)
	}

	for _, driver := range DRIVERS {
		t.Run(driver.name, func(t *testing.T) {
			set := R.Set(driver.name)
			if nil == set {
				t.Fatalf("station: corpus section missing: %s", driver.name)
			}
			if err := R.RunSet(set, driver.subject); nil != err {
				t.Fatal(err)
			}
		})
	}
}
