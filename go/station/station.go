package station

import (
	"errors"
	"fmt"
	"net/url"
	"os"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"
)

type Options struct {
	// Profile selects the station.json profile ('' = VOXGIG_STATION_PROFILE,
	// else 'default').
	Profile string
	// Proxy is 'auto' (default), 'off', 'require', or a URL. 'require'
	// fails each operation closed until a proxy is attached (§2.1).
	Proxy  string
	Folder string
	// Config, when non-nil, is used instead of loading station.json.
	Config map[string]any
	// NoConfig true means no config at all: skip the disk lookup (the
	// explicit `config: null` of the canonical ts library).
	NoConfig   bool
	RepoScoped *bool
	// Load is ACCEPTED AND INERT here (§6.3, §5.4 item 4): this port has
	// no loader to switch off. The field exists so one config and one
	// call site serve a polyglot fleet.
	Load *bool
}

type PluginEntry struct {
	Name string
	API  string
	// Slug is retained and equals API: it is what `slug` always meant
	// here, and the two are the same string for an untagged instance.
	Slug       string
	Descriptor map[string]any
	Rung       string
	// Secretname is the EFFECTIVE name, resolved once at registration
	// (§7.4). The transport seam reads it from here with no fallback.
	Secretname string
	// Secretnames holds one name per credential, by position: Basic's second
	// is its password (§5.1). Empty at rung none.
	Secretnames []string
	// Place is where the transport puts the placeholder the SDK did not, or nil.
	Place    *Place
	Client   any
	Warnings []string
}

// construction is the handle a construction through station leaves in the
// station entry of the SDK's options: what it took out waits there, out of
// the SDK's reach, for the registration that names the instance (§3.6).
type construction struct {
	st    *Station
	taken map[string]any
	named bool
}

// Instance is one DECLARED instance (design §6.1) - a different question
// from Plugins(), and the answers differ routinely: a lazily-started
// instance is Active and not yet Live.
type Instance struct {
	Name   string         `json:"name"`
	API    string         `json:"api"`
	Active bool           `json:"active"`
	Live   bool           `json:"live"`
	Rung   string         `json:"rung"`
	Block  map[string]any `json:"block"`
}

// FeatureSet is the merged, ordered feature set for one instance, with
// per-value provenance (design §8.7).
type FeatureSet struct {
	Ordered  []string                     `json:"ordered"`
	Merged   map[string]any               `json:"merged"`
	From     map[string]map[string]string `json:"from"`
	Declared []string                     `json:"declared"`
}

type FeatureRow struct {
	Instance string                       `json:"instance"`
	API      string                       `json:"api"`
	Ordered  []string                     `json:"ordered"`
	Merged   map[string]any               `json:"merged"`
	From     map[string]map[string]string `json:"from"`
}

type FeatureFilter struct {
	Instance string
	API      string
	Feature  string
	// Loose matches an instance name OR an api, which is what the string
	// shorthand means.
	Loose bool
}

func LooseFilter(text string) *FeatureFilter {
	return &FeatureFilter{Instance: text, API: text, Loose: true}
}

type CheckFailure struct {
	Name    string `json:"name"`
	Code    string `json:"code"`
	Message string `json:"message"`
}

type CheckResult struct {
	OK     []string       `json:"ok"`
	Failed []CheckFailure `json:"failed"`
}

type WarmResult struct {
	Warmed []string `json:"warmed"`
	Missed []string `json:"missed"`
}

type Status struct {
	Mode    string            `json:"mode"`
	Profile string            `json:"profile"`
	Plugins []PluginStatus    `json:"plugins"`
	Events  EventBufferStatus `json:"events"`
	Proxy   *ProxyStatus      `json:"proxy,omitempty"`
}

type PluginStatus struct {
	Name string `json:"name"`
	API  string `json:"api"`
	Slug string `json:"slug"`
	Rung string `json:"rung"`
}

type describedSDK struct {
	descriptor map[string]any
	warnings   []string
}

// opState carries the per-operation correlation id from the PrePoint
// hook to the transport middleware and the PreDone/PreUnexpected hooks
// (design §3 item 3). Keyed by the SDK's own per-op context value.
type opState struct {
	corr    string
	start   int64
	pending []*countedBody
}

type Station struct {
	mu      sync.Mutex
	opts    Options
	profile *ResolvedProfile
	// raw is the config as written, kept for §8.7's provenance: the
	// resolved profile has already collapsed the levels provenance has
	// to name.
	raw map[string]any
	// raworder is raw's key declaration order (order.go). nil for a
	// config passed in code, which has none.
	raworder   *Order
	repoScoped bool
	broker     *secretBroker
	buffer     *eventBuffer
	registry   map[string]*PluginEntry
	clients    map[string]any
	// aliasOf maps an auto-assigned tag to the DECLARED instance it
	// stands for (§5.3). Beside the registry rather than inside it,
	// because the mapping exists before construction and BlockFor needs
	// it during registration.
	aliasOf         map[string]string
	descriptorCache map[string]*describedSDK
	requireProxy    bool
	proxyMode       string
	link            *proxyLink
	warned          map[string]bool
	waiting         []*countedBody
	closed          bool
	ops             map[any]*opState
	evicted         map[any]*opState
	lastSweep       int64
}

var (
	ambientMu   sync.Mutex
	ambient     *Station
	ambientOpts string
)

// Package-wide so correlation ids stay unique across instances, like the
// canonical library's module-level counter.
var corrMu sync.Mutex
var corrSeq int64

func nextCorr() string {
	corrMu.Lock()
	defer corrMu.Unlock()
	corrSeq++
	return "c" + strconv.FormatInt(corrSeq, 10)
}

func nowMs() int64 {
	return time.Now().UnixMilli()
}

func optsKey(opts *Options) string {
	if nil == opts {
		opts = &Options{}
	}
	key := map[string]any{
		"profile":  opts.Profile,
		"proxy":    opts.Proxy,
		"folder":   opts.Folder,
		"config":   opts.Config,
		"noconfig": opts.NoConfig,
	}
	if nil != opts.RepoScoped {
		key["reposcoped"] = *opts.RepoScoped
	}
	if nil != opts.Load {
		key["load"] = *opts.Load
	}
	return CanonicalSerialize(key)
}

func Open(opts *Options) *Station {
	ambientMu.Lock()
	defer ambientMu.Unlock()

	key := optsKey(opts)
	if nil != ambient {
		if key != ambientOpts {
			panic(fail("station_open_conflict",
				"station.Open() was already called with different options"))
		}
		return ambient
	}

	st, err := New(opts)
	if nil != err {
		panic(err)
	}
	ambient = st
	ambientOpts = key
	return ambient
}

