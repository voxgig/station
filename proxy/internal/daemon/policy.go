package daemon

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"net/url"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"
	"unicode/utf8"

	"github.com/voxgig/sekreto/go/sekreto"
	"github.com/voxgig/station/proxy/internal/jsjson"
)

// Registration/approval states (§8.3).
const (
	StatePending  = "pending"
	StateApproved = "approved"
)

const (
	ModeLive  = "live"
	ModeBlock = "block"
)

var envtokenRe = regexp.MustCompile(`[^A-Z0-9]+`)

// envtoken normalizes a name the way sdkgen's envToken does (§5.1: one
// rule, one place - this is that rule, ported): uppercase, every run of
// non-alphanumerics collapsed to `_`, trimmed.
func envtoken(name string) string {
	return strings.Trim(envtokenRe.ReplaceAllString(strings.ToUpper(name), "_"), "_")
}

// secretnameDefault derives the default sekreto name for an instance ref
// by position (§5.1): envtoken lowercased plus `.apikey` for the first,
// `.secret` for the second - `voxgig-solardemo` → `voxgig_solardemo.apikey`,
// `stripe$test` → `stripe_test.apikey`, `lob` → `lob.secret`.
func secretnameDefault(ref string, index int) string {
	if index == 1 {
		return strings.ToLower(envtoken(ref)) + ".secret"
	}
	return strings.ToLower(envtoken(ref)) + ".apikey"
}

var secretPositions = []string{"first", "second"}

// configuredSecrets reads a profile's `secret` by position (§5.1): one
// name, the first, or a list of at most two, an empty list naming none.
// fault is the refusal in the library's words, its code last.
func configuredSecrets(raw any) (names []string, fault string) {
	if name, is := raw.(string); is {
		if !sekreto.ValidName(name) {
			return nil, "secret name rejected by sekreto: " + jsonText(name) + " (station_secret_name)"
		}
		return []string{name}, ""
	}
	list, is := raw.([]any)
	if !is {
		return nil, "secret name rejected by sekreto: " + jsonText(raw) + " (station_secret_name)"
	}
	if len(list) > len(secretPositions) {
		return nil, fmt.Sprintf("secret lists %d secret names, but an instance has at most "+
			"two credentials (station_config_invalid)", len(list))
	}
	names = make([]string, len(list))
	for i, item := range list {
		name, is := item.(string)
		if !is || !sekreto.ValidName(name) {
			return nil, secretPositions[i] + " secret name rejected by sekreto: " + jsonText(item) +
				" (station_secret_name)"
		}
		names[i] = name
	}
	return names, ""
}

func jsonText(v any) string {
	var out bytes.Buffer
	if err := encodeJSON(&out, v); err != nil {
		return fmt.Sprint(v)
	}
	return out.String()
}

// refapi returns the api half of a ref: the substring before the first
// `$`. An untagged ref IS an api slug (§3.2).
func refapi(ref string) string {
	if at := strings.Index(ref, "$"); at != -1 {
		return ref[:at]
	}
	return ref
}

func FindStationConfig(from string) string {
	if from == "" {
		from, _ = os.Getwd()
	}
	dir, err := filepath.Abs(from)
	if err != nil {
		dir = from
	}
	for {
		candidate := filepath.Join(dir, "station.json")
		if _, err := os.Stat(candidate); err == nil {
			return candidate
		}
		_, repoErr := os.Stat(filepath.Join(dir, ".git"))
		parent := filepath.Dir(dir)
		if repoErr == nil || parent == dir {
			break
		}
		dir = parent
	}
	if home, err := os.UserHomeDir(); err == nil {
		candidate := filepath.Join(home, ".voxgig", "station.json")
		if _, err := os.Stat(candidate); err == nil {
			return candidate
		}
	}
	return ""
}

// instanceEntry is the merged proxy-side config for one instance ref.
type instanceEntry map[string]any

func (e instanceEntry) str(key string) string {
	s, _ := e[key].(string)
	return s
}

func (e instanceEntry) agentWrite() bool {
	agent, _ := e["agent"].(map[string]any)
	write, _ := agent["write"].(bool)
	return write
}

func (e instanceEntry) mode() string {
	policy, _ := e["policy"].(map[string]any)
	m, _ := policy["mode"].(string)
	return m
}

// allow is the instance's §16 allowlist, or nil.
func (e instanceEntry) allow() any {
	policy, _ := e["policy"].(map[string]any)
	return policy["allow"]
}

