// station.json loading and profile resolution (design §3.5).
//
// A port of typescript/src/profile.ts, which is canonical.
package station

import (
	"os"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"unicode/utf8"

	plugin "github.com/voxgig/plugin/go/plugin"
)

func FindConfigFile(from string) string {
	if "" == from {
		from, _ = os.Getwd()
	}
	dir, err := filepath.Abs(from)
	if nil != err {
		dir = from
	}
	for {
		candidate := filepath.Join(dir, "station.json")
		if _, err := os.Stat(candidate); nil == err {
			return candidate
		}
		_, repoErr := os.Stat(filepath.Join(dir, ".git"))
		atRepoRoot := nil == repoErr
		parent := filepath.Dir(dir)
		if atRepoRoot || parent == dir {
			break
		}
		dir = parent
	}
	home, err := os.UserHomeDir()
	if nil == err {
		candidate := filepath.Join(home, ".voxgig", "station.json")
		if _, err := os.Stat(candidate); nil == err {
			return candidate
		}
	}
	return ""
}

// LoadConfig reads the nearest station.json. nil (no error) when there is
// no config file at all.
func LoadConfig(from string) (map[string]any, error) {
	config, _, err := LoadConfigOrder(from)
	return config, err
}

func LoadConfigOrder(from string) (map[string]any, *Order, error) {
	file := FindConfigFile(from)
	if "" == file {
		return nil, nil, nil
	}
	text, err := os.ReadFile(file)
	if nil != err {
		return nil, nil, err
	}
	parsed, order, err := ParseConfig(text, file)
	if nil != err {
		return nil, nil, err
	}
	config, is := parsed.(map[string]any)
	if !is {
		if _, err := ValidateConfig(NormalizeConfig(parsed)); nil != err {
			return nil, nil, err
		}
		return nil, order, nil
	}
	return config, order, nil
}

// ParseConfig decodes station.json text, and file, when not empty, names
// it in a refusal. A file that is not JSON is a config error, not a raw
// parse error escaping Open(). Decoders disagree about an unpaired
// surrogate escape, which I-JSON forbids, and encoding/json replaces one
// with U+FFFD, so the text is scanned before it is decoded.
func ParseConfig(text []byte, file string) (any, *Order, error) {
	where := "station.json"
	if "" != file {
		where += " at " + file
	}
	// RFC 8259 §8.1: the text is UTF-8. A byte order mark stays in it, where
	// the JSON parse refuses it.
	if !utf8.Valid(text) {
		return nil, nil, fail("station_config_invalid", where+" is not UTF-8")
	}
	if literal, found := unpairedSurrogate(text); found {
		return nil, nil, fail("station_config_invalid",
			where+" has an unpaired surrogate escape in "+literal)
	}
	parsed, order, err := ParseOrdered(text)
	if nil != err {
		return nil, nil, fail("station_config_invalid",
			where+" is not valid JSON: "+err.Error())
	}
	return parsed, order, nil
}

// The first closed string literal, quotes included, holding a \u escape
// for a surrogate that is not half of an escaped pair. Read by byte: no
// byte of a multibyte rune is a quote or a backslash.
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

func ConfigScope(from string) string {
	file := FindConfigFile(from)
	if "" == file {
		return "none"
	}
	home, err := os.UserHomeDir()
	if nil == err && file == filepath.Join(home, ".voxgig", "station.json") {
		return "user"
	}
	return "repo"
}

// SelectProfile picks the profile name: the Open() option, else
// VOXGIG_STATION_PROFILE, else 'default' (design §3.5 - env vars rank
// above station.json but below Open() opts; profile NAME selection
// follows the same order with Open() opts winning).
func SelectProfile(optProfile string) string {
	if "" != optProfile {
		return optProfile
	}
	if env := os.Getenv("VOXGIG_STATION_PROFILE"); "" != env {
		return env
	}
	return "default"
}

// ResolvedProfile is the merged view a Station runs on.
type ResolvedProfile struct {
	Name string
	// Providers is the sekreto ProviderSpec chain, a memory store's values
	// as text (design §5.2 - station neither extends nor validates it).
	Providers []any
	Api       map[string]map[string]any
	Sdk       map[string]map[string]any
}

func RefApi(ref string) string {
	if at := strings.Index(ref, "$"); -1 != at {
		return ref[:at]
	}
	return ref
}

// BlockOf is the block that governs an instance: its own, else its
// api's.
func BlockOf(profile *ResolvedProfile, ref string) map[string]any {
	if block, has := profile.Sdk[ref]; has {
		return block
	}
	return profile.Api[RefApi(ref)]
}

// InstanceOptions is §3.5 for a named instance: the block's `options`,
// then its `base` (steps 3-6), under the caller's options (step 9), per
// top-level key.
func InstanceOptions(block map[string]any, opts map[string]any) map[string]any {
	out := map[string]any{}
	for k, v := range asMap(block["options"]) {
		out[k] = v
	}
	if base := asString(block["base"]); "" != base {
		out["base"] = base
	}
	for k, v := range opts {
		out[k] = v
	}
	return out
}

// ladder resolves one block on plugin's option ladder: api blocks are
// definition defaults, sdk blocks instances, and the selected profile the
// overlay.
func ladder(ref string, doc map[string]any) (map[string]any, error) {
	block, err := plugin.ResolveOptions(plugin.ResolveInput{
		Ref: ref, Shape: BlockShape(), Doc: doc, Profile: overlayName,
	})
	if nil != err {
		return nil, fail("station_instance_api", err.Error())
	}
	return block, nil
}

