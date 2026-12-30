package station

import (
	"fmt"
	"reflect"
	"regexp"
	"sort"
	"strconv"
	"strings"

	plugin "github.com/voxgig/plugin/go/plugin"
)

// ---------------------------------------------------------------------
// §8.3 - the merge
// ---------------------------------------------------------------------

// ReservedKeys are reserved on a feature entry: not options, and never
// passed through to the SDK's own option map.
var ReservedKeys = []string{"active", "order"}

func reservedkey(key string) bool {
	for _, one := range ReservedKeys {
		if one == key {
			return true
		}
	}
	return false
}

func MergeFeatures(sources []map[string]any) map[string]any {
	out := map[string]any{}
	for _, src := range sources {
		if nil == src {
			continue
		}
		for _, name := range sortedKeys(src) {
			entry, is := src[name].(map[string]any)
			if !is {
				// A non-map entry replaces wholesale.
				out[name] = src[name]
				continue
			}
			// Per option key, and NOT deeper.
			merged := map[string]any{}
			for k, v := range asMap(out[name]) {
				merged[k] = v
			}
			for k, v := range entry {
				merged[k] = v
			}
			out[name] = merged
		}
	}
	return out
}

// MergeFeatureOrder is the declaration order of the map MergeFeatures
// builds from the same sources: first appearance, reading each source in
// the order given. `orders` is per-source and may be nil or short - a
// source with no order is read in sorted-key order, since a Go map has
// none of its own.
func MergeFeatureOrder(sources []map[string]any, orders [][]string) []string {
	out := []string{}
	seen := map[string]bool{}
	for i, src := range sources {
		if nil == src {
			continue
		}
		var order []string
		if i < len(orders) {
			order = orders[i]
		}
		for _, name := range namesInOrder(src, order) {
			if !seen[name] {
				seen[name] = true
				out = append(out, name)
			}
		}
	}
	return out
}

// namesInOrder reads a map's keys in the declared order, then any key
// the order did not name, sorted. Defensive on both sides: an order
// naming an absent key contributes nothing, and a key no order names is
// never dropped.
func namesInOrder(node map[string]any, order []string) []string {
	out := make([]string, 0, len(node))
	seen := map[string]bool{}
	for _, name := range order {
		if _, has := node[name]; has && !seen[name] {
			seen[name] = true
			out = append(out, name)
		}
	}
	for _, name := range sortedKeys(node) {
		if !seen[name] {
			seen[name] = true
			out = append(out, name)
		}
	}
	return out
}

func FeatureSources(base map[string]any, overlay map[string]any,
	api string, ref string) []map[string]any {

	return []map[string]any{
		asMap(base["feature"]),
		asMap(asMap(asMap(base["api"])[api])["feature"]),
		asMap(asMap(asMap(base["sdk"])[ref])["feature"]),
		asMap(overlay["feature"]),
		asMap(asMap(asMap(overlay["api"])[api])["feature"]),
		asMap(asMap(asMap(overlay["sdk"])[ref])["feature"]),
	}
}

func FeatureSourcePaths(baseName string, overlayName string,
	api string, ref string) [][]string {

	return [][]string{
		{"profiles", baseName, "feature"},
		{"profiles", baseName, "api", api, "feature"},
		{"profiles", baseName, "sdk", ref, "feature"},
		{"profiles", overlayName, "feature"},
		{"profiles", overlayName, "api", api, "feature"},
		{"profiles", overlayName, "sdk", ref, "feature"},
	}
}

// ---------------------------------------------------------------------
// §8.4 - activation and order
// ---------------------------------------------------------------------

const (
	BandDefault = 0
	BandStation = 100
	BandTest    = 200
)

// DefaultBand is the band a feature takes when it declares none.
func DefaultBand(name string) int {
	if "test" == name {
		return BandTest
	}
	if "station" == name {
		return BandStation
	}
	return BandDefault
}

// OrderedFeature is one row of the resolved order, outermost first.
type OrderedFeature struct {
	Name  string
	Band  float64
	Entry any
}

// Active reports whether a feature entry is on. A feature named in the
// config is one you are ASKING for, so an entry with no `active` is
// active.
func Active(entry any) bool {
	emap, is := entry.(map[string]any)
	if !is {
		return false != entry
	}
	return false != emap["active"]
}

