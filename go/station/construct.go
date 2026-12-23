// What station hands an SDK's constructor (design §3.6). Nothing is written
// into an SDK's options after this.
//
// A port of typescript/src/construct.ts, which is canonical.
package station

import (
	"sort"
	"strings"
)

// CredentialOptions are the names any sdkgen SDK has used for a credential option.
var CredentialOptions = []string{"apikey", "token", "username", "password", "secret"}

// Stripped is what construction makes of a caller's options.
type Stripped struct {
	Options    map[string]any
	Calleropts map[string]any
	// Every credential option taken out, whatever its value.
	Taken map[string]any
}

// CredentialOptionsOf lists the options a descriptor's auth names for its
// credentials, in position order.
func CredentialOptionsOf(auth map[string]any) []string {
	out := []string{}
	if true != auth["active"] {
		return out
	}
	list, _ := listItems(auth["credential"])
	for _, one := range list {
		out = append(out, asString(asMap(one)["option"]))
	}
	return out
}

// SwitchedOff says whether options turn the SDK's auth off: `auth` null,
// or not active.
func SwitchedOff(opts map[string]any) bool {
	if nil == opts {
		return false
	}
	auth, has := opts["auth"]
	if has && nil == auth {
		return true
	}
	own, is := auth.(map[string]any)
	return is && false == own["active"]
}

// Strip takes the credential options out of opts, and, for a known API key
// or bearer token, puts the placeholder at each. opts is not changed.
func Strip(auth map[string]any, known bool, opts map[string]any, placeholder string) Stripped {
	ids := CredentialOptionsOf(auth)
	kind := asString(auth["kind"])
	names := CredentialOptions
	if known {
		names = []string{}
		for _, name := range union(CredentialOptions, ids) {
			if !("hmac" == kind && containsString(ids, name)) {
				names = append(names, name)
			}
		}
	}

	var options any = map[string]any{}
	if nil != opts {
		options = opts
	}
	taken := map[string]any{}
	for _, name := range names {
		if out, value, had := takeOut(options, strings.Split(name, ".")); had {
			options = out
			taken[name] = value
		}
	}

	calleropts := options
	dropped := append(append([]string{}, CredentialOptions...), "key")
	if known {
		dropped = append(dropped, ids...)
	}
	for _, name := range dropped {
		calleropts, _, _ = takeOut(calleropts, strings.Split(name, "."))
	}

	if known && true == auth["active"] && !SwitchedOff(opts) &&
		("apikey" == kind || "bearer" == kind) {
		for _, id := range ids {
			options = putIn(options, strings.Split(id, "."), placeholder)
		}
	}

	return Stripped{Options: options.(map[string]any), Calleropts: calleropts.(map[string]any),
		Taken: taken}
}

// RungOf is an instance's rung: none where station places nothing.
func RungOf(auth map[string]any, switched bool, resolve string) string {
	if true != auth["active"] || "hmac" == asString(auth["kind"]) || switched {
		return "none"
	}
	if "proxy" == resolve {
		return "R2"
	}
	return "R1"
}

// Classify says what became of the values construction took out, once the
// instance's auth is known, and which credential options the SDK still holds.
func Classify(auth map[string]any, taken map[string]any, options map[string]any,
	placeholder string, rung string) (map[string]string, []string, []string) {

	ids := CredentialOptionsOf(auth)
	hoisted := map[string]string{}
	dropped := []string{}
	for _, name := range sortedKeys(taken) {
		value, is := taken[name].(string)
		if !is || "" == value || placeholder == value {
			continue
		}
		if "none" != rung && containsString(ids, name) {
			hoisted[name] = value
		} else {
			dropped = append(dropped, name)
		}
	}
	kept := []string{}
	for _, id := range ids {
		if value, is := OptionValue(options, id).(string); is && "" != value && placeholder != value {
			kept = append(kept, id)
		}
	}
	sort.Strings(kept)
	return hoisted, dropped, kept
}

// PlaceOf is where the transport wrap puts the placeholder the SDK did not,
// or nil where it puts none.
func PlaceOf(auth map[string]any, opts map[string]any, rung string) *Place {
	if "none" == rung || nil == auth {
		return nil
	}
	own := asMap(opts["auth"])
	where := "header"
	if raw, has := auth["in"]; has && nil != raw {
		where = strings.ToLower(stringText(raw))
	}
	if "query" != where && "cookie" != where {
		where = "header"
	}
	name := "Authorization"
	if text := asString(own["name"]); "" != text {
		name = text
	} else if text := asString(auth["name"]); "" != text {
		name = text
	}
	if "header" == where {
		name = strings.ToLower(name)
	}
	prefix := ""
	if text, is := own["prefix"].(string); is {
		prefix = text
	} else if raw, has := auth["prefix"]; has && nil != raw {
		prefix = stringText(raw)
	}
	return &Place{In: where, Name: name, Prefix: prefix}
}

// Construct is the whole construction step, as the corpus states it.
func Construct(spec map[string]any, placeholder string) map[string]any {
	auth := asMap(spec["auth"])
	opts := asMap(spec["opts"])
	known := true == spec["known"]
	stripped := Strip(auth, known, opts, placeholder)
	rung := RungOf(auth, SwitchedOff(opts), asString(spec["resolve"]))
	hoisted, dropped, kept := Classify(auth, stripped.Taken, stripped.Options, placeholder, rung)
	held := map[string]any{}
	for name, value := range hoisted {
		held[name] = value
	}
	var place any = false
	if at := PlaceOf(auth, stripped.Options, rung); nil != at {
		place = map[string]any{"in": at.In, "name": at.Name, "prefix": at.Prefix}
	}
	return map[string]any{
		"calleropts": stripped.Calleropts,
		"dropped":    dropped,
		"hoisted":    held,
		"kept":       kept,
		"options":    stripped.Options,
		"place":      place,
		"rung":       rung,
	}
}

// OptionValue reads an option by its id, a dotted path.
func OptionValue(options map[string]any, id string) any {
	var at any = options
	for _, key := range strings.Split(id, ".") {
		node, is := at.(map[string]any)
		if !is {
			return nil
		}
		if at, is = node[key]; !is {
			return nil
		}
	}
	return at
}

// takeOut copies the maps on the path it changes; a map left empty goes.
func takeOut(node any, keys []string) (any, any, bool) {
	own, is := node.(map[string]any)
	if !is {
		return node, nil, false
	}
	key := keys[0]
	inner, has := own[key]
	if !has {
		return node, nil, false
	}
	out := make(map[string]any, len(own))
	for k, v := range own {
		out[k] = v
	}
	if 1 == len(keys) {
		delete(out, key)
		return out, inner, true
	}
	rest, value, had := takeOut(inner, keys[1:])
	if !had {
		return node, nil, false
	}
	if restmap, is := rest.(map[string]any); is && 0 == len(restmap) {
		delete(out, key)
	} else {
		out[key] = rest
	}
	return out, value, true
}

func putIn(node any, keys []string, value any) map[string]any {
	base, _ := node.(map[string]any)
	out := make(map[string]any, len(base)+1)
	for k, v := range base {
		out[k] = v
	}
	if 1 == len(keys) {
		out[keys[0]] = value
	} else {
		out[keys[0]] = putIn(base[keys[0]], keys[1:], value)
	}
	return out
}

func union(a []string, b []string) []string {
	seen := map[string]bool{}
	out := []string{}
	for _, name := range append(append([]string{}, a...), b...) {
		if !seen[name] {
			seen[name] = true
			out = append(out, name)
		}
	}
	sort.Strings(out)
	return out
}