func (e instanceEntry) hosts() []string {
	policy, _ := e["policy"].(map[string]any)
	raw, _ := policy["hosts"].([]any)
	out := make([]string, 0, len(raw))
	for _, h := range raw {
		if s, ok := h.(string); ok && s != "" {
			out = append(out, s)
		}
	}
	return out
}

// stationConfig is the proxy's resolved view of its own station.json.
type stationConfig struct {
	File      string
	Profile   string
	Providers []any
	// Sdk holds the §3.5-merged instance entries, keyed by ref.
	Sdk map[string]instanceEntry
}

func asMap(v any) map[string]any {
	m, _ := v.(map[string]any)
	if m == nil {
		return map[string]any{}
	}
	return m
}

func shallow(sources ...map[string]any) map[string]any {
	out := map[string]any{}
	for _, src := range sources {
		for k, v := range src {
			out[k] = v
		}
	}
	return out
}

func mergedKeys(maps ...map[string]any) []string {
	seen := map[string]bool{}
	for _, m := range maps {
		for k := range m {
			seen[k] = true
		}
	}
	out := make([]string, 0, len(seen))
	for k := range seen {
		out = append(out, k)
	}
	sort.Strings(out)
	return out
}

// The first closed string literal, quotes included, holding a \u escape
// for a surrogate that is not half of an escaped pair, as the library's
// ParseConfig reads it.
func unpairedSurrogate(text []byte) (string, bool) {
	start := -1
	unpaired := false
	for i := 0; i < len(text); i++ {
		c := text[i]
		switch {
		case -1 == start:
			if '"' == c {
				start = i
				unpaired = false
			}
		case '"' == c:
			if unpaired {
				return string(text[start : i+1]), true
			}
			start = -1
		case '\\' == c:
			unit := escapedUnit(text, i)
			if isHighSurrogate(unit) && isLowSurrogate(escapedUnit(text, i+6)) {
				i += 11
			} else if isHighSurrogate(unit) || isLowSurrogate(unit) {
				unpaired = true
				i += 5
			} else {
				i++
			}
		}
	}
	return "", false
}

func escapedUnit(text []byte, at int) int {
	if at+6 > len(text) || '\\' != text[at] || 'u' != text[at+1] {
		return -1
	}
	unit, err := strconv.ParseUint(string(text[at+2:at+6]), 16, 16)
	if nil != err {
		return -1
	}
	return int(unit)
}

func isHighSurrogate(unit int) bool { return 0xD800 <= unit && unit <= 0xDBFF }

func isLowSurrogate(unit int) bool { return 0xDC00 <= unit && unit <= 0xDFFF }

func loadStationConfig(path string, profileName string) (*stationConfig, error) {
	if path == "" {
		return nil, nil
	}
	text, err := os.ReadFile(path)
	if err != nil {
		return nil, fmt.Errorf("station: cannot read config %s: %w", path, err)
	}
	// encoding/json would replace bytes that are not UTF-8, and an unpaired
	// surrogate escape, with U+FFFD, merging keys that differ only there;
	// the library refuses the file too.
	if !utf8.Valid(text) {
		return nil, fmt.Errorf("station: config %s is not UTF-8", path)
	}
	if literal, found := unpairedSurrogate(text); found {
		return nil, fmt.Errorf("station: config %s has an unpaired surrogate escape in %s",
			path, literal)
	}
	var raw map[string]any
	if err := jsjson.Unmarshal(text, &raw); err != nil {
		return nil, fmt.Errorf("station: config %s is not valid JSON: %w", path, err)
	}

	profiles := asMap(raw["profiles"])
	base := asMap(profiles["default"])
	overlay := map[string]any{}
	if profileName != "default" {
		overlay = asMap(profiles[profileName])
	}

	providers := providersOf(overlay)
	if providers == nil {
		providers = providersOf(base)
	}
	if providers == nil {
		// Omitting the block means today's behavior: one env provider
		// (§5.2, §11).
		providers = []any{map[string]any{"kind": "env"}}
	}

	baseApi, overApi := asMap(base["api"]), asMap(overlay["api"])
	baseSdk, overSdk := asMap(base["sdk"]), asMap(overlay["sdk"])

	refs := mergedKeys(baseSdk, overSdk)
	sdk := map[string]instanceEntry{}
	for _, ref := range refs {
		a := refapi(ref)
		sdk[ref] = shallow(
			asMap(baseApi[a]), asMap(baseSdk[ref]),
			asMap(overApi[a]), asMap(overSdk[ref]),
		)
	}

	// A configured secret name sekreto would reject is caught at load,
	// not first request (§14 station_secret_name).
	for _, ref := range refs {
		if name, has := sdk[ref]["secret"]; has && name != nil {
			if _, fault := configuredSecrets(name); fault != "" {
				return nil, fmt.Errorf("station: %s profile %q sdk %q: %s", path, profileName, ref, fault)
			}
		}
	}

	return &stationConfig{
		File: path, Profile: profileName, Providers: providers, Sdk: sdk,
	}, nil
}