// Current is the ambient instance, or nil - never creates one. The
// generated station feature binds through this when no explicit handle
// rides its options (design §3.1: binding is never implicit; only Open()
// creates the ambient instance).
func Current() *Station {
	ambientMu.Lock()
	defer ambientMu.Unlock()
	return ambient
}

func Reset() {
	ambientMu.Lock()
	defer ambientMu.Unlock()
	ambient = nil
	ambientOpts = ""
}

func New(opts *Options) (*Station, error) {
	if nil == opts {
		opts = &Options{}
	}

	incode := nil != opts.Config
	config := opts.Config
	var raworder *Order
	if !incode && !opts.NoConfig {
		loaded, order, err := LoadConfigOrder(opts.Folder)
		if nil != err {
			return nil, err
		}
		config, raworder = loaded, order
	}

	repoScoped := false
	if nil != opts.RepoScoped {
		repoScoped = *opts.RepoScoped
	} else if incode || opts.NoConfig {
		// NoConfig is the canonical library's explicit `config: null`,
		// which takes the same branch: the application settled the
		// question in code, so there is no file whose location could
		// answer it.
		repoScoped = true
	} else {
		repoScoped = "user" != ConfigScope(opts.Folder)
	}

	if nil != config {
		if _, err := ValidateConfig(NormalizeConfig(config)); nil != err {
			return nil, err
		}
	}

	profile, err := ResolveProfile(config, SelectProfile(opts.Profile))
	if nil != err {
		return nil, err
	}

	broker, err := newSecretBroker(profile.Providers)
	if nil != err {
		return nil, err
	}

	proxy := opts.Proxy
	if "" == proxy {
		proxy = "auto"
	}

	st := &Station{
		opts:            *opts,
		profile:         profile,
		raw:             config,
		raworder:        raworder,
		repoScoped:      repoScoped,
		broker:          broker,
		buffer:          newEventBuffer(1000),
		registry:        map[string]*PluginEntry{},
		clients:         map[string]any{},
		aliasOf:         map[string]string{},
		descriptorCache: map[string]*describedSDK{},
		requireProxy:    "require" == proxy,
		proxyMode:       "auto",
		warned:          map[string]bool{},
		ops:             map[any]*opState{},
	}
	if "off" == proxy || "require" == proxy {
		st.proxyMode = proxy
	}

	// The probe runs in the background (§2.1); absence degrades to solo
	// with a warning naming the cause (§14), and `require` fails each
	// operation instead.
	if "off" != proxy {
		require := st.requireProxy
		root := opts.Folder
		if "" == root {
			root = "."
		}
		st.link = newProxyLink(proxy, func(cause string) {
			warn := "proxy absent (" + cause + "); running solo"
			if require {
				warn = "proxy not attached (" + cause +
					"); every operation fails station_no_proxy until it is"
			}
			st.emit(Event{T: nowMs(), Kind: "station", Meta: map[string]any{"warn": warn}})
		}, AppName(root, os.Args[0]))
		st.buffer.tap(func(ev Event) { st.link.queueEvent(ev, ev.Plugin) })
	}

	// §5.4 item 2: `package` stays in the grammar - one config file
	// serves a polyglot fleet - and is IGNORED HERE, with a warning
	// event at open rather than an error. One event per api, once.
	st.warnPackages()

	return st, nil
}

func (st *Station) RepoScoped() bool {
	return st.repoScoped
}

// Options builds the plain options map a generated constructor already
// accepts: the caller's own opts less every credential, and the activation
// entry (§3.6). It names no instance, so a profile's options and base reach
// the SDK only through OptionsFor.
func (st *Station) Options(extra map[string]any) map[string]any {
	return st.OptionsFor("", extra)
}

// OptionsFor is Options with the INSTANCE NAME the construction
// registers under (§6.1). Go cannot overload on a leading optional
// argument the way the canonical `options(instanceName?, extra?)` does,
// so the name gets its own method and every existing Options({...}) call
// is unchanged.
func (st *Station) OptionsFor(instance string, extra map[string]any) map[string]any {
	return st.assemble(instance, extra, nil)
}

// assemble builds what an SDK is constructed with (§3.6): the block's
// options where the instance is known, every credential taken out, and
// the placeholder where its descriptor is known too. auth is the
// descriptor's, else the registered factory's.
func (st *Station) assemble(instance string, extra map[string]any,
	auth map[string]any) map[string]any {

	names := map[string]any{}
	for _, k := range []string{"as", "instance"} {
		if v, has := extra[k]; has && nil != v {
			names[k] = v
		}
	}
	if "" != instance {
		names["instance"] = instance
	}
	named := stationEntryOf(extra["feature"])
	for k, v := range names {
		named[k] = v
	}
	ref := namedRef(named)
	if "" != ref {
		extra = InstanceOptions(st.BlockFor(ref), extra)
	}

	sdkopts := map[string]any{}
	for k, v := range extra {
		if "as" != k && "instance" != k {
			sdkopts[k] = v
		}
	}
	placeholder := ""
	if "" != ref {
		placeholder = PlaceholderFor(ref)
		if factory := FactoryFor(RefApi(ref)); nil == auth && nil != factory {
			auth = asMap(factory.Descriptor["auth"])
		}
	}
	stripped := Strip(auth, nil != auth, sdkopts, placeholder)

	// calleropts is what the caller passed less its credentials: the
	// entry rides in options an app may print.
	sopts := stationEntryOf(stripped.Options["feature"])
	sopts["active"] = true
	sopts["station"] = &construction{st: st, taken: stripped.Taken, named: "" != ref}
	sopts["calleropts"] = stripped.Calleropts
	for k, v := range names {
		sopts[k] = v
	}
	out := map[string]any{}
	for k, v := range stripped.Options {
		out[k] = v
	}
	out["feature"] = withStation(out["feature"], sopts)
	return out
}

// stationEntryOf copies the caller's station entry, from either form of
// options.feature: sdkgen's ordered list of named entries, or a map.
func stationEntryOf(feature any) map[string]any {
	entry := asMap(asMap(feature)["station"])
	list, isList := feature.([]any)
	for _, f := range list {
		if "station" == asMap(f)["name"] {
			entry = asMap(f)
			break
		}
	}
	own := map[string]any{}
	for k, v := range entry {
		own[k] = v
	}
	if isList {
		delete(own, "name")
	}
	return own
}

// A list is init order as given, so station takes its pinned place itself.
func withStation(feature any, entry map[string]any) any {
	list, isList := feature.([]any)
	if !isList {
		fmap := map[string]any{}
		for k, v := range asMap(feature) {
			fmap[k] = v
		}
		fmap["station"] = entry
		return fmap
	}
	rest := []any{}
	for _, f := range list {
		if "station" != asMap(f)["name"] {
			rest = append(rest, f)
		}
	}
	at := 0
	for i, f := range rest {
		if "test" == asMap(f)["name"] {
			at = i + 1
			break
		}
	}
	named := map[string]any{"name": "station"}
	for k, v := range entry {
		named[k] = v
	}
	placed := append([]any{}, rest[:at]...)
	placed = append(placed, named)
	return append(placed, rest[at:]...)
}