func ResolveOrder(merged map[string]any, declared []string) (
	[]OrderedFeature, error) {

	names := []string{}
	for _, n := range namesInOrder(merged, declared) {
		if Active(merged[n]) {
			names = append(names, n)
		}
	}

	pos := map[string]int{}
	band := map[string]float64{}
	for i, n := range names {
		pos[n] = i
		band[n] = float64(DefaultBand(n))
		if num, isnum := tonum(orderOf(merged[n])["band"]); isnum {
			band[n] = num
		}
	}

	// Plugin orders refs and a feature name need not be one: send positions.
	refs := func(val any) []string {
		out := []string{}
		for _, other := range listof(val) {
			if at, known := pos[other]; known {
				out = append(out, "f"+strconv.Itoa(at))
			}
		}
		return out
	}
	nameof := func(ref string) string {
		at, _ := strconv.Atoi(ref[1:])
		return names[at]
	}

	// An older plugin's band is an integer, so each band goes as its rank.
	ranks := bandRanks(band)

	bindings := make([]plugin.Binding, len(names))
	for i, n := range names {
		order := orderOf(merged[n])
		block := &plugin.OrderBlock{
			After:  plugin.NewOrderRef(refs(order["after"])),
			Before: plugin.NewOrderRef(refs(order["before"])),
		}
		block.Band = bandOf(block.Band, ranks[band[n]])
		bindings[i] = plugin.Binding{Ref: "f" + strconv.Itoa(i), Pos: i, Order: block}
	}

	order, err := plugin.ResolveOrder(bindings, nil)
	if nil != err {
		perr, is := err.(*plugin.PluginError)
		if !is || "plugin_order_cycle" != perr.Code {
			return nil, err
		}
		cycle, _ := perr.Details["cycle"].([]string)
		stuck := make([]string, 0, len(cycle))
		for _, ref := range cycle {
			stuck = append(stuck, nameof(ref))
		}
		sort.Strings(stuck)
		return nil, fail("station_feature_order",
			"feature ordering constraints form a cycle among ["+
				strings.Join(stuck, ", ")+"]")
	}

	out := make([]OrderedFeature, 0, len(order))
	for _, ref := range order {
		n := nameof(ref)
		out = append(out, OrderedFeature{Name: n, Band: band[n], Entry: merged[n]})
	}
	return out, nil
}

func orderOf(entry any) map[string]any {
	order, _ := asMap(entry)["order"].(map[string]any)
	return order
}

func bandRanks(band map[string]float64) map[float64]int {
	values := make([]float64, 0, len(band))
	for _, b := range band {
		values = append(values, b)
	}
	sort.Float64s(values)
	ranks := map[float64]int{}
	for _, b := range values {
		if _, seen := ranks[b]; !seen {
			ranks[b] = len(ranks)
		}
	}
	return ranks
}

// OrderBlock.Band is a *int in an older plugin and a *float64 in a newer,
// and an application may resolve either: the field gives the type.
func bandOf[T int | float64](_ *T, rank int) *T {
	band := T(rank)
	return &band
}

func CheckPin(ordered []OrderedFeature) error {
	at := indexOfFeature(ordered, "station")
	if -1 == at {
		return nil
	}

	base := indexOfFeature(ordered, "test")
	// station must be the innermost wrapper: last, or immediately
	// outside the base-transport feature when one is active.
	want := len(ordered) - 1
	if -1 != base {
		want = base - 1
	}
	if at != want {
		return fail("station_feature_order",
			"an ordering would move `station` away from immediately outside "+
				"the base transport; its position is pinned innermost and is "+
				"not orderable (§8.4)")
	}
	return nil
}

func indexOfFeature(ordered []OrderedFeature, name string) int {
	for i, one := range ordered {
		if name == one.Name {
			return i
		}
	}
	return -1
}

// FeatureNames projects the resolved rows to their names, which is the
// §8.7 view and the corpus's expected shape.
func FeatureNames(ordered []OrderedFeature) []string {
	out := make([]string, 0, len(ordered))
	for _, one := range ordered {
		out = append(out, one.Name)
	}
	return out
}

