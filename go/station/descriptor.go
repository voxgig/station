// The descriptor normalizer and canonical serializer (design §4).
//
// A port of typescript/src/descriptor.ts, which is canonical.
package station

import (
	"bytes"
	"encoding/json"
	"math"
	"reflect"
	"regexp"
	"sort"
	"strings"
)

var envtokenRe = regexp.MustCompile(`[^A-Z0-9]+`)

func Envtoken(name any) string {
	text := envtokenRe.ReplaceAllString(strings.ToUpper(textOr(name)), "_")
	return strings.Trim(text, "_")
}

// SecretnameDefault is the default sekreto name for a plugin (design
// §5.1): Envtoken(slug) lowercased, plus '.apikey'. sekreto's EnvKey()
// then yields exactly the env var the SDK's README documents:
// gnarly_pets.apikey -> GNARLY_PETS_APIKEY.
func SecretnameDefault(slug string) string {
	return strings.ToLower(Envtoken(slug)) + ".apikey"
}

func legacySlug(name string) string {
	return strings.ToLower(name)
}

func asMap(val any) map[string]any {
	m, _ := val.(map[string]any)
	return m
}

func asString(val any) string {
	s, _ := val.(string)
	return s
}

// The text of a field for which 0 and false are none.
func textOr(val any) string {
	if num, is := tonum(val); nil == val || false == val || (is && 0 == num) {
		return ""
	}
	return stringText(val)
}

func sortedKeys(m map[string]any) []string {
	keys := make([]string, 0, len(m))
	for k := range m {
		keys = append(keys, k)
	}
	sort.Strings(keys)
	return keys
}

// A path parameter is written `:name`, or `{name}` as sdkgen writes it.
func paramOf(part any) (string, bool) {
	s, is := part.(string)
	if !is {
		return "", false
	}
	if strings.HasPrefix(s, ":") {
		return s[1:], true
	}
	if strings.HasPrefix(s, "{") && strings.HasSuffix(s, "}") {
		return s[1 : len(s)-1], true
	}
	return "", false
}

// A type is a backticked struct sentinel, or a `$ONE` list of them.
func kindOf(typ any) string {
	switch t := typ.(type) {
	case string:
		if strings.HasPrefix(t, "`$") && strings.HasSuffix(t, "`") {
			return t[2 : len(t)-1]
		}
		return t
	case []any:
		if members, is := listOfOne(t); is {
			kinds := make([]string, len(members))
			for i, m := range members {
				kinds[i] = kindOf(m)
			}
			return strings.Join(kinds, "|")
		}
	}
	return ""
}

func listOfOne(t []any) ([]any, bool) {
	if 2 != len(t) || "`$ONE`" != t[0] {
		return nil, false
	}
	members, is := t[1].([]any)
	return members, is
}

// NormalizeDescriptor turns a generated SDK's embedded config into
// descriptor v1 (design §4). The config is the one every SDK carries
// (config main / feature / options / entity); the descriptor is a VIEW
// over it - map-shaped, like everything else the go SDKs hand around.
// Returns the descriptor plus any legacy warnings.
func NormalizeDescriptor(config map[string]any, activeFeatures map[string]any) (
	map[string]any, []string) {

	warnings := []string{}
	main := asMap(config["main"])
	options := asMap(config["options"])

	name := textOr(main["name"])
	slug := ""
	if s, has := main["slug"]; has && nil != s {
		slug = stringText(s)
	}
	if "" == slug {
		slug = legacySlug(name)
		warnings = append(warnings, "descriptor: legacy config has no main.slug; "+
			"derived \""+slug+"\" from the camel name - hyphens in the original "+
			"name are lost")
	}

	version := "0.0.0"
	if v, has := main["version"]; has && nil != v {
		version = stringText(v)
	}
	target := "unknown"
	if t, has := main["target"]; has && nil != t {
		target = stringText(t)
	}

	server := []any{}
	svr := asMap(options["server"])
	for _, k := range sortedKeys(svr) {
		server = append(server, map[string]any{"name": k, "value": stringText(svr[k])})
	}

	authActive := nil != options["auth"]
	authPrefix := ""
	if authActive {
		authPrefix = textOr(asMap(options["auth"])["prefix"])
	}
	auth := map[string]any{
		"active":     authActive,
		"prefix":     authPrefix,
		"secretname": SecretnameDefault(slug),
	}
	// sdkgen writes these only where they differ from a header named Authorization.
	if authActive {
		for _, key := range []string{"name", "in"} {
			if v := asString(asMap(options["auth"])[key]); "" != v {
				auth[key] = v
			}
		}
	}

	entities := map[string]any{}
	entdefs := asMap(config["entity"])
	for _, ename := range sortedKeys(entdefs) {
		e := asMap(entdefs[ename])

		fields := map[string]any{}
		if flist, is := e["fields"].([]any); is {
			for _, f := range flist {
				fm := asMap(f)
				if nil == fm || nil == fm["name"] {
					continue
				}
				kind := asString(fm["kind"])
				if "" == kind {
					kind = kindOf(fm["type"])
				}
				field := map[string]any{"kind": kind}
				if true == fm["req"] {
					field["req"] = true
				}
				fields[stringText(fm["name"])] = field
			}
		}

		ops := map[string]any{}
		opdefs := asMap(e["op"])
		for _, opname := range sortedKeys(opdefs) {
			op := asMap(opdefs[opname])
			points := []any{}
			if plist, is := op["points"].([]any); is {
				for _, p := range plist {
					pm := asMap(p)
					if nil == pm {
						continue
					}
					path := textOr(pm["orig"])
					if "" == path {
						path = textOr(pm["path"])
					}
					params := []any{}
					if parts, is := pm["parts"].([]any); is {
						for _, part := range parts {
							if name, is := paramOf(part); is {
								params = append(params, name)
							}
						}
					}
					point := map[string]any{
						"method": textOr(pm["method"]),
						"path":   path,
						"params": params,
					}
					if sel, has := pm["select"]; has && nil != sel {
						point["select"] = sel
					}
					points = append(points, point)
				}
			}
			ops[opname] = map[string]any{"points": points}
		}

		entities[ename] = map[string]any{"fields": fields, "ops": ops}
	}

	features := []any{}
	fdefs := asMap(config["feature"])
	for _, fname := range sortedKeys(fdefs) {
		active := false
		if fopts := asMap(activeFeatures[fname]); nil != fopts {
			active = true == fopts["active"]
		}
		row := map[string]any{"name": fname, "active": active}
		fdef := asMap(fdefs[fname])
		if fopts, is := fdef["options"].(map[string]any); is {
			row["options"] = fopts
		}
		if optspec, is := fdef["optspec"].(map[string]any); is {
			row["optspec"] = optspec
		}
		if strict, is := fdef["strict"].(bool); is {
			row["strict"] = strict
		}
		if transport, has := fdef["transport"]; has && nil != transport {
			if text := stringText(transport); "" != text {
				row["transport"] = text
			}
		}
		features = append(features, row)
	}

	descriptor := map[string]any{
		"station":  1,
		"name":     name,
		"slug":     slug,
		"envtoken": Envtoken(slug),
		"version":  version,
		"target":   target,
		"base":     textOr(options["base"]),
		"server":   server,
		"auth":     auth,
		"entities": entities,
		"features": features,
	}

	return descriptor, warnings
}

