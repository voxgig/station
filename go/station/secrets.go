// The secret broker (design §5): sekreto resolves, station places. The
// broker holds resolved values privately - they never enter options,
// events, or captures; the SDK sees only the placeholder.
//
// A port of typescript/src/secrets.ts, which is canonical.
package station

import (
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"net/url"
	"regexp"
	"strings"
	"sync"

	"github.com/voxgig/sekreto/go/plugins"
	"github.com/voxgig/sekreto/go/sekreto"
)

func PlaceholderFor(name string) string {
	return "[station:" + name + "]"
}

// A Basic credential's one value: the Base64 of the first, a colon and the second.
func basicComposite(first string, second string) string {
	return base64.StdEncoding.EncodeToString([]byte(first + ":" + second))
}

const upperhex = "0123456789ABCDEF"

// EncodeQueryValue turns every UTF-8 byte outside RFC 3986's unreserved
// set into upper-case %XX.
func EncodeQueryValue(value string) string {
	var out strings.Builder
	for i := 0; i < len(value); i++ {
		b := value[i]
		if ('A' <= b && b <= 'Z') || ('a' <= b && b <= 'z') ||
			('0' <= b && b <= '9') || 0 <= strings.IndexByte("-._~", b) {
			out.WriteByte(b)
		} else {
			out.WriteByte('%')
			out.WriteByte(upperhex[b>>4])
			out.WriteByte(upperhex[b&0x0f])
		}
	}
	return out.String()
}

func matchAt(text string, at int, end int, placeholder string) int {
	i := at
	for j := 0; j < len(placeholder); j++ {
		if i < end && text[i] == placeholder[j] {
			i++
			continue
		}
		if i+3 <= end && '%' == text[i] {
			if decoded, err := hex.DecodeString(text[i+1 : i+3]); nil == err &&
				decoded[0] == placeholder[j] {
				i += 3
				continue
			}
		}
		return -1
	}
	return i - at
}

// Substitute places value where placeholder stands in the header values
// and in the URL query, where an SDK percent-encodes it (any hex case) and
// the value is encoded in turn. The path and fragment are never touched;
// the headers are a copy.
func Substitute(fullurl string, headers map[string]any, placeholder string,
	value string) (string, map[string]any) {

	out := make(map[string]any, len(headers))
	for name, raw := range headers {
		if text, is := raw.(string); is && "" != placeholder {
			raw = strings.ReplaceAll(text, placeholder, value)
		}
		out[name] = raw
	}

	q := strings.IndexByte(fullurl, '?')
	hash := strings.IndexByte(fullurl, '#')
	if "" == placeholder || -1 == q || (-1 != hash && hash < q) {
		return fullurl, out
	}
	end := len(fullurl)
	if -1 != hash {
		end = hash
	}
	encoded := EncodeQueryValue(value)
	var query strings.Builder
	for i := q + 1; i < end; {
		if n := matchAt(fullurl, i, end, placeholder); 0 < n {
			query.WriteString(encoded)
			i += n
		} else {
			query.WriteByte(fullurl[i])
			i++
		}
	}
	return fullurl[:q+1] + query.String() + fullurl[end:], out
}

// Holds says whether a request carries the placeholder, in a header value
// or in the URL query in any form Substitute places a value at.
func Holds(fullurl string, headers map[string]any, placeholder string) bool {
	if "" == placeholder {
		return false
	}
	for _, raw := range headers {
		if text, is := raw.(string); is && strings.Contains(text, placeholder) {
			return true
		}
	}
	q := strings.IndexByte(fullurl, '?')
	hash := strings.IndexByte(fullurl, '#')
	if -1 == q || (-1 != hash && hash < q) {
		return false
	}
	end := len(fullurl)
	if -1 != hash {
		end = hash
	}
	for i := q + 1; i < end; i++ {
		if 0 < matchAt(fullurl, i, end, placeholder) {
			return true
		}
	}
	return false
}

// Place is where the transport wrap puts the placeholder an SDK did not
// (design §5.3): a header, the query or a cookie, by name.
type Place struct {
	In     string
	Name   string
	Prefix string
}