// boundEntry is the registry entry whose client IS this value, or nil.
// Used by Bind for idempotency: a construction that reaches the binding
// twice for one client must no-op the second arrival, while a genuinely
// second client of the same INSTANCE still fails register's name check
// (§10.2).
func (st *Station) boundEntry(client any) *PluginEntry {
	st.mu.Lock()
	defer st.mu.Unlock()
	for _, entry := range st.registry {
		if entry.Client == client {
			return entry
		}
	}
	return nil
}

func (st *Station) BlockFor(name string) map[string]any {
	declared := st.DeclaredRef(name)
	st.mu.Lock()
	defer st.mu.Unlock()
	return BlockOf(st.profile, declared)
}

func (st *Station) DeclaredRef(name string) string {
	st.mu.Lock()
	defer st.mu.Unlock()
	if declared, has := st.aliasOf[name]; has {
		return declared
	}
	return name
}

func (st *Station) register(client any, config map[string]any,
	options map[string]any, fopts map[string]any, pending *construction) *PluginEntry {

	descriptor, warnings := st.describe(config)
	api := asString(descriptor["slug"])

	// §7.5: station knows the instance name before construction begins
	// and passes it through the feature options. A bare build with no
	// name falls back to the api slug, which is today's behaviour and
	// why the single-instance case is unchanged.
	name, err := InstanceRef(api, fopts)
	if nil != err {
		panic(err)
	}

	block := st.BlockFor(name)
	auth := asMap(descriptor["auth"])
	declared := st.DeclaredRef(name)
	option, err := secretOption(declared, fopts["secret"])
	if nil != err {
		panic(err)
	}
	rung := RungOf(auth, SwitchedOff(options), asString(block["resolve"]))

	secretnames := []string{}
	if "none" != rung {
		for i := range CredentialOptionsOf(auth) {
			secretname, err := SecretnameOf(declared, i, block["secret"], option)
			if nil != err {
				panic(err)
			}
			secretnames = append(secretnames, secretname)
		}
	}
	secretname := ""
	if 0 < len(secretnames) {
		secretname = secretnames[0]
	}

	st.mu.Lock()
	if _, has := st.registry[name]; has {
		st.mu.Unlock()
		panic(fail("station_bound_twice",
			"instance \""+name+"\" is already registered; binding one client "+
				"twice is an error (§10.2)"))
	}

	entry := &PluginEntry{
		Name: name, API: api, Slug: api, Descriptor: descriptor, Rung: rung,
		Secretname: secretname, Secretnames: secretnames,
		Place: PlaceOf(auth, options, rung), Client: client, Warnings: warnings,
	}
	st.registry[name] = entry
	st.mu.Unlock()
	if nil != st.link {
		st.link.bind(name, descriptor, declared)
	}

	for _, warning := range warnings {
		st.emit(Event{T: nowMs(), Kind: "station", Plugin: name, API: api,
			Meta: map[string]any{"warn": warning}})
	}
	st.settleCredentials(name, api, auth, options, rung, pending)
	st.emit(Event{
		T: nowMs(), Kind: "construct", Plugin: name, API: api,
		Meta: map[string]any{
			"name":    descriptor["name"],
			"version": descriptor["version"],
			"rung":    rung,
		},
	})

	return entry
}

// What construction took out, now that the instance is known, and what the
// SDK's options still hold: one warning for each (§3.6).
func (st *Station) settleCredentials(name string, api string, auth map[string]any,
	options map[string]any, rung string, pending *construction) {

	placeholder := PlaceholderFor(name)
	var taken map[string]any
	if nil != pending {
		taken = pending.taken
	}
	hoisted, dropped, kept := Classify(auth, taken, options, placeholder, rung)
	ids := CredentialOptionsOf(auth)
	warn := func(text string) {
		st.emit(Event{T: nowMs(), Kind: "station", Plugin: name, API: api,
			Meta: map[string]any{"warn": text}})
	}

	took := make([]string, 0, len(hoisted))
	for option := range hoisted {
		took = append(took, option)
	}
	sort.Strings(took)
	for _, option := range took {
		for i, id := range ids {
			if id == option {
				st.broker.hoist(name, hoisted[option], i)
			}
		}
	}
	if 0 < len(took) {
		warn("a resident credential [" + strings.Join(took, ", ") + "] was hoisted out of " +
			"the SDK's options into the broker, for instance \"" + name + "\", which places " +
			"it on each request; prefer configuring the secret name and letting sekreto " +
			"resolve it")
	}

	for _, option := range kept {
		st.broker.hold(stringText(OptionValue(options, option)))
	}
	// The SDK sends a Basic pair it keeps as one value, which neither half matches.
	if "basic" == asString(auth["kind"]) && 0 < len(ids) && containsString(kept, ids[0]) {
		second := ""
		if 1 < len(ids) && containsString(kept, ids[1]) {
			second = stringText(OptionValue(options, ids[1]))
		}
		st.broker.hold(basicComposite(stringText(OptionValue(options, ids[0])), second))
	}
	found := []string{}
	if 0 < len(kept) {
		why := ""
		if "hmac" == asString(auth["kind"]) {
			why = ", since station does not hold an hmac key"
		}
		found = append(found, "the SDK's options ["+strings.Join(kept, ", ")+"] hold a "+
			"credential station did not put there, which the SDK places itself and "+
			"station holds only to scrub"+why)
	}
	if 0 < len(dropped) {
		found = append(found, "construction took ["+strings.Join(dropped, ", ")+"] out of "+
			"the SDK's options, and instance \""+name+"\" does not use them")
	}
	if 0 == len(found) {
		return
	}
	fix := ""
	if nil == pending {
		fix = "; construct the SDK through station to have it hold the credential"
	} else if !pending.named {
		fix = "; pass { instance: \"" + name + "\" } to name the instance before construction"
	}
	warn(strings.Join(found, "; ") + fix)
}

// §16: an entity operation the allowlist does not admit, refused before its request.
func (st *Station) refused(name string, opOf func(any) *OpRef, opctx any) error {
	policy := asMap(st.BlockFor(name)["policy"])["allow"]
	if nil == policy || nil == opOf {
		return nil
	}
	op := opOf(opctx)
	if nil == op || "" == op.Entity {
		return nil
	}
	code := AllowCheck(policy, op, "")
	if "ok" == code {
		return nil
	}
	err := AllowRefusal(code, name, op, "")
	st.emitErr(name, opctx, err)
	return err
}