// CanonicalSerialize is the canonical serialization of design §4: UTF-8,
// object keys sorted bytewise, no insignificant whitespace, minimal JSON
// escaping. The proxy dedupes registrations by a hash of this, so every
// language must produce identical bytes - the `canonical-serialize`
// corpus section carries the adversarial cases.
func CanonicalSerialize(value any) string {
	var out strings.Builder
	canonicalWrite(&out, value)
	return out.String()
}

func canonicalWrite(out *strings.Builder, value any) {
	switch v := value.(type) {
	case nil:
		out.WriteString("null")
	case map[string]any:
		// Go string comparison is bytewise over UTF-8, which is exactly
		// the descriptor spec's key order.
		keys := make([]string, 0, len(v))
		for k := range v {
			keys = append(keys, k)
		}
		sort.Strings(keys)
		out.WriteByte('{')
		for i, k := range keys {
			if 0 < i {
				out.WriteByte(',')
			}
			out.WriteString(scalarJSON(k))
			out.WriteByte(':')
			canonicalWrite(out, v[k])
		}
		out.WriteByte('}')
	case []any:
		out.WriteByte('[')
		for i, item := range v {
			if 0 < i {
				out.WriteByte(',')
			}
			canonicalWrite(out, item)
		}
		out.WriteByte(']')
	default:
		if num, is := tonum(value); is {
			out.WriteString(numberJSON(num))
		} else if items, is := listItems(value); is {
			canonicalWrite(out, items)
		} else if entries, is := mapEntries(value); is {
			canonicalWrite(out, entries)
		} else {
			out.WriteString(scalarJSON(value))
		}
	}
}

// JSON.stringify's text of the double: null when it is not finite.
func numberJSON(num float64) string {
	if math.IsNaN(num) || math.IsInf(num, 0) {
		return "null"
	}
	return numberText(num)
}

var marshaler = reflect.TypeFor[json.Marshaler]()

// A typed slice or array as a list of its items, except one encoding/json
// writes otherwise: bytes, or a type with its own JSON.
func listItems(value any) ([]any, bool) {
	rv := reflect.ValueOf(value)
	if !rv.IsValid() || rv.Type().Implements(marshaler) {
		return nil, false
	}
	switch rv.Kind() {
	case reflect.Slice:
		if rv.IsNil() || reflect.Uint8 == rv.Type().Elem().Kind() {
			return nil, false
		}
	case reflect.Array:
	default:
		return nil, false
	}
	items := make([]any, rv.Len())
	for i := range items {
		items[i] = rv.Index(i).Interface()
	}
	return items, true
}

// A typed map with string keys as a map[string]any.
func mapEntries(value any) (map[string]any, bool) {
	rv := reflect.ValueOf(value)
	if !rv.IsValid() || reflect.Map != rv.Kind() || rv.IsNil() ||
		reflect.String != rv.Type().Key().Kind() || rv.Type().Implements(marshaler) {
		return nil, false
	}
	entries := make(map[string]any, rv.Len())
	for iter := rv.MapRange(); iter.Next(); {
		entries[iter.Key().String()] = iter.Value().Interface()
	}
	return entries, true
}

// scalarJSON encodes a string, a boolean or a value with its own JSON.
func scalarJSON(value any) string {
	text, err := encodeJSON(value)
	if nil != err {
		return "null"
	}
	return text
}

// What encoding/json escapes and JSON.stringify writes as it is, the last
// for a byte that is not UTF-8. An escaped backslash is passed over.
var unescape = strings.NewReplacer(`\\`, `\\`, `\u2028`, "\u2028", `\u2029`, "\u2029", `\ufffd`, "\ufffd")

func encodeJSON(value any) (string, error) {
	var out bytes.Buffer
	encoder := json.NewEncoder(&out)
	encoder.SetEscapeHTML(false)
	if err := encoder.Encode(value); nil != err {
		return "", err
	}
	return unescape.Replace(strings.TrimSuffix(out.String(), "\n")), nil
}