// Filled is a request after Fill: its URL, the fetchdef's own url where it
// has one, and a copy of its headers.
type Filled struct {
	URL     string
	Defurl  *string
	Headers map[string]any
}

// Fill puts the placeholder where the SDK placed no credential (the `fill`
// corpus section). A request that carries it anywhere is left as it is, and
// a value is never replaced.
func Fill(place *Place, placeholder string, fullurl string, defurl *string,
	headers map[string]any) Filled {

	out := make(map[string]any, len(headers))
	for name, raw := range headers {
		out[name] = raw
	}
	filled := Filled{URL: fullurl, Defurl: defurl, Headers: out}
	if nil == place || Holds(fullurl, out, placeholder) ||
		(nil != defurl && Holds(*defurl, nil, placeholder)) {
		return filled
	}

	switch place.In {
	case "query":
		filled.URL = fillQuery(fullurl, place.Name, placeholder)
		if nil != defurl {
			sent := fillQuery(*defurl, place.Name, placeholder)
			filled.Defurl = &sent
		}
		return filled

	case "cookie":
		pair := place.Name + "=" + placeholder
		at := ""
		for _, name := range sortedKeys(out) {
			if "cookie" == strings.ToLower(name) {
				at = name
				break
			}
		}
		if "" == at {
			out["cookie"] = pair
			return filled
		}
		jar, _ := out[at].(string)
		for _, cookie := range strings.Split(jar, ";") {
			if key, _, _ := strings.Cut(strings.TrimSpace(cookie), "="); key == place.Name {
				return filled
			}
		}
		if "" == jar {
			out[at] = pair
		} else {
			out[at] = jar + "; " + pair
		}
		return filled
	}

	name := strings.ToLower(place.Name)
	same := []string{}
	for header, raw := range out {
		if name == strings.ToLower(header) {
			if text, is := raw.(string); is && "" != text {
				return filled
			}
			same = append(same, header)
		}
	}
	for _, header := range same {
		delete(out, header)
	}
	if "" == place.Prefix {
		out[name] = placeholder
	} else {
		out[name] = place.Prefix + " " + placeholder
	}
	return filled
}

func fillQuery(fullurl string, name string, placeholder string) string {
	end := len(fullurl)
	if hash := strings.IndexByte(fullurl, '#'); -1 != hash {
		end = hash
	}
	q := strings.IndexByte(fullurl[:end], '?')
	if -1 != q {
		for _, pair := range strings.Split(fullurl[q+1:end], "&") {
			key, _, _ := strings.Cut(pair, "=")
			if decoded, err := url.QueryUnescape(key); nil == err && name == decoded {
				return fullurl
			}
		}
	}
	sep := "&"
	if -1 == q {
		sep = "?"
	} else if q == end-1 {
		sep = ""
	}
	return fullurl[:end] + sep + EncodeQueryValue(name) + "=" +
		EncodeQueryValue(placeholder) + fullurl[end:]
}

// redactValues matches every form of every value against the original
// text and redacts the union of the matches, so no replacement can hide
// another form.
func redactValues(text string, values []string) string {
	forms := []string{}
	for _, value := range values {
		if "" != value {
			forms = append(forms, value, EncodeQueryValue(value))
		}
	}
	reach := func(at int) int {
		end := at
		for _, form := range forms {
			if at+len(form) > end && strings.HasPrefix(text[at:], form) {
				end = at + len(form)
			}
		}
		return end
	}

	var out strings.Builder
	for i := 0; i < len(text); {
		stop := reach(i)
		if stop == i {
			out.WriteByte(text[i])
			i++
			continue
		}
		for j := i + 1; j < stop; j++ {
			if end := reach(j); end > stop {
				stop = end
			}
		}
		out.WriteString("[redacted]")
		i = stop
	}
	return out.String()
}

type secretBroker struct {
	mu  sync.Mutex
	sek *sekreto.Sekreto
	// Resident credentials construction took out, by instance and position (design §3.6).
	overrides map[string]map[int]string
	cache     map[string]string
	// Every value this broker ever held, for the exact-value scrub.
	held []string
}