func providersOf(profile map[string]any) []any {
	secrets := asMap(profile["secrets"])
	if providers, is := secrets["providers"].([]any); is {
		return providers
	}
	return nil
}

// Approval is one blessed base/hosts/name triple (§8.3). NEVER a secret
// value - the state file persists exactly these fields. Kind is the
// credential's kind as the registration live at approval declared it,
// empty where none did; Secrets is absent from an older daemon's state.
type Approval struct {
	Ref        string   `json:"ref"`
	Base       string   `json:"base,omitempty"` // as publicBase gives it
	Hosts      []string `json:"hosts"`
	Secret     string   `json:"secret"` // sekreto NAME, never a value
	Secrets    []string `json:"secrets,omitempty"`
	Kind       string   `json:"kind,omitempty"`
	ApprovedAt string   `json:"approvedAt"`
}

// approvalState is the state file shape.
type approvalState struct {
	Station   int                 `json:"station"`
	Approvals map[string]Approval `json:"approvals"`
}

type Effective struct {
	Ref        string
	State      string // pending | approved
	Covered    bool   // a proxy-side profile entry exists for the ref
	Hosts      []string
	Secret     string   // sekreto name
	Secrets    []string // sekreto names by position, Secret first
	Kind       string   // the approval's kind; empty unless approved with one
	Allow      any      // the §16 allowlist, nil where the profile has none
	Base       string   // as publicBase gives it, for a view
	ownBase    string   // the profile's as declared, for a call
	Resolve    string   // library | proxy
	Capture    string   // meta | headers | full
	Mode       string
	AgentWrite bool // the instance's §16 agent.write opt-in
	Version    int
	Approved   *Approval
}

type PolicyStore struct {
	mu        sync.Mutex
	cfg       *stationConfig // nil when no proxy-side config
	approvals map[string]Approval
	statePath string
	now       func() time.Time
	versions  map[string]int
	waiters   map[string]chan struct{}
}

func NewPolicyStore(cfg *stationConfig, statePath string, now func() time.Time) (*PolicyStore, error) {
	p := &PolicyStore{
		cfg:       cfg,
		approvals: map[string]Approval{},
		statePath: statePath,
		now:       now,
		versions:  map[string]int{},
		waiters:   map[string]chan struct{}{},
	}
	if statePath != "" {
		text, err := os.ReadFile(statePath)
		if err == nil {
			var state approvalState
			if err := json.Unmarshal(text, &state); err != nil {
				return nil, fmt.Errorf("station: approval state %s is not valid JSON: %w", statePath, err)
			}
			if state.Approvals != nil {
				p.approvals = state.Approvals
			}
			// An older daemon kept each base as it was declared.
			aged := false
			for ref, approval := range p.approvals {
				base := publicBase(approval.Base)
				aged = aged || base != approval.Base
				approval.Base = base
				p.approvals[ref] = approval
			}
			if aged {
				if err := p.saveLocked(); err != nil {
					return nil, fmt.Errorf("station: cannot rewrite approval state %s: %w", statePath, err)
				}
			}
		} else if !errors.Is(err, os.ErrNotExist) {
			return nil, fmt.Errorf("station: cannot read approval state %s: %w", statePath, err)
		}
	}
	return p, nil
}

// saveLocked persists the approval table - triples only, 0600 like the
// token file it sits beside.
func (p *PolicyStore) saveLocked() error {
	if p.statePath == "" {
		return nil
	}
	state := approvalState{Station: 1, Approvals: p.approvals}
	text, err := jsjson.MarshalIndent(state)
	if err != nil {
		return err
	}
	if err := os.MkdirAll(filepath.Dir(p.statePath), 0o700); err != nil {
		return err
	}
	return os.WriteFile(p.statePath, append(text, '\n'), 0o600)
}