// A Basic credential is placed as one value, its second empty where no
// store has it (§5.3).
func (st *Station) credentialOf(entry *PluginEntry) (string, error) {
	first, err := st.broker.value(entry.Name, entry.Secretname, 0)
	if nil != err {
		return "", err
	}
	if "basic" != asString(asMap(entry.Descriptor["auth"])["kind"]) {
		return first, nil
	}
	second := ""
	if 1 < len(entry.Secretnames) {
		got, err := st.broker.value(entry.Name, entry.Secretnames[1], 1)
		var serr *Error
		if nil != err && (!errors.As(err, &serr) || "station_secret_no_value" != serr.Code) {
			return "", err
		}
		second = got
	}
	composite := basicComposite(first, second)
	st.broker.hold(composite)
	return composite, nil
}

// A request whose SDK placed its own credential needs no value (§3.6).
func (st *Station) carries(placeholder string, fullurl string, def map[string]any) bool {
	if Holds(fullurl, asMap(def["headers"]), placeholder) {
		return true
	}
	defurl, is := def["url"].(string)
	return is && Holds(defurl, nil, placeholder)
}

// §5.3: the placeholder where the SDK placed no credential, in the copy.
func (st *Station) filled(entry *PluginEntry, fullurl string,
	def map[string]any) (string, map[string]any) {

	if nil == entry || "none" == entry.Rung || nil == entry.Place {
		return fullurl, def
	}
	var defurl *string
	if text, is := def["url"].(string); is {
		defurl = &text
	}
	out := Fill(entry.Place, PlaceholderFor(entry.Name), fullurl, defurl, asMap(def["headers"]))
	sent := cloneFetchdef(def)
	sent["headers"] = out.Headers
	if nil != out.Defurl {
		sent["url"] = *out.Defurl
	}
	return out.URL, sent
}

func (st *Station) describe(config map[string]any) (map[string]any, []string) {
	slug := asString(asMap(config["main"])["slug"])

	st.mu.Lock()
	if "" != slug {
		if hit, has := st.descriptorCache[slug]; has {
			st.mu.Unlock()
			return hit.descriptor, hit.warnings
		}
	}
	st.mu.Unlock()

	descriptor, warnings := NormalizeDescriptor(config, nil)

	st.mu.Lock()
	defer st.mu.Unlock()
	st.descriptorCache[asString(descriptor["slug"])] = &describedSDK{
		descriptor: descriptor, warnings: warnings,
	}
	return descriptor, warnings
}

func (st *Station) transport(entry *PluginEntry, mode func() string,
	inner TransportFunc, streams func(any) bool, opOf func(any) *OpRef, opctx any,
	fullurl string, fetchdef map[string]any) (any, error) {

	st.settle(opctx)
	name := entry.Name
	rung := entry.Rung
	live := "live" == mode()
	block := st.BlockFor(name)

	// §16: the allowlist, in every mode, before every other check.
	if policy := asMap(block["policy"])["allow"]; nil != policy {
		var op *OpRef
		var err *Error
		if nil != opOf {
			op = opOf(opctx)
		} else {
			err = unnamedOpRefusal(policy, name)
		}
		method := asString(fetchdef["method"])
		if "" == method {
			method = "GET"
		}
		if code := AllowCheck(policy, op, method); nil == err && "ok" != code {
			err = AllowRefusal(code, name, op, method)
		}
		if nil != err {
			st.emitErr(name, opctx, err)
			return nil, err
		}
	}

	// Fail-closed means traffic (§2.1): under `require` every operation
	// waits, bounded, for attachment - the operation path, never the
	// constructor.
	if st.requireProxy && "" != st.routed(rung, live).Raise {
		return nil, st.noProxyRequire(name, opctx)
	}

	// `block` is §16's kill switch; record, replay and mock need a proxy
	// that serves them, so each fails closed here.
	policyMode, hasMode := asMap(block["policy"])["mode"]
	if hasMode && nil != policyMode && "live" != policyMode && live {
		needs := "an attached proxy, and none is attached"
		if nil != st.link && st.link.isAttached() {
			needs = "a proxy that serves it, and the attached one does not"
		}
		err := fail("station_no_proxy", "policy mode \""+fmt.Sprint(policyMode)+
			"\" for plugin \""+name+"\" needs "+needs)
		if "block" == policyMode {
			err = fail("station_blocked", "egress denied: plugin \""+name+
				"\" is policy mode \"block\", the kill switch (§16)")
		}
		st.emitErr(name, opctx, err)
		return nil, err
	}

	hosts, hasHosts := hostsPolicy(block)
	if hasHosts && live {
		hostname := policyHostname(fullurl)
		allowed := false
		for _, host := range hosts {
			if host == hostname {
				allowed = true
				break
			}
		}
		if !allowed {
			err := fail("station_host_allow",
				"egress to \""+hostname+"\" denied by the hosts policy of "+
					"plugin \""+name+"\"")
			st.emitErr(name, opctx, err)
			return nil, err
		}
	}

	senddef := fetchdef
	if hasHosts && live {
		senddef = cloneFetchdef(senddef)
		senddef["redirect"] = "manual"
	}

	next := st.routed(rung, live)
	if "" != next.Raise {
		if st.requireProxy {
			return nil, st.noProxyRequire(name, opctx)
		}
		return nil, st.noProxyR2(name, opctx)
	}
	if "forward" == next.Then && nil != st.link {
		return st.viaProxy(entry, inner, streams, opctx, fullurl, senddef)
	}
	return st.direct(entry, inner, live, opctx, fullurl, senddef)
}

// A transport error, or any error it wraps, may quote the placed URL. Only a
// *url.Error can be rewritten, so an unclean chain is replaced by its text.
func (st *Station) scrubbed(err error, placed bool) error {
	if !placed {
		return err
	}
	for link := err; nil != link; link = errors.Unwrap(link) {
		if urlerr, is := link.(*url.Error); is {
			urlerr.URL = st.Redact(urlerr.URL)
		}
	}
	for link := err; nil != link; link = errors.Unwrap(link) {
		if text := link.Error(); st.Redact(text) != text {
			return errors.New(st.Redact(err.Error()))
		}
	}
	return err
}

// cloneFetchdef copies the fetchdef map; Substitute copies its headers.
// The generated request machinery shares references (fetchdef.headers IS
// spec.headers, and ctrl.explain stores fetchdef by reference before the
// fetcher runs), so an in-place swap would leak the real value into
// ctx/spec/ctrl (design §5.3 copy-on-inject).
func cloneFetchdef(fetchdef map[string]any) map[string]any {
	out := map[string]any{}
	for k, v := range fetchdef {
		out[k] = v
	}
	return out
}