// newSecretBroker builds the broker over sekreto's declarative
// ProviderSpec form - the resolved profile's providers array (design
// §5.2).
func newSecretBroker(providers []any) (*secretBroker, error) {
	text, err := json.Marshal(exactNames(providers))
	if nil != err {
		return nil, fail("station_secret_error", "invalid provider chain: "+err.Error())
	}
	var specs []*sekreto.ProviderSpec
	if err := json.Unmarshal(text, &specs); nil != err {
		return nil, fail("station_secret_error", "invalid provider chain: "+err.Error())
	}
	sek, err := sekreto.New(&sekreto.Options{
		Plugins:   plugins.All(),
		Providers: specs,
	})
	if nil != err {
		return nil, fail("station_secret_error", err.Error())
	}
	return &secretBroker{
		sek:       sek,
		overrides: map[string]map[int]string{},
		cache:     map[string]string{},
	}, nil
}

// encoding/json takes a member's name in any case, `Kind` for `kind`. Every
// name of sekreto's is lower case, so no other is one of them.
var specName = regexp.MustCompile(`^[a-z0-9]+$`)

func exactNames(value any) any {
	switch v := value.(type) {
	case []any:
		out := []any{}
		for _, item := range v {
			out = append(out, exactNames(item))
		}
		return out
	case map[string]any:
		out := map[string]any{}
		for name, member := range v {
			switch name {
			case "auth":
				member = exactNames(member)
			case "values":
				member = present(member)
			}
			if specName.MatchString(name) {
				out[name] = member
			}
		}
		return out
	}
	return value
}

// encoding/json reads a null into a string as "", which is a credential.
func present(held any) any {
	values, is := held.(map[string]any)
	if !is {
		return held
	}
	out := map[string]any{}
	for key, value := range values {
		if nil != value {
			out[key] = value
		}
	}
	return out
}

func (broker *secretBroker) hoist(instance string, value string, index int) {
	broker.mu.Lock()
	defer broker.mu.Unlock()
	if nil == broker.overrides[instance] {
		broker.overrides[instance] = map[int]string{}
	}
	broker.overrides[instance][index] = value
	broker.holdLocked(value)
}

func (broker *secretBroker) hoisted(instance string, index int) bool {
	broker.mu.Lock()
	defer broker.mu.Unlock()
	_, has := broker.overrides[instance][index]
	return has
}

// hold keeps a value out of events and errors; it is never placed.
func (broker *secretBroker) hold(value string) {
	broker.mu.Lock()
	defer broker.mu.Unlock()
	broker.holdLocked(value)
}

func (broker *secretBroker) holdLocked(value string) {
	if "" == value {
		return
	}
	for _, one := range broker.held {
		if one == value {
			return
		}
	}
	broker.held = append(broker.held, value)
}

func (broker *secretBroker) value(instance string, name string, index int) (string, error) {
	broker.mu.Lock()
	defer broker.mu.Unlock()

	if override, has := broker.overrides[instance][index]; has {
		return override, nil
	}
	if cached, has := broker.cache[name]; has {
		return cached, nil
	}

	found, err := broker.sek.Get(name)
	if nil != err {
		var sekerr *sekreto.SekretoError
		if errors.As(err, &sekerr) && strings.Contains(sekerr.Message, "unknown secret") {
			return "", fail("station_secret_no_value",
				"no store had \""+name+"\" for plugin \""+instance+"\"")
		}
		return "", fail("station_secret_error", err.Error())
	}

	broker.cache[name] = found
	broker.holdLocked(found)
	return found, nil
}

func (broker *secretBroker) scrub(text string) string {
	broker.mu.Lock()
	defer broker.mu.Unlock()

	// sekreto's Redact runs second; run first, it could split an encoded form.
	return broker.sek.Redact(redactValues(text, broker.held))
}

// refresh drops caches so the next resolve asks the stores again
// (rotation support rides on sekreto's Refresh, design §5.3).
func (broker *secretBroker) refresh() {
	broker.mu.Lock()
	defer broker.mu.Unlock()
	broker.cache = map[string]string{}
	broker.sek.Refresh()
}