// ComposeFeatures composes the resolved order into the ARRAY FORM the
// constructor takes. The resolver runs outermost first; the array is
// init order, innermost first, because each wrapper wraps what the
// earlier ones left.
func ComposeFeatures(ordered []OrderedFeature) []map[string]any {
	out := make([]map[string]any, 0, len(ordered))
	for i := len(ordered) - 1; i >= 0; i-- {
		row := ordered[i]
		entry := asMap(row.Entry)
		one := map[string]any{"name": row.Name, "active": true}
		for _, k := range sortedKeys(entry) {
			if reservedkey(k) {
				continue
			}
			one[k] = entry[k]
		}
		out = append(out, one)
	}
	return out
}

// FeatureMap reads options.feature in either form, sdkgen's ordered list
// of named entries or a map, as a fresh map and its declaration order:
// the list's, or nil for a map, which has none.
func FeatureMap(feature any) (map[string]any, []string) {
	out := map[string]any{}
	var items []any
	switch given := feature.(type) {
	case map[string]any:
		for k, v := range given {
			out[k] = v
		}
		return out, nil
	case []any:
		items = given
	case []map[string]any:
		for _, one := range given {
			items = append(items, one)
		}
	}
	order := []string{}
	for _, item := range items {
		entry := asMap(item)
		name, named := entry["name"].(string)
		if !named {
			continue
		}
		own := map[string]any{}
		for k, v := range entry {
			if "name" != k {
				own[k] = v
			}
		}
		out[name] = own
		order = append(order, name)
	}
	return out, order
}

// ---------------------------------------------------------------------
// §8.5 - the checker, derived from the descriptor
// ---------------------------------------------------------------------

// Fault is one §8.5 complaint. CheckFeatures COLLECTS them; the callers
// own the failure.
type Fault struct {
	Code    string
	Feature string
	Key     string
	Message string
}

func CheckFeatures(merged map[string]any, descriptor map[string]any) []Fault {
	faults := []Fault{}

	byname := map[string]map[string]any{}
	declaredNames := []string{}
	if rows, is := descriptor["features"].([]any); is {
		for _, raw := range rows {
			row := asMap(raw)
			if nil == row {
				continue
			}
			name := fmt.Sprint(row["name"])
			byname[name] = row
			declaredNames = append(declaredNames, name)
		}
	}
	sort.Strings(declaredNames)

	for _, name := range sortedKeys(merged) {
		spec, has := byname[name]
		if !has {
			faults = append(faults, Fault{
				Code:    "station_feature_unknown",
				Feature: name,
				Message: "the SDK has no feature \"" + name + "\"; it declares [" +
					strings.Join(declaredNames, ", ") + "]",
			})
			continue
		}

		entry, is := merged[name].(map[string]any)
		if !is {
			continue
		}
		defaults := asMap(spec["options"])
		typed := asMap(spec["optspec"])

		for _, key := range sortedKeys(entry) {
			if reservedkey(key) {
				continue
			}

			def, hasdef := defaults[key]
			spectype, hastype := typed[key]
			if !hasdef && !hastype {
				// A feature the SDK does not close is $OPEN in its own
				// option spec, so refusing the key would be stricter than
				// the SDK.
				if true != spec["strict"] {
					continue
				}
				faults = append(faults, Fault{
					Code: "station_feature_option", Feature: name, Key: key,
					Message: "feature \"" + name + "\" declares no option \"" +
						key + "\"; it declares [" +
						strings.Join(declaredKeys(defaults, typed), ", ") + "]",
				})
				continue
			}

			// sdkgen widens every declared option to admit null, and a
			// null default constrains nothing.
			if nil == entry[key] {
				continue
			}

			// The type outranks the default: sdkgen's option spec does too.
			var want []string
			if hastype {
				want = specKinds(spectype)
			} else if nil != def {
				want = []string{featurekind(def)}
			}
			got := featurekind(entry[key])
			if nil != want && !containsString(want, got) {
				faults = append(faults, Fault{
					Code: "station_feature_option", Feature: name, Key: key,
					Message: "feature \"" + name + "\" option \"" + key +
						"\" expects " + strings.Join(want, " or ") + ", but found " +
						got + ": " + CanonicalSerialize(entry[key]),
				})
			}
		}
	}

	return faults
}