// URL.hostname keeps an IPv6 host's brackets, where url.Hostname drops them.
func policyHostname(fullurl string) string {
	u, err := url.Parse(fullurl)
	if nil != err {
		return ""
	}
	hostname := strings.ToLower(u.Hostname())
	if strings.Contains(hostname, ":") {
		return "[" + hostname + "]"
	}
	return hostname
}

func hostsPolicy(block map[string]any) ([]string, bool) {
	policy := asMap(block["policy"])
	raw, has := policy["hosts"]
	if !has || nil == raw {
		return nil, false
	}
	out := []string{}
	if list, is := raw.([]any); is {
		for _, one := range list {
			if s, is := one.(string); is {
				out = append(out, s)
			}
		}
		return out, true
	}
	if list, is := raw.([]string); is {
		return list, true
	}
	return nil, false
}

func (st *Station) emitHTTP(name string, corr string, fullurl string,
	fetchdef map[string]any, status int, started int64, bytes int64, at int64) {

	// A relative reference parses here but not in the canonical port, so it
	// is reported whole. EscapedPath keeps the escapes that Path decodes.
	host, path := "", withoutUserinfo(fullurl)
	if u, err := url.Parse(fullurl); nil == err && "" != u.Scheme && "" != u.Host {
		host = urlHost(u)
		path = u.EscapedPath()
		if "" == path {
			path = "/"
		}
	}
	method := asString(fetchdef["method"])
	if "" == method {
		method = "GET"
	}
	st.emit(Event{
		T: started, Kind: "http", Plugin: name, API: RefApi(name), Corr: corr,
		HTTP: &HTTPEvent{
			Method: method, Host: host, Path: path, Status: status,
			DurationMs: at - started, Bytes: bytes,
		},
	})
}

var authorityRe = regexp.MustCompile(`^[a-zA-Z][a-zA-Z0-9+.-]*://[^/?#]*`)

// A URL reported whole drops its userinfo, a value no scrub would find.
func withoutUserinfo(text string) string {
	at := strings.LastIndex(authorityRe.FindString(text), "@")
	if -1 == at {
		return text
	}
	return text[:strings.Index(text, "://")+3] + text[at+1:]
}

var defaultPorts = map[string]string{"http": "80", "https": "443"}

// u.Host keeps an explicit default port, which the canonical URL.host drops.
func urlHost(u *url.URL) string {
	host := strings.ToLower(u.Hostname())
	if strings.Contains(host, ":") {
		host = "[" + host + "]"
	}
	port := u.Port()
	if n, err := strconv.Atoi(port); nil == err {
		port = strconv.Itoa(n)
	}
	if "" != port && defaultPorts[u.Scheme] != port {
		host += ":" + port
	}
	return host
}

func (st *Station) emitErr(name string, opctx any, err error) {
	code := ""
	if serr, is := err.(*Error); is {
		code = serr.Code
	}
	message := ""
	if nil != err {
		message = err.Error()
	}
	// §7.3's grouping contract: `plugin` is the INSTANCE and `api` is
	// what groups its siblings. Construction events carrying both while
	// runtime events carried only one is grouping that works exactly
	// until it is used.
	st.emit(Event{
		T: nowMs(), Kind: "error", Plugin: name, API: RefApi(name),
		Corr: st.corrOf(opctx),
		Err: &ErrEvent{
			Code: code,
			// The scrub keeps an upstream echo of a credential out of the
			// event stream (§7 as revised: exact-value, no length floor).
			Message: st.Redact(message),
		},
	})
}

// The canonical library hangs {corr, start} on the SDK's own per-op ctx
// object. A Go struct takes no ad-hoc fields, so the state is keyed by
// the op context value in a station-held map, swept periodically in case
// an op path dies without reaching PreDone or PreUnexpected.
func (st *Station) opStart(opctx any) {
	if nil == opctx {
		return
	}
	now := nowMs()
	st.mu.Lock()
	defer st.mu.Unlock()
	st.sweepOpsLocked(now)
	st.ops[opctx] = &opState{corr: nextCorr(), start: now}
}

func (st *Station) corrOf(opctx any) string {
	if nil == opctx {
		return ""
	}
	st.mu.Lock()
	defer st.mu.Unlock()
	if state := st.opLocked(opctx); nil != state {
		return state.corr
	}
	return ""
}

func (st *Station) opEnd(opctx any) (string, int64, bool) {
	if nil == opctx {
		return "", 0, false
	}
	st.mu.Lock()
	defer st.mu.Unlock()
	state := st.opLocked(opctx)
	if nil == state {
		return "", 0, false
	}
	delete(st.ops, opctx)
	delete(st.evicted, opctx)
	return state.corr, state.start, true
}

func (st *Station) opLocked(opctx any) *opState {
	if state, has := st.ops[opctx]; has {
		return state
	}
	return st.evicted[opctx]
}

// An evicted operation may still be running, so it waits out one sweep.
func (st *Station) sweepOpsLocked(now int64) {
	if 4096 > len(st.ops) || now-st.lastSweep < 60_000 {
		return
	}
	st.lastSweep = now
	st.evicted = map[any]*opState{}
	for key, state := range st.ops {
		if now-state.start > 300_000 {
			st.evicted[key] = state
			delete(st.ops, key)
		}
	}
}

func (st *Station) opEvent(name string, opctx any, info OpInfo, outcome string) {
	st.settle(opctx)
	corr, start, opened := st.opEnd(opctx)
	if !opened {
		return
	}
	duration := nowMs() - start
	st.emit(Event{
		T: nowMs(), Kind: "op", Plugin: name, API: RefApi(name), Corr: corr,
		Op: &OpEvent{
			Entity: info.Entity, Op: info.Op,
			Outcome: outcome, DurationMs: duration,
		},
	})
}

// SDK returns the instance, constructed on first call and CACHED: same
// name -> same client. That caching is what makes "get it where you need
// it" a real instruction - call it in a request handler, in a worker, in
// a test, and the first call pays construction while the rest are a map
// lookup.
func (st *Station) SDK(name string) (any, error) {
	st.mu.Lock()
	cached, has := st.clients[name]
	st.mu.Unlock()
	if has {
		return cached, nil
	}

	client, err := st.Build(name, "", nil)
	if nil != err {
		return nil, err
	}

	st.mu.Lock()
	st.clients[name] = client
	st.mu.Unlock()
	return client, nil
}

func (st *Station) Create(name string, overrides map[string]any) (any, error) {
	return st.Build(name, st.Autotag(name), overrides)
}

func (st *Station) Autotag(name string) string {
	api := RefApi(name)
	st.mu.Lock()
	defer st.mu.Unlock()
	for n := 1; ; n++ {
		ref := api + "$" + strconv.Itoa(n)
		_, live := st.registry[ref]
		_, declared := st.profile.Sdk[ref]
		if !live && !declared {
			return ref
		}
	}
}

