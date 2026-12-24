package station

// A port of typescript/src/attach.ts, which is canonical: the library's half
// of the wire (design §8, docs/design/station-attach.md). The decisions in
// this file are pure, so the corpus's `degrade`, `envelope` and `redact`
// sections run them as they are; proxylink.go holds the link itself.

import (
	"crypto/hmac"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"math"
	"net/url"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"time"
	"unicode/utf8"
)

// The timings are in milliseconds, as the canonical's are.
const (
	Protocol     = "1"
	DefaultURL   = "http://127.0.0.1:8299"
	ProbeTimeout = 1000
	AttachWait   = 3000
	CallTimeout  = 5000
	// The proxy's own upstream timeout is 30s; a relayed body may run past this.
	ForwardTimeout = 35000
	FlushDelay     = 250
	QueueMax       = 1000
	CloseWait      = 1000
	BackoffMin     = 1000
	BackoffMax     = 30000
	// The proxy holds a long-poll for 25s by default.
	PollTimeout = 35000
)

func millis(n int) time.Duration {
	return time.Duration(n) * time.Millisecond
}

// LinkOpening is where the link starts, before any probe answers: "off",
// "probing", or "solo" with a cause.
type LinkOpening struct {
	Link  string
	URL   string
	Cause string
}

// Health is the probe's answer; a nil *Health is no answer at all.
type Health struct {
	Status int
	Proof  string
	Body   string
}

// LinkVerdict is "attached", or "solo" with a cause.
type LinkVerdict struct {
	Link  string
	Cause string
}

// Decision is what Route, Aside and After decide; only the set fields apply.
type Decision struct {
	Then   string
	Raise  string
	Warn   bool
	Detach bool
}

// Outcome is a forward that did not answer: refused with a code, or lost.
type Outcome struct {
	Refused   string
	Lost      bool
	Delivered bool
}

type ProbeCall struct {
	Method  string
	Path    string
	Headers map[string]string
}

// Answer is the proxy's answer to a forward, by Kind: "response", "refused"
// or "lost".
type Answer struct {
	Kind    string
	Status  int
	Headers [][2]string
	Empty   bool
	Code    string
	Message string
}

// Placement is an attached operation's headers and what Station-Redact and
// Station-Credential carry, or a Gap.
type Placement struct {
	Gap        string
	Headers    map[string]any
	Redact     []string
	Credential *string
}

// Envelope is protocol 1's request: Body is a string, or {"base64": ...}.
type Envelope struct {
	URL     string         `json:"url"`
	Method  string         `json:"method"`
	Headers map[string]any `json:"headers"`
	Body    any            `json:"body"`
}

type ProxyStatus struct {
	URL      string               `json:"url"`
	State    string               `json:"state"`
	Cause    string               `json:"cause,omitempty"`
	Sessions []ProxySessionStatus `json:"sessions"`
	Events   ProxyEventStatus     `json:"events"`
}

type ProxySessionStatus struct {
	Instance string `json:"instance"`
	State    string `json:"state"`
	Resolve  string `json:"resolve"`
}

type ProxyEventStatus struct {
	Queued  int `json:"queued"`
	Dropped int `json:"dropped"`
}

func TokenPath() string {
	home, _ := os.UserHomeDir()
	return filepath.Join(home, ".voxgig", "station", "token")
}

func Proof(token string, nonce string) string {
	mac := hmac.New(sha256.New, []byte(token))
	mac.Write([]byte(nonce))
	return hex.EncodeToString(mac.Sum(nil))
}

// AppName is the `app` a registration names: the module path of the nearest
// go.mod up from the application root, within its repository, else the main
// program's file name. A go.mod is to a go application what the canonical's
// package.json is to a Node one.
func AppName(root string, main string) string {
	if dir, err := filepath.Abs(root); nil == err {
		for {
			if name := modulePath(filepath.Join(dir, "go.mod")); "" != name {
				return name
			}
			parent := filepath.Dir(dir)
			if _, err := os.Stat(filepath.Join(dir, ".git")); nil == err || parent == dir {
				break
			}
			dir = parent
		}
	}
	if "" == main {
		return ""
	}
	return filepath.Base(main)
}

// Discover is §8.1: an explicit URL, else VOXGIG_STATION_URL, else loopback.
func Discover(proxy string, env string) string {
	if "auto" != proxy && "require" != proxy {
		return proxy
	}
	if "" != env {
		return env
	}
	return DefaultURL
}