func declaredKeys(defaults, typed map[string]any) []string {
	keys := map[string]any{}
	for k := range defaults {
		keys[k] = true
	}
	for k := range typed {
		keys[k] = true
	}
	return sortedKeys(keys)
}

var tokenKind = map[string]string{
	"MAP": "map", "LIST": "list", "ARRAY": "list", "STRING": "string",
	"NUMBER": "number", "INTEGER": "number", "DECIMAL": "number",
	"BOOLEAN": "boolean", "FUNCTION": "function", "NULL": "null", "NIL": "null",
}

var tokenRE = regexp.MustCompile("^`\\$([A-Z]+)`$")

// leastOf is the fewest alternatives a `$NOF` count requires to admit a value.
func leastOf(count any) float64 {
	if fields, is := count.(map[string]any); is {
		count = fields["min"]
	}
	switch num := count.(type) {
	case int:
		return float64(num)
	case int64:
		return float64(num)
	case float64:
		return num
	}
	return 0
}

// specKinds is the kinds an `optspec` type admits, or nil when it
// admits any.
func specKinds(spec any) []string {
	if text, is := spec.(string); is {
		token := tokenRE.FindStringSubmatch(text)
		if nil == token {
			return []string{featurekind(spec)}
		}
		if kind, known := tokenKind[token[1]]; known {
			return []string{kind}
		}
		return nil
	}

	if items, is := spec.([]any); is && 0 < len(items) {
		switch items[0] {
		// A value has one kind, so the alternatives bound it only when at
		// least one of them has to admit it.
		case "`$NOF`":
			if 2 > len(items) || 1 > leastOf(items[1]) {
				return nil
			}
			kinds := []string{}
			for _, alt := range items[2:] {
				some := specKinds(alt)
				if nil == some {
					return nil
				}
				for _, k := range some {
					if !containsString(kinds, k) {
						kinds = append(kinds, k)
					}
				}
			}
			return kinds
		case "`$EXACT`":
			kinds := []string{}
			for _, v := range items[1:] {
				if k := featurekind(v); !containsString(kinds, k) {
					kinds = append(kinds, k)
				}
			}
			return kinds
		}
	}

	return []string{featurekind(spec)}
}

func containsString(items []string, want string) bool {
	for _, one := range items {
		if want == one {
			return true
		}
	}
	return false
}

// FaultMessages joins the faults' messages, which is the one error a
// caller raises for the lot of them.
func FaultMessages(faults []Fault) string {
	out := make([]string, 0, len(faults))
	for _, one := range faults {
		out = append(out, one.Message)
	}
	return strings.Join(out, "; ")
}

func featurekind(val any) string {
	switch val.(type) {
	case nil:
		return "null"
	case []any:
		return "list"
	case map[string]any:
		return "map"
	case bool:
		return "boolean"
	case string:
		return "string"
	}
	if _, is := tonum(val); is {
		return "number"
	}
	if reflect.Func == reflect.ValueOf(val).Kind() {
		return "function"
	}
	return "map"
}

// listof accepts a single value or a list of them, stringified.
func listof(val any) []string {
	if nil == val {
		return []string{}
	}
	if items, is := val.([]any); is {
		out := make([]string, 0, len(items))
		for _, one := range items {
			out = append(out, stringify(one))
		}
		return out
	}
	return []string{stringify(val)}
}

func stringify(val any) string {
	if text, is := val.(string); is {
		return text
	}
	if num, is := tonum(val); is {
		return CanonicalSerialize(num)
	}
	return fmt.Sprint(val)
}

func tonum(val any) (float64, bool) {
	switch n := val.(type) {
	case float64:
		return n, true
	case float32:
		return float64(n), true
	case int:
		return float64(n), true
	case int8:
		return float64(n), true
	case int16:
		return float64(n), true
	case int32:
		return float64(n), true
	case int64:
		return float64(n), true
	case uint:
		return float64(n), true
	case uint8:
		return float64(n), true
	case uint16:
		return float64(n), true
	case uint32:
		return float64(n), true
	case uint64:
		return float64(n), true
	}
	return 0, false
}