// entryFor returns the merged config entry for ref, if covered.
func (p *PolicyStore) entryFor(ref string) (instanceEntry, bool) {
	if p.cfg == nil {
		return nil, false
	}
	e, ok := p.cfg.Sdk[ref]
	return e, ok
}

// Known reports whether the profile declares ref or an approval names it.
func (p *PolicyStore) Known(ref string) bool {
	p.mu.Lock()
	defer p.mu.Unlock()
	_, declared := p.entryFor(ref)
	_, approved := p.approvals[ref]
	return declared || approved
}

// secretNamesFor is the proxy-side instance→secret-name mapping (§8.3:
// never taken from the client), by position: the names the config's
// `secret` gives, else the §5.1 derivation from the ref.
func (p *PolicyStore) secretNamesFor(ref string) []string {
	names := []string{secretnameDefault(ref, 0), secretnameDefault(ref, 1)}
	if entry, ok := p.entryFor(ref); ok {
		configured, _ := configuredSecrets(entry["secret"])
		copy(names, configured)
	}
	return names
}

// approvedLocked reports the standing approval for ref, if it is still
// valid: any later change to the config-derived parts of the triple
// (base, hosts, secret names) re-enters pending (§8.3). Config parts the
// profile does not declare are governed by the blessed snapshot itself.
func (p *PolicyStore) approvedLocked(ref string) *Approval {
	approval, ok := p.approvals[ref]
	if !ok {
		return nil
	}
	names := p.secretNamesFor(ref)
	if approval.Secret != names[0] || (approval.Secrets != nil && !equalStrings(approval.Secrets, names)) {
		return nil
	}
	if entry, covered := p.entryFor(ref); covered {
		if base := entry.str("base"); base != "" && publicBase(base) != approval.Base {
			return nil
		}
		if hosts := entry.hosts(); len(hosts) > 0 && !equalStrings(hosts, approval.Hosts) {
			return nil
		}
	}
	return &approval
}

func equalStrings(a, b []string) bool {
	if len(a) != len(b) {
		return false
	}
	for i := range a {
		if a[i] != b[i] {
			return false
		}
	}
	return true
}

func (p *PolicyStore) EffectiveFor(ref string) Effective {
	p.mu.Lock()
	defer p.mu.Unlock()
	return p.effectiveLocked(ref)
}

func (p *PolicyStore) effectiveLocked(ref string) Effective {
	names := p.secretNamesFor(ref)
	eff := Effective{
		Ref:     ref,
		State:   StatePending,
		Secret:  names[0],
		Secrets: names,
		Resolve: "library",
		Capture: "meta",
		Mode:    ModeLive,
		Version: p.versionLocked(ref),
	}
	entry, covered := p.entryFor(ref)
	eff.Covered = covered
	if covered {
		if r := entry.str("resolve"); r != "" {
			eff.Resolve = r
		}
		if c := entry.str("capture"); c != "" {
			eff.Capture = c
		}
		// §16's kill switch is carried, not discarded: the proxy loads
		// the authoritative profile and is the seam that must enforce it.
		if m := entry.mode(); m != "" {
			eff.Mode = m
		}
		eff.ownBase = entry.str("base")
		eff.Base = publicBase(eff.ownBase)
		eff.AgentWrite = entry.agentWrite()
		eff.Allow = entry.allow()
	}
	if approval := p.approvedLocked(ref); approval != nil {
		eff.State = StateApproved
		eff.Approved = approval
		eff.Hosts = approval.Hosts
		eff.Kind = approval.Kind
		if approval.Base != "" {
			eff.Base = approval.Base
		}
	}
	return eff
}

// Approve blesses ref's triple. The kind comes from the registration live
// now, the operator's to see in the approval: a later one cannot change it.
func (p *PolicyStore) Approve(ref string, descriptorBase string, descriptorKind string) (Approval, error) {
	p.mu.Lock()
	defer p.mu.Unlock()

	entry, _ := p.entryFor(ref)
	base := ""
	hosts := []string{}
	if entry != nil {
		base = entry.str("base")
		hosts = entry.hosts()
	}
	if base == "" {
		base = descriptorBase
	}
	if len(hosts) == 0 && base != "" {
		if h := hostOfURL(base); h != "" {
			hosts = []string{h}
		}
	}
	if len(hosts) == 0 {
		return Approval{}, fmt.Errorf(
			"cannot determine a hosts allowlist for %q: no proxy-side policy.hosts or base, and no live registration supplies a base", ref)
	}

	names := p.secretNamesFor(ref)
	approval := Approval{
		Ref:        ref,
		Base:       publicBase(base),
		Hosts:      hosts,
		Secret:     names[0],
		Secrets:    names,
		Kind:       credentialKind(descriptorKind),
		ApprovedAt: p.now().UTC().Format(time.RFC3339),
	}
	p.approvals[ref] = approval
	if err := p.saveLocked(); err != nil {
		delete(p.approvals, ref)
		return Approval{}, fmt.Errorf("cannot persist approval: %w", err)
	}
	p.bumpLocked(ref)
	return approval, nil
}