// Build is the shared construction path behind SDK and Create. `as` is
// the ASSIGNED tag, or "" when the instance is built under its own name.
func (st *Station) Build(name string, as string, overrides map[string]any) (
	any, error) {

	st.mu.Lock()
	closed := st.closed
	block, declared := st.profile.Sdk[name]
	refs := make([]string, 0, len(st.profile.Sdk))
	for ref := range st.profile.Sdk {
		refs = append(refs, ref)
	}
	st.mu.Unlock()

	if closed {
		return nil, fail("station_no_plugin", "station is closed")
	}
	if !declared {
		sort.Strings(refs)
		return nil, fail("station_no_instance",
			"no declared instance \""+name+"\"; declared: ["+
				strings.Join(refs, ", ")+"]")
	}
	if false == block["active"] {
		return nil, fail("station_instance_inactive",
			"instance \""+name+"\" is declared with `active: false`, which "+
				"bars it from running while keeping it visible in Instances()")
	}

	api := RefApi(name)
	entry, err := st.ResolveFactory(api, block)
	if nil != err {
		return nil, err
	}

	resolved, err := st.FeaturesOf(name)
	if nil != err {
		return nil, err
	}

	// Per-call features join the §8.3 merge last (§3.3 step 9), and are
	// checked with the rest. A map would not carry the order: the
	// generated makeOptions sorts one.
	extra, extraOrder := FeatureMap(overrides["feature"])
	own := extra["station"]
	delete(extra, "station")
	sources := []map[string]any{resolved.Merged, extra}
	merged := MergeFeatures(sources)
	if faults := CheckFeatures(merged, entry.Descriptor); 0 < len(faults) {
		return nil, fail(faults[0].Code, FaultMessages(faults))
	}
	rows, err := orderPinned(merged,
		MergeFeatureOrder(sources, [][]string{resolved.Declared, extraOrder}))
	if nil != err {
		return nil, err
	}
	kept := make([]OrderedFeature, 0, len(rows))
	for _, row := range rows {
		if "station" != row.Name {
			kept = append(kept, row)
		}
	}
	feature := []any{}
	for _, one := range ComposeFeatures(kept) {
		feature = append(feature, one)
	}
	if ownmap, is := own.(map[string]any); is {
		entry := map[string]any{}
		for k, v := range ownmap {
			entry[k] = v
		}
		entry["name"] = "station"
		feature = append(feature, entry)
	}

	opts := InstanceOptions(block, overrides)
	opts["feature"] = feature

	registerAs := name
	if "" != as && as != name {
		st.mu.Lock()
		st.aliasOf[as] = name
		st.mu.Unlock()
		registerAs = as
	}

	return entry.Construct(st.assemble(registerAs, opts, asMap(entry.Descriptor["auth"]))), nil
}

func (st *Station) ResolveFactory(api string, block map[string]any) (
	*FactoryEntry, error) {

	if direct := FactoryFor(api); nil != direct {
		return direct, nil
	}

	return nil, fail("station_no_factory",
		"no factory for api \""+api+"\"; either blank-import a generated "+
			"package that self-registers in its func init(), or call "+
			"station.Provide(\""+api+"\", ...). `package` is not honoured in "+
			"the Go port: Go links its dependencies, so there is no "+
			"import-by-name at run time (§6.3)")
}

func (st *Station) LoaderPackage(api string, block map[string]any) string {
	return ""
}

// Load is present and INERT (§5.4 item 4): the preload exists so one
// startup sequence serves a polyglot fleet. Options{Load: &no} is
// accepted and equally inert.
func (st *Station) Load() error {
	return nil
}

// warnPackages emits one warning event per api whose declared block
// carries a non-empty `package`, at open, once.
func (st *Station) warnPackages() {
	seen := map[string]bool{}
	blocks := map[string]map[string]any{}
	for ref, block := range st.profile.Sdk {
		blocks[ref] = block
	}
	for slug, block := range st.profile.Api {
		if _, has := blocks[slug]; !has {
			blocks[slug] = block
		}
	}

	refs := make([]string, 0, len(blocks))
	for ref := range blocks {
		refs = append(refs, ref)
	}
	sort.Strings(refs)

	for _, ref := range refs {
		if "" == asString(blocks[ref]["package"]) {
			continue
		}
		api := RefApi(ref)
		if seen[api] {
			continue
		}
		seen[api] = true
		st.emit(Event{
			T: nowMs(), Kind: "station", Plugin: api, API: api,
			Meta: map[string]any{
				"warn": "`package` is not honoured in the Go port: Go links " +
					"its dependencies, so there is no import-by-name at run " +
					"time. api \"" + api + "\" must arrive by self-registration " +
					"(a blank import of the generated package) or " +
					"station.Provide (§6.3); everything else in this config " +
					"still applies",
			},
		})
	}
}

func (st *Station) FeaturesOf(name string) (*FeatureSet, error) {
	ref := st.DeclaredRef(name)
	api := RefApi(ref)

	st.mu.Lock()
	profiles := asMap(st.raw["profiles"])
	profileName := st.profile.Name
	raworder := st.raworder
	st.mu.Unlock()

	base := asMap(profiles["default"])
	overlay := map[string]any{}
	if "default" != profileName {
		overlay = asMap(profiles[profileName])
	}

	levels := []string{
		"default.feature", "default.api", "default.sdk",
		profileName + ".feature", profileName + ".api", profileName + ".sdk",
	}
	sources := FeatureSources(base, overlay, api, ref)

	orders := make([][]string, len(sources))
	paths := FeatureSourcePaths("default", profileName, api, ref)
	for i, path := range paths {
		orders[i] = raworder.At(path...).Keys()
	}

	// Last writer per (feature, key) wins, and the level that wrote it
	// is what From records.
	from := map[string]map[string]string{}
	for i, src := range sources {
		if nil == src {
			continue
		}
		for _, fname := range namesInOrder(src, orders[i]) {
			entry, is := src[fname].(map[string]any)
			if !is {
				continue
			}
			if nil == from[fname] {
				from[fname] = map[string]string{}
			}
			for _, k := range sortedKeys(entry) {
				from[fname][k] = levels[i]
			}
		}
	}

	merged := MergeFeatures(sources)
	declared := MergeFeatureOrder(sources, orders)

	if budget, is := asMap(st.BlockFor(name)["policy"])["budget"].(map[string]any); is {
		entry := map[string]any{}
		for k, v := range asMap(merged["ratelimit"]) {
			entry[k] = v
		}
		entry["active"] = true
		if nil == from["ratelimit"] {
			from["ratelimit"] = map[string]string{}
		}
		from["ratelimit"]["active"] = "policy.budget"
		if rps, has := budget["rps"]; has && nil != rps {
			entry["rate"] = rps
			from["ratelimit"]["rate"] = "policy.budget"
		}
		if concurrency, has := budget["concurrency"]; has && nil != concurrency {
			entry["burst"] = concurrency
			from["ratelimit"]["burst"] = "policy.budget"
		}
		if _, had := merged["ratelimit"]; !had {
			declared = append(declared, "ratelimit")
		}
		merged["ratelimit"] = entry
	}

	ordered, err := orderPinned(merged, declared)
	if nil != err {
		return nil, err
	}

	return &FeatureSet{
		Ordered: FeatureNames(ordered), Merged: merged, From: from,
		Declared: declared,
	}, nil
}