// Plugin reads no overlay under an empty name, which a profile may have.
const overlayName = "overlay"

func ladderdoc(baseApi, baseSdk, overApi, overSdk map[string]any) map[string]any {
	return map[string]any{
		"default":  blocks(baseApi),
		"instance": blocks(baseSdk),
		"profile": map[string]any{overlayName: map[string]any{
			"default":  blocks(overApi),
			"instance": blocks(overSdk),
		}},
	}
}

// blocks hands plugin each block as its options. A value that is no map
// is no block, and contributes nothing.
func blocks(src map[string]any) map[string]any {
	out := map[string]any{}
	for key, val := range src {
		if block, is := val.(map[string]any); is {
			out[key] = map[string]any{"options": block}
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

func ResolveProfile(config map[string]any, profileName string) (*ResolvedProfile, error) {
	// Plugin canonicalises every key it reads: a key it would refuse is
	// refused here, in station's terms.
	if keys := checkkeys(config); 0 < len(keys) {
		return nil, fail("station_instance_api", strings.Join(keys, "; "))
	}

	profiles := asMap(config["profiles"])
	base := asMap(profiles["default"])
	overlay := map[string]any{}
	if "default" != profileName {
		overlay = asMap(profiles[profileName])
	}

	providers := providersOf(overlay)
	if nil == providers {
		providers = providersOf(base)
	}
	if nil == providers {
		providers = []any{map[string]any{"kind": "env"}}
	}
	chain := make([]any, len(providers))
	for i, provider := range providers {
		chain[i] = textValues(provider)
	}

	baseApi := asMap(base["api"])
	overApi := asMap(overlay["api"])
	baseSdk := asMap(base["sdk"])
	overSdk := asMap(overlay["sdk"])

	api := map[string]map[string]any{}
	apidoc := ladderdoc(baseApi, nil, overApi, nil)
	for _, slug := range mergedKeys(baseApi, overApi) {
		block, err := ladder(slug, apidoc)
		if nil != err {
			return nil, err
		}
		api[slug] = block
	}

	sdk := map[string]map[string]any{}
	sdkdoc := ladderdoc(baseApi, baseSdk, overApi, overSdk)
	for _, ref := range mergedKeys(baseSdk, overSdk) {
		merged, err := ladder(ref, sdkdoc)
		if nil != err {
			return nil, err
		}

		// Defaults are applied ONCE, to the fully merged instance. Had
		// the overlay block carried a synthesized `active` into the
		// merge, a one-key environment override would silently re-enable
		// an integration the base declared inactive.
		defaults := BlockDefaults()
		for _, k := range defaultkeys(defaults) {
			if _, has := merged[k]; !has {
				merged[k] = defaults[k]()
			}
		}

		sdk[ref] = merged
	}

	if err := checkSecrets(sdk, profileName); nil != err {
		return nil, err
	}

	return &ResolvedProfile{
		Name: profileName, Providers: chain, Api: api, Sdk: sdk,
	}, nil
}

func checkSecrets(sdk map[string]map[string]any, profileName string) error {
	refs := make([]string, 0, len(sdk))
	for ref := range sdk {
		refs = append(refs, ref)
	}
	sort.Strings(refs)

	for _, ref := range refs {
		if secret := sdk[ref]["secret"]; nil != secret {
			err := checkSecret(secret, "profile \""+profileName+"\" sdk \""+ref+"\": ")
			if nil != err {
				return err
			}
		}
	}

	// All first names before any second: a clash of first names reads alike.
	type holder struct {
		ref     string
		index   int
		derived bool
	}
	seen := map[string]holder{}
	for index := range secretOrdinals {
		for _, ref := range refs {
			name := writtenSecret(sdk[ref]["secret"], index)
			derived := "" == name
			if derived {
				name = SecretnameDefault(ref, index)
			}

			prior, has := seen[name]
			if has && (derived || prior.derived) {
				if prior.ref == ref {
					return fail("station_secret_collision",
						"profile \""+profileName+"\": instance \""+ref+"\" resolves "+
							"both its credentials to secret name \""+name+"\", so they "+
							"would be one value; name the second explicitly too, as a list (§5.1)")
				}
				return fail("station_secret_collision",
					"profile \""+profileName+"\": instances "+credentialLabel(prior.ref, prior.index)+
						" and "+credentialLabel(ref, index)+" both resolve to secret name \""+name+
						"\", so they would share one credential; name it explicitly "+
						"on each, or at the api level to share it deliberately (§5.1)")
			}
			if !has {
				seen[name] = holder{ref: ref, index: index, derived: derived}
			}
		}
	}
	return nil
}

func credentialLabel(ref string, index int) string {
	if 0 == index {
		return "\"" + ref + "\""
	}
	return "\"" + ref + "\" (second credential)"
}

func providersOf(profile map[string]any) []any {
	secrets := asMap(profile["secrets"])
	if nil == secrets {
		return nil
	}
	if providers, is := secrets["providers"].([]any); is {
		return providers
	}
	return nil
}

// textValues writes a memory store's values as text, the one thing
// sekreto's store takes. A null is no value, and stays one.
func textValues(provider any) any {
	texts, is := mapEntries(asMap(provider)["values"])
	if !is {
		return provider
	}
	for key, value := range texts {
		if nil != value {
			texts[key] = stringText(value)
		}
	}
	out := map[string]any{}
	for key, value := range asMap(provider) {
		out[key] = value
	}
	out["values"] = texts
	return out
}