// Opening is station-attach.md §1: where the link starts.
func Opening(proxy string, env string, token bool) LinkOpening {
	if "off" == proxy {
		return LinkOpening{Link: "off"}
	}
	base := Discover(proxy, env)
	if nil == httpBase(base) {
		return LinkOpening{Link: "solo", URL: base,
			Cause: "not found: \"" + base + "\" is not an http(s) URL"}
	}
	if token {
		return LinkOpening{Link: "probing", URL: base}
	}
	return LinkOpening{Link: "solo", URL: base, Cause: "not found"}
}

// ProbeRequest is station-attach.md §1: the probe carries a nonce for the
// proof, and no token.
func ProbeRequest(token string, nonce string) ProbeCall {
	path := "/v1/health?nonce=" + nonce
	return ProbeCall{Method: "GET", Path: path, Headers: WireHeaders(token, path, nil)}
}

var proofRe = regexp.MustCompile(`^[0-9a-f]{64}$`)

// Verdict is station-attach.md §1: the link after the probe's answer, or
// after none.
func Verdict(token string, nonce string, health *Health) LinkVerdict {
	if nil == health {
		return LinkVerdict{Link: "solo", Cause: "not found"}
	}
	if 401 == health.Status || 403 == health.Status {
		return LinkVerdict{Link: "solo", Cause: "auth failed"}
	}
	if code, _, ok := wireError([]byte(health.Body)); ok && "station_protocol" == code {
		return LinkVerdict{Link: "solo", Cause: "protocol " + Protocol + " not accepted"}
	}
	if !proofRe.MatchString(health.Proof) ||
		1 != subtle.ConstantTimeCompare([]byte(health.Proof), []byte(Proof(token, nonce))) {
		return LinkVerdict{Link: "solo", Cause: "proof-of-token failed"}
	}
	return LinkVerdict{Link: "attached"}
}

// Route is station-attach.md §1 and §4: how one operation goes, by the
// link's state.
func Route(proxy string, link string, rung string, live bool) Decision {
	if "attached" == link {
		if live {
			return Decision{Then: "forward"}
		}
		return Decision{Then: "direct"}
	}
	if "require" != proxy && !(live && "R2" == rung) {
		return Decision{Then: "direct"}
	}
	if "probing" == link {
		return Decision{Then: "wait"}
	}
	return Decision{Raise: "station_no_proxy"}
}

// Aside is station-attach.md §7: an operation the envelope cannot carry.
func Aside(proxy string, rung string) Decision {
	if strict(proxy, rung) {
		return Decision{Raise: "station_no_proxy"}
	}
	return Decision{Then: "direct", Warn: true}
}

// After is station-attach.md §5 and §6: what is left to do after a forward
// that did not answer.
func After(proxy string, rung string, attempt int, outcome Outcome) Decision {
	strictly := strict(proxy, rung)
	if outcome.Lost {
		if strictly {
			return Decision{Detach: true, Raise: "station_no_proxy"}
		}
		if outcome.Delivered {
			return Decision{Detach: true, Then: "transport"}
		}
		return Decision{Detach: true, Then: "direct"}
	}
	code := outcome.Refused
	if 0 == attempt && ("station_no_session" == code || "station_grant_expired" == code) {
		return Decision{Then: "renew"}
	}
	if "station_upstream" == code {
		return Decision{Then: "transport"}
	}
	if IsKnownCode(code) {
		return Decision{Raise: code}
	}
	if "station_forward_invalid" == code || "station_register_invalid" == code {
		return Decision{Raise: "station_protocol"}
	}
	if strictly {
		return Decision{Detach: true, Raise: "station_no_proxy"}
	}
	return Decision{Detach: true, Then: "direct"}
}

// Reprobes is station-attach.md §6: under auto, a link that never attached
// is not probed again.
func Reprobes(proxy string, ever bool) bool {
	return ever || "require" == proxy
}

// NextBackoff is the reprobe backoff of station-attach.md §6.
func NextBackoff(wait int) int {
	if wait*2 < BackoffMax {
		return wait * 2
	}
	return BackoffMax
}