// orderPinned orders the features with station's own row, so a
// constraint against station meets its pin rather than a missing name.
func orderPinned(merged map[string]any, declared []string) ([]OrderedFeature, error) {
	withStation := map[string]any{}
	for k, v := range merged {
		withStation[k] = v
	}
	withStation["station"] = map[string]any{"active": true}

	ordered, err := ResolveOrder(withStation, append(append([]string{},
		declared...), "station"))
	if nil != err {
		return nil, err
	}
	if err := CheckPin(ordered); nil != err {
		return nil, err
	}
	return ordered, nil
}

// Features is the fleet feature view: instance x feature, effective
// options, and which config level set each (§8.7). A nil filter is
// everything; LooseFilter(text) is the string shorthand.
func (st *Station) Features(filter *FeatureFilter) ([]FeatureRow, error) {
	f := filter
	if nil == f {
		f = &FeatureFilter{}
	}

	rows := []FeatureRow{}
	for _, one := range st.Instances() {
		if f.Loose {
			if "" != f.Instance && one.Name != f.Instance && one.API != f.API {
				continue
			}
		} else {
			if "" != f.Instance && one.Name != f.Instance && one.API != f.Instance {
				continue
			}
			if "" != f.API && one.API != f.API {
				continue
			}
		}

		resolved, err := st.FeaturesOf(one.Name)
		if nil != err {
			return nil, err
		}
		rows = append(rows, FeatureRow{
			Instance: one.Name, API: one.API, Ordered: resolved.Ordered,
			Merged: resolved.Merged, From: resolved.From,
		})
	}

	// `feature` filters the ROWS, not the instances: an instance that
	// does not carry the named feature is not part of the answer, and
	// the rows that remain are narrowed to it, so the view answers
	// "where is debug on, and with what" rather than "here is
	// everything, go and look".
	if "" == f.Feature {
		return rows, nil
	}
	narrowed := []FeatureRow{}
	for _, row := range rows {
		entry, has := row.Merged[f.Feature]
		if !has {
			continue
		}
		ordered := []string{}
		for _, n := range row.Ordered {
			if n == f.Feature {
				ordered = append(ordered, n)
			}
		}
		fromone := map[string]string{}
		for k, v := range row.From[f.Feature] {
			fromone[k] = v
		}
		narrowed = append(narrowed, FeatureRow{
			Instance: row.Instance, API: row.API, Ordered: ordered,
			Merged: map[string]any{f.Feature: entry},
			From:   map[string]map[string]string{f.Feature: fromone},
		})
	}
	return narrowed, nil
}

func (st *Station) Check() CheckResult {
	out := CheckResult{OK: []string{}, Failed: []CheckFailure{}}

	for _, row := range st.Instances() {
		if !row.Active {
			continue
		}
		st.checkone(row, &out)
	}

	return out
}

// checkone is one instance's turn, with the panic seam recovered: this
// port panics for construction-time misconfiguration (the wrap-order
// guard, a second binding of one instance), and Check exists to turn
// exactly those into ONE report at a moment somebody is watching.
func (st *Station) checkone(row Instance, out *CheckResult) {
	defer func() {
		recovered := recover()
		if nil == recovered {
			return
		}
		if serr, is := recovered.(*Error); is {
			out.Failed = append(out.Failed, CheckFailure{
				Name: row.Name, Code: serr.Code, Message: serr.Error(),
			})
			return
		}
		panic(recovered)
	}()

	{
		if entry := FactoryFor(row.API); nil != entry {
			resolved, err := st.FeaturesOf(row.Name)
			if nil != err {
				out.Failed = append(out.Failed, checkfailure(row.Name, err))
				return
			}
			if faults := CheckFeatures(resolved.Merged, entry.Descriptor); 0 < len(faults) {
				out.Failed = append(out.Failed, CheckFailure{
					Name: row.Name, Code: faults[0].Code,
					Message: FaultMessages(faults),
				})
				return
			}
		}

		if _, err := st.SDK(row.Name); nil != err {
			out.Failed = append(out.Failed, checkfailure(row.Name, err))
			return
		}
		out.OK = append(out.OK, row.Name)
	}
}

func checkfailure(name string, err error) CheckFailure {
	code := ""
	if serr, is := err.(*Error); is {
		code = serr.Code
	}
	return CheckFailure{Name: name, Code: code, Message: err.Error()}
}

func (st *Station) Warm(names []string) WarmResult {
	wanted := names
	if nil == wanted {
		wanted = []string{}
		for _, row := range st.Instances() {
			if row.Active {
				wanted = append(wanted, row.Name)
			}
		}
	}

	warmed := []string{}
	missed := []string{}

	bysecret := map[string][]string{}
	order := []string{}
	for _, name := range wanted {
		st.mu.Lock()
		entry, live := st.registry[name]
		_, declared := st.profile.Sdk[name]
		st.mu.Unlock()

		if !live && !declared {
			missed = append(missed, name)
			continue
		}

		// R2 runs no chain here: warm means the proxy holds a grant for it.
		if (live && "R2" == entry.Rung) || "proxy" == asString(st.BlockFor(name)["resolve"]) {
			var session *proxySession
			if nil != st.link && live && st.link.attached(AttachWait) {
				session = st.link.session(name, AttachWait)
			}
			if nil != session && nil != session.binding.grant {
				warmed = append(warmed, name)
			} else {
				missed = append(missed, name)
			}
			continue
		}

		// A hoisted credential answers for its own instance alone, so it
		// stays out of the lookup a secret name shares.
		if st.broker.hoisted(name, 0) {
			warmed = append(warmed, name)
			continue
		}

		secretname := ""
		if live {
			secretname = entry.Secretname
		}
		if "" == secretname {
			secretname, _ = SecretnameOf(st.DeclaredRef(name), 0, st.BlockFor(name)["secret"], nil)
		}

		if _, has := bysecret[secretname]; !has {
			order = append(order, secretname)
		}
		bysecret[secretname] = append(bysecret[secretname], name)
	}

	sort.Strings(order)
	results := make([]bool, len(order))
	var wg sync.WaitGroup
	for i, secretname := range order {
		wg.Add(1)
		go func(i int, secretname string) {
			defer wg.Done()
			_, err := st.broker.value(bysecret[secretname][0], secretname, 0)
			results[i] = nil == err
		}(i, secretname)
	}
	wg.Wait()

	for i, secretname := range order {
		for _, name := range bysecret[secretname] {
			if results[i] {
				warmed = append(warmed, name)
			} else {
				missed = append(missed, name)
			}
		}
	}

	sort.Strings(warmed)
	sort.Strings(missed)
	return WarmResult{Warmed: warmed, Missed: missed}
}