// credentialKind is kind where it is one the descriptor names (§4), else "".
func credentialKind(kind string) string {
	switch kind {
	case "apikey", "bearer", "basic", "hmac":
		return kind
	}
	return ""
}

// callBase is where an agent's call goes. A registered base lends its pair to itself alone.
func (eff Effective) callBase(registered string) string {
	if eff.ownBase != "" {
		return eff.ownBase
	}
	if eff.Base == "" || publicBase(registered) == eff.Base {
		return registered
	}
	return eff.Base
}

// publicBase is a base without its user:password@, "" where no host tells the two apart.
func publicBase(base string) string {
	base = withoutPair(base)
	if hostOfURL(base) == "" {
		return ""
	}
	return base
}

func withoutPair(rawURL string) string {
	if pair := urlPairRe.FindStringSubmatchIndex(rawURL); pair != nil {
		return rawURL[:pair[2]] + rawURL[pair[3]+1:]
	}
	return rawURL
}

// hostOfURL extracts the lowercased hostname of a base URL, "" when it
// does not parse.
func hostOfURL(raw string) string {
	u, err := url.Parse(raw)
	if err != nil || u.Hostname() == "" {
		return ""
	}
	return strings.ToLower(u.Hostname())
}

func blockedMessage(ref string) string {
	return fmt.Sprintf(
		"egress denied: instance %q is policy mode %q, the kill switch (§16)", ref, ModeBlock)
}

// HostAllowed checks an egress hostname against an approved allowlist
// (§16). Entries match the hostname exactly, case-insensitive
// (host:port entries match hostname:port).
func hostAllowed(hosts []string, hostname string, port string) bool {
	hn := strings.ToLower(hostname)
	for _, h := range hosts {
		h = strings.ToLower(h)
		if h == hn {
			return true
		}
		if port != "" && h == hn+":"+port {
			return true
		}
	}
	return false
}

func narrowHosts(approved []string, descriptorBase string) []string {
	dh := hostOfURL(descriptorBase)
	if dh == "" {
		return approved
	}
	if hostAllowed(approved, dh, "") {
		return []string{dh}
	}
	return approved
}

func (p *PolicyStore) versionLocked(ref string) int {
	if v, ok := p.versions[ref]; ok {
		return v
	}
	return 1
}

func (p *PolicyStore) bumpLocked(ref string) {
	p.versions[ref] = p.versionLocked(ref) + 1
	if ch, ok := p.waiters[ref]; ok {
		close(ch)
		delete(p.waiters, ref)
	}
}

func (p *PolicyStore) Bump(ref string) {
	p.mu.Lock()
	defer p.mu.Unlock()
	p.bumpLocked(ref)
}

// WaitChan returns (view, nil) when ref's version already differs from
// sinceVersion, else the channel the next bump closes.
func (p *PolicyStore) WaitChan(ref string, sinceVersion int) (Effective, <-chan struct{}) {
	p.mu.Lock()
	defer p.mu.Unlock()
	eff := p.effectiveLocked(ref)
	if eff.Version != sinceVersion {
		return eff, nil
	}
	ch, ok := p.waiters[ref]
	if !ok {
		ch = make(chan struct{})
		p.waiters[ref] = ch
	}
	return eff, ch
}

// Snapshot reports the covered and currently-approved refs for status.
func (p *PolicyStore) Snapshot() (file string, profile string, covered []string, approved []string) {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.cfg != nil {
		file, profile = p.cfg.File, p.cfg.Profile
		for ref := range p.cfg.Sdk {
			covered = append(covered, ref)
		}
	}
	for ref := range p.approvals {
		if p.approvedLocked(ref) != nil {
			approved = append(approved, ref)
		}
	}
	sort.Strings(covered)
	sort.Strings(approved)
	return file, profile, covered, approved
}