// Placed is station-attach.md §4 and §7: an attached operation's headers, and
// what Station-Redact and Station-Credential carry.
func Placed(rung string, fullurl string, headers map[string]any,
	placeholder string, value string, carries any) Placement {

	urls := Carried(carries, "url")
	if "R1" == rung {
		sendurl, sent := Substitute(fullurl, headers, placeholder, value)
		query := sendurl != fullurl
		if query && !urls {
			return Placement{Gap: "url"}
		}
		changed := []string{}
		for name, raw := range headers {
			if text, is := raw.(string); is && sent[name] != text {
				changed = append(changed, name)
			}
		}
		put := Placement{Headers: sent, Redact: redactNames(changed)}
		if query {
			put.Credential = &value
		}
		return put
	}
	if "R2" == rung && !urls {
		if sendurl, _ := Substitute(fullurl, nil, placeholder, "\u0000"); sendurl != fullurl {
			return Placement{Gap: "url"}
		}
	}
	copied := make(map[string]any, len(headers))
	for name, raw := range headers {
		copied[name] = raw
	}
	return Placement{Headers: copied, Redact: []string{}}
}

// EnvelopeOf is station-attach.md §4: protocol 1's envelope, or nil for a
// body it cannot carry.
func EnvelopeOf(fullurl string, method string, headers map[string]any,
	body any, carries any) *Envelope {

	sent, ok := envelopeBody(body, Carried(carries, "body"))
	if !ok {
		return nil
	}
	if "" == method {
		method = "GET"
	}
	return &Envelope{
		URL:     fullurl,
		Method:  strings.ToUpper(method),
		Headers: envelopeHeaders(headers),
		Body:    sent,
	}
}

// Carried is station-attach.md §2: does the binding say the proxy carries this?
func Carried(carries any, what string) bool {
	switch list := carries.(type) {
	case []any:
		for _, item := range list {
			if what == item {
				return true
			}
		}
	case []string:
		for _, item := range list {
			if what == item {
				return true
			}
		}
	}
	return false
}

// ForwardHeaders is station-attach.md §4: the headers one POST /v1/forward
// adds. A nil grant or credential is none.
func ForwardHeaders(session string, instance string, corr string, grant *string,
	redact []string, credential *string) map[string]string {

	headers := map[string]string{
		"station-session": session,
		"station-plugin":  instance,
		"content-type":    "application/json",
	}
	if "" != corr {
		headers["station-corr"] = corr
	}
	if nil != grant {
		headers["station-grant"] = *grant
	}
	if names := redactNames(redact); 0 < len(names) {
		headers["station-redact"] = strings.Join(names, ", ")
	}
	if nil != credential {
		headers["station-credential"] = EncodeQueryValue(*credential)
	}
	return headers
}

// WireHeaders is §8.1: every call names the protocol, and every call but the
// probe carries the token.
func WireHeaders(token string, path string, headers map[string]string) map[string]string {
	all := make(map[string]string, len(headers)+2)
	for name, value := range headers {
		all[name] = value
	}
	all["station-protocol"] = Protocol
	if !strings.HasPrefix(path, "/v1/health") {
		all["authorization"] = "Bearer " + token
	}
	return all
}

var digitsRe = regexp.MustCompile(`^[0-9]+$`)

// AnswerOf is station-attach.md §4 and §5: the proxy's answer to a forward,
// from its raw header pairs, flattened.
func AnswerOf(raw []string, body []byte) Answer {
	text, has := rawHeader(raw, "station-status")
	if !has {
		if code, message, ok := wireError(body); ok {
			return Answer{Kind: "refused", Code: code, Message: message}
		}
		return Answer{Kind: "lost"}
	}
	status := 0
	if digitsRe.MatchString(text) {
		if n, err := strconv.Atoi(text); nil == err {
			status = n
		}
	}
	if !(200 <= status && status <= 599) {
		return Answer{Kind: "refused", Code: "station_upstream",
			Message: "upstream status " + text + " cannot be carried"}
	}
	headers := [][2]string{}
	for i := 0; i+1 < len(raw); i += 2 {
		name := strings.ToLower(raw[i])
		if strings.HasPrefix(name, "station-up-") {
			headers = append(headers, [2]string{name[len("station-up-"):], raw[i+1]})
		}
	}
	return Answer{Kind: "response", Status: status, Headers: headers,
		Empty: 204 == status || 205 == status || 304 == status}
}

// R2 and `require` never send around the proxy.
func strict(proxy string, rung string) bool {
	return "require" == proxy || "R2" == rung
}

func httpBase(text string) *url.URL {
	base, err := url.Parse(text)
	if nil != err || "" == base.Host || ("http" != base.Scheme && "https" != base.Scheme) {
		return nil
	}
	return base
}

// The proxy reads the names case-insensitively; one spelling and order keeps
// ports alike.
func redactNames(names []string) []string {
	seen := map[string]bool{}
	out := []string{}
	for _, name := range names {
		lower := strings.ToLower(name)
		if !seen[lower] {
			seen[lower] = true
			out = append(out, lower)
		}
	}
	sort.Strings(out)
	return out
}