func (st *Station) Instances() []Instance {
	st.mu.Lock()
	defer st.mu.Unlock()

	names := make([]string, 0, len(st.profile.Sdk))
	for name := range st.profile.Sdk {
		names = append(names, name)
	}
	sort.Strings(names)

	out := make([]Instance, 0, len(names))
	for _, name := range names {
		block := st.profile.Sdk[name]
		entry, live := st.registry[name]
		rung := "none"
		if live {
			rung = entry.Rung
		}
		out = append(out, Instance{
			Name: name, API: RefApi(name),
			// `active: false` means BARRED FROM RUNNING - a declaration
			// that stays in the file and here while being refused a
			// client.
			Active: false != block["active"],
			Live:   live, Rung: rung, Block: block,
		})
	}
	return out
}

// Plugins lists one entry per LIVE INSTANCE, and it is EXHAUSTIVE:
// auto-tagged entries are NOT collapsed here, because inspection, health
// reporting and cleanup all need to enumerate the clients Create()
// produced, which is exactly when you most want them. Truncation is a
// presentation decision and belongs to Status().
func (st *Station) Plugins() []PluginEntry {
	st.mu.Lock()
	defer st.mu.Unlock()
	names := make([]string, 0, len(st.registry))
	for name := range st.registry {
		names = append(names, name)
	}
	sort.Strings(names)

	out := make([]PluginEntry, 0, len(names))
	for _, name := range names {
		entry := st.registry[name]
		warnings := make([]string, len(entry.Warnings))
		copy(warnings, entry.Warnings)
		out = append(out, PluginEntry{
			Name: entry.Name, API: entry.API, Slug: entry.Slug,
			Descriptor: entry.Descriptor, Rung: entry.Rung,
			Secretname: entry.Secretname, Client: entry.Client,
			Warnings: warnings,
		})
	}
	return out
}

// DescriptorOf accepts an INSTANCE name and returns its api's descriptor
// - one object shared by every instance of that api (§7.4). The error
// names the known instances (design §7's affordance, applied at the
// library seam).
func (st *Station) DescriptorOf(name string) (map[string]any, error) {
	st.mu.Lock()
	defer st.mu.Unlock()
	entry, has := st.registry[name]
	if !has {
		known := make([]string, 0, len(st.registry))
		for one := range st.registry {
			known = append(known, one)
		}
		sort.Strings(known)
		return nil, fail("station_no_plugin", "unknown plugin \""+name+
			"\"; known: ["+strings.Join(known, ", ")+"]")
	}
	return entry.Descriptor, nil
}

func (st *Station) CanonicalDescriptor(name string) (string, error) {
	descriptor, err := st.DescriptorOf(name)
	if nil != err {
		return "", err
	}
	return CanonicalSerialize(descriptor), nil
}

func (st *Station) Events() []Event {
	return st.buffer.events()
}

// Tap subscribes to the live event stream; the returned func
// unsubscribes. Callbacks are serialized and a panicking tap never fails
// an operation (design §6).
func (st *Station) Tap(fn func(Event)) func() {
	return st.buffer.tap(fn)
}

func (st *Station) Status() Status {
	plugins := []PluginStatus{}
	for _, entry := range st.Plugins() {
		plugins = append(plugins, PluginStatus{
			Name: entry.Name, API: entry.API, Slug: entry.Slug, Rung: entry.Rung,
		})
	}

	st.mu.Lock()
	name := st.profile.Name
	st.mu.Unlock()

	out := Status{
		Mode:    "solo",
		Profile: name,
		Plugins: plugins,
		Events:  st.buffer.status(),
	}
	if nil != st.link {
		if st.link.isAttached() {
			out.Mode = "attached"
		}
		out.Proxy = st.link.status()
	}
	return out
}

// Redact scrubs every credential this station has held from the text -
// exact values, no length floor (design §7 as revised).
func (st *Station) Redact(text string) string {
	return st.broker.scrub(text)
}

// RefreshSecrets drops the resolved-value caches so the next injection
// asks the stores again (design §5.3 rotation).
func (st *Station) RefreshSecrets() {
	st.broker.refresh()
}

func (st *Station) Close() {
	st.mu.Lock()
	if st.closed {
		st.mu.Unlock()
		return
	}
	waiting := append([]*countedBody(nil), st.waiting...)
	warns := st.unused()
	st.closed = true
	st.mu.Unlock()

	for _, body := range waiting {
		body.finish()
	}
	for _, warn := range warns {
		st.emit(Event{T: nowMs(), Kind: "station", Meta: map[string]any{"warn": warn}})
	}

	ambientMu.Lock()
	if ambient == st {
		ambient = nil
		ambientOpts = ""
	}
	ambientMu.Unlock()

	if nil != st.link {
		st.link.close()
	}
}

// unused names what validation cannot see: a declared instance nothing
// built, and an api block whose free-form key no instance shares.
func (st *Station) unused() []string {
	out := []string{}
	built := map[string]bool{}
	apis := map[string]bool{}
	for name := range st.registry {
		declared := name
		if alias, has := st.aliasOf[name]; has {
			declared = alias
		}
		built[declared] = true
		apis[RefApi(name)] = true
	}
	refs := []string{}
	for ref := range st.profile.Sdk {
		refs = append(refs, ref)
	}
	sort.Strings(refs)
	for _, ref := range refs {
		apis[RefApi(ref)] = true
		if !built[ref] && false != st.profile.Sdk[ref]["active"] {
			out = append(out, "declared instance \""+ref+"\" was never built")
		}
	}
	slugs := []string{}
	for slug := range st.profile.Api {
		slugs = append(slugs, slug)
	}
	sort.Strings(slugs)
	for _, slug := range slugs {
		if !apis[slug] {
			out = append(out, "api block \""+slug+"\" is referenced by no instance")
		}
	}
	return out
}

func (st *Station) emit(event Event) {
	st.buffer.emit(event)
}

func toInt(val any) int {
	switch n := val.(type) {
	case int:
		return n
	case int64:
		return int(n)
	case float64:
		return int(n)
	case float32:
		return int(n)
	case string:
		if parsed, err := strconv.Atoi(n); nil == err {
			return parsed
		}
	}
	return 0
}
