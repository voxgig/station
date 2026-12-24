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
	"strconv"
	"strings"

	"github.com/voxgig/sekreto/go/sekreto"
)

var envtokenRe = regexp.MustCompile(`[^A-Z0-9]+`)

func Envtoken(name any) string {
	text := envtokenRe.ReplaceAllString(strings.ToUpper(textOr(name)), "_")
	return strings.Trim(text, "_")
}

// SecretnameDefault is the default sekreto name for a plugin (design
// §5.1): Envtoken(slug) lowercased, plus '.apikey'. sekreto's EnvKey()
// then yields exactly the env var the SDK's README documents:
// gnarly_pets.apikey -> GNARLY_PETS_APIKEY. A second credential, Basic's
// password, takes '.secret'.
func SecretnameDefault(slug string, index ...int) string {
	if 0 < len(index) && 1 == index[0] {
		return strings.ToLower(Envtoken(slug)) + ".secret"
	}
	return strings.ToLower(Envtoken(slug)) + ".apikey"
}

// writtenSecret is the name a block's `secret` writes at a credential
// position, or "": a string is a list of one.
func writtenSecret(secret any, index int) string {
	var name any
	if list, is := listItems(secret); is {
		if index < len(list) {
			name = list[index]
		}
	} else if 0 == index {
		name = secret
	}
	text, _ := name.(string)
	return text
}

var secretOrdinals = []string{"first", "second"}

// checkSecret checks a profile's `secret` and the station feature's option
// alike: one name, or a list of at most two, each a name sekreto accepts.
func checkSecret(secret any, where string) error {
	list, is := listItems(secret)
	if !is {
		if !sekreto.ValidName(secret) {
			return fail("station_secret_name",
				where+"secret name rejected by sekreto: "+CanonicalSerialize(secret))
		}
		return nil
	}
	if len(secretOrdinals) < len(list) {
		return fail("station_config_invalid",
			where+"secret lists "+strconv.Itoa(len(list))+" secret names, but an "+
				"instance has at most two credentials (§5.1)")
	}
	for i, name := range list {
		if !sekreto.ValidName(name) {
			return fail("station_secret_name",
				where+secretOrdinals[i]+" secret name rejected by sekreto: "+
					CanonicalSerialize(name))
		}
	}
	return nil
}

// secretOption is the station feature's own `secret` option: unset when nil
// or "", its default, and otherwise checked, since the SDK passes any value
// through.
func secretOption(ref string, option any) (any, error) {
	if nil == option || "" == option {
		return nil, nil
	}
	err := checkSecret(option, "instance \""+ref+"\" feature \"station\" option \"secret\": ")
	if nil != err {
		return nil, err
	}
	return option, nil
}

// SecretnameOf names one credential of an instance. The option replaces the
// block's `secret` whole wherever it is set.
func SecretnameOf(ref string, index int, secret any, option any) (string, error) {
	set, err := secretOption(ref, option)
	if nil != err {
		return "", err
	}
	if nil != set {
		secret = set
	}
	if name := writtenSecret(secret, index); "" != name {
		return name, nil
	}
	return SecretnameDefault(ref, index), nil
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
	if variable, is := svr["variable"].(map[string]any); is {
		svr = variable
	}
	for _, k := range sortedKeys(svr) {
		server = append(server, map[string]any{"name": k, "value": stringText(svr[k])})
	}

	auth := authOf(config, slug)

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

// sdkgen writes `auth.name` and `auth.in` only where they differ from a
// header named Authorization, and its newer configs `in` on the scheme alone.
func authOf(config map[string]any, slug string) map[string]any {
	raw := asMap(config["options"])["auth"]
	opts := asMap(raw)
	active := nil != raw && false != opts["active"]
	auth := map[string]any{
		"active":     active,
		"prefix":     textOr(opts["prefix"]),
		"secretname": SecretnameDefault(slug),
		"credential": []any{},
	}
	if !active {
		return auth
	}

	primary := primaryScheme(config)
	if name := asString(opts["name"]); "" != name {
		auth["name"] = name
	}
	where, given := opts["in"], "" != asString(opts["in"])
	if !given {
		where = asMap(primary["auth"])["in"]
	}
	if "" != asString(where) {
		auth["in"] = where
	}

	kind := credentialKind(primary["kind"], opts, where)
	auth["kind"] = kind

	ids := []string{"apikey"}
	if needs, is := listItems(config["needs"]); is && 0 < len(needs) {
		ids = []string{}
		for i := 0; i < len(needs) && i < 2; i++ {
			ids = append(ids, stringText(needs[i]))
		}
	} else if "basic" == kind {
		ids = []string{"apikey", "secret"}
	}
	credential := []any{}
	for i, id := range ids {
		credential = append(credential,
			map[string]any{"option": id, "secretname": SecretnameDefault(slug, i)})
	}
	auth["credential"] = credential
	return auth
}

// The scheme whose `needs` are the config's, else the first.
func primaryScheme(config map[string]any) map[string]any {
	list, _ := listItems(config["schemes"])
	schemes := []map[string]any{}
	for _, one := range list {
		if scheme, is := one.(map[string]any); is {
			schemes = append(schemes, scheme)
		}
	}
	needs, _ := json.Marshal(config["needs"])
	for _, scheme := range schemes {
		if own, is := listItems(scheme["needs"]); is {
			if text, _ := json.Marshal(own); string(text) == string(needs) {
				return scheme
			}
		}
	}
	if 0 < len(schemes) {
		return schemes[0]
	}
	return nil
}

func credentialKind(declared any, opts map[string]any, where any) string {
	switch kind := asString(declared); kind {
	case "apikey", "bearer", "basic", "hmac":
		return kind
	}
	if true == opts["basic"] {
		return "basic"
	}
	prefix := ""
	if truthy(opts["prefix"]) {
		prefix = stringText(opts["prefix"])
	}
	if "bearer" == strings.ToLower(prefix) && (nil == where || "header" == where) {
		return "bearer"
	}
	return "apikey"
}

// JavaScript's truthiness, for the values a config holds.
func truthy(val any) bool {
	switch v := val.(type) {
	case nil:
		return false
	case bool:
		return v
	case string:
		return "" != v
	}
	if num, is := tonum(val); is {
		return 0 != num && !math.IsNaN(num)
	}
	return true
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