// Text travels as a JSON string, and so do bytes that are UTF-8, byte order
// mark included; other bytes only as base64.
func envelopeBody(body any, bytesCarried bool) (any, bool) {
	switch sent := body.(type) {
	case nil:
		return "", true
	case string:
		if utf8.ValidString(sent) {
			return sent, true
		}
		return envelopeBody([]byte(sent), bytesCarried)
	case url.Values:
		return sent.Encode(), true
	case []byte:
		if utf8.Valid(sent) {
			return string(sent), true
		}
		if bytesCarried {
			return map[string]any{"base64": base64.StdEncoding.EncodeToString(sent)}, true
		}
	}
	return nil, false
}

// The proxy's client negotiates compression itself and hands back plain bytes.
func envelopeHeaders(headers map[string]any) map[string]any {
	out := map[string]any{}
	for name, raw := range headers {
		if nil == raw || "accept-encoding" == strings.ToLower(name) {
			continue
		}
		switch list := raw.(type) {
		case []any:
			texts := make([]string, len(list))
			for i, item := range list {
				texts[i] = stringText(item)
			}
			out[name] = texts
		case []string:
			out[name] = append([]string{}, list...)
		default:
			out[name] = stringText(raw)
		}
	}
	return out
}

// What String(value) gives in JavaScript, for a value JSON can hold.
func stringText(raw any) string {
	switch value := raw.(type) {
	case string:
		return value
	case nil:
		return "null"
	case []any:
		texts := make([]string, len(value))
		for i, one := range value {
			if nil != one {
				texts[i] = stringText(one)
			}
		}
		return strings.Join(texts, ",")
	case map[string]any:
		return "[object Object]"
	}
	if num, is := tonum(raw); is {
		return numberText(num)
	}
	return fmt.Sprint(raw)
}

// ECMAScript's Number::toString of the double.
func numberText(num float64) string {
	switch {
	case math.IsNaN(num):
		return "NaN"
	case math.IsInf(num, 1):
		return "Infinity"
	case math.IsInf(num, -1):
		return "-Infinity"
	case 0 == num:
		return "0"
	case num < 0:
		return "-" + numberText(-num)
	}
	// The fewest digits that read back as num, and the point of 0.digits.
	mantissa, exp, _ := strings.Cut(strconv.FormatFloat(num, 'e', -1, 64), "e")
	digits := strings.Replace(mantissa, ".", "", 1)
	point, _ := strconv.Atoi(exp)
	point++
	k := len(digits)
	switch {
	case k <= point && point <= 21:
		return digits + strings.Repeat("0", point-k)
	case 0 < point && point <= 21:
		return digits[:point] + "." + digits[point:]
	case -6 < point && point <= 0:
		return "0." + strings.Repeat("0", -point) + digits
	}
	text := digits[:1]
	if 1 < k {
		text += "." + digits[1:]
	}
	if point < 1 {
		return text + "e-" + strconv.Itoa(1-point)
	}
	return text + "e+" + strconv.Itoa(point-1)
}

func modulePath(file string) string {
	text, err := os.ReadFile(file)
	if nil != err {
		return ""
	}
	for _, line := range strings.Split(string(text), "\n") {
		if at := strings.Index(line, "//"); -1 != at {
			line = line[:at]
		}
		fields := strings.Fields(line)
		if 2 == len(fields) && "module" == fields[0] {
			if name, err := strconv.Unquote(fields[1]); nil == err {
				return name
			}
			return fields[1]
		}
	}
	return ""
}

func readToken() (string, bool) {
	text, err := os.ReadFile(TokenPath())
	if nil != err {
		return "", false
	}
	token := strings.TrimSpace(string(text))
	return token, "" != token
}

func rawHeader(raw []string, name string) (string, bool) {
	for i := 0; i+1 < len(raw); i += 2 {
		if strings.ToLower(raw[i]) == name {
			return raw[i+1], true
		}
	}
	return "", false
}

func wireError(body []byte) (string, string, bool) {
	// The error for a number past the largest double leaves the rest read.
	var parsed any
	_ = json.Unmarshal(body, &parsed)
	failure, _ := asMap(parsed)["error"].(map[string]any)
	code, is := failure["code"].(string)
	if !is {
		return "", "", false
	}
	message, _ := failure["message"].(string)
	return code, message, true
}
