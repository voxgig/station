package daemon

import (
	"bytes"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"regexp"
	"slices"
	"sort"
	"strconv"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/voxgig/station/proxy/internal/jsjson"
)

// forwardEnvelope is §8.2's request envelope. Header values may be a
// string or a list of strings. The body is buffered in v1 with the
// §8.5 32 MB limit; streaming uploads are an open question (§18).
type forwardEnvelope struct {
	URL     string         `json:"url"`
	Method  string         `json:"method"`
	Headers map[string]any `json:"headers"`
	Body    envelopeBody   `json:"body"`
}

// carries names what an envelope may hold beyond protocol 1's text body
// and header-only credentials; the binding advertises it.
var carries = []string{"body", "url"}

// envelopeBody is a JSON string, or {"base64": "<bytes>"} for a body
// that is not text. A proxy that predates the object form refuses it,
// so base64 text can never go upstream in place of the bytes.
type envelopeBody struct {
	bytes  []byte
	binary bool
}

var errEnvelopeBody = errors.New(
	`envelope body must be a string or {"base64": "<standard base64, padded>"}`)

func (b *envelopeBody) UnmarshalJSON(data []byte) error {
	var text string
	if err := json.Unmarshal(data, &text); err == nil {
		b.bytes, b.binary = []byte(text), false
		return nil
	}
	var obj map[string]json.RawMessage
	if err := json.Unmarshal(data, &obj); err != nil || len(obj) != 1 {
		return errEnvelopeBody
	}
	var encoded string
	if raw, ok := obj["base64"]; !ok || json.Unmarshal(raw, &encoded) != nil {
		return errEnvelopeBody
	}
	decoded, err := base64.StdEncoding.DecodeString(encoded)
	if err != nil || base64.StdEncoding.EncodeToString(decoded) != encoded {
		return errEnvelopeBody
	}
	b.bytes, b.binary = decoded, true
	return nil
}

// credentialHeader reads Station-Credential: the R1 value, percent-encoded
// as the libraries encode a query value (§5.3), in that one spelling.
func credentialHeader(h string) (string, bool) {
	value, err := url.PathUnescape(h)
	if err != nil || encodeQueryValue(value) != h {
		return "", false
	}
	return value, true
}

// placeholderRe matches any instance's inert credential placeholder (the
// `placeholder` corpus section pins the form, `[station:<instance>]`), which
// a capture never mistakes for a credential. Injection replaces a
// placeholder in place, which is what preserves an auth scheme prefix: the
// envelope's "Bearer [station:x]" becomes "Bearer <value>".
var placeholderRe = regexp.MustCompile(`\[station:[^\]]*\]`)

func placeholderFor(ref string) string {
	return "[station:" + ref + "]"
}

// takesPlaceholder: an instance's value goes into its own placeholder and a
// create() clone's, which registers as the instance (station-attach.md §2)
// and runs as `<api>$<digits>`, a ref no declared instance has; known names
// the refs this proxy knows as instances. A sibling's stays as sent.
func takesPlaceholder(own string, known func(string) bool) func(string) bool {
	return func(ref string) bool {
		if ref == own {
			return true
		}
		api, tag, tagged := strings.Cut(ref, "$")
		return tagged && api == refapi(own) && digitsOnly(tag) && !known(ref)
	}
}

func (s *Server) placeholders(ref string) func(string) bool {
	return takesPlaceholder(ref, s.policy.Known)
}

func digitsOnly(s string) bool {
	for i := 0; i < len(s); i++ {
		if s[i] < '0' || s[i] > '9' {
			return false
		}
	}
	return s != ""
}

func newUpstreamClient(timeout time.Duration, transport http.RoundTripper) *http.Client {
	return &http.Client{
		Transport: transport,
		Timeout:   timeout,
		CheckRedirect: func(req *http.Request, via []*http.Request) error {
			return http.ErrUseLastResponse
		},
	}
}

type cappedBuffer struct {
	max   int
	buf   bytes.Buffer
	total int64
}

func (c *cappedBuffer) Write(p []byte) (int, error) {
	c.total += int64(len(p))
	if room := c.max - c.buf.Len(); room > 0 {
		if len(p) > room {
			c.buf.Write(p[:room])
		} else {
			c.buf.Write(p)
		}
	}
	return len(p), nil
}

func (c *cappedBuffer) truncated() bool { return c.total > int64(c.buf.Len()) }

func parseRedactNames(header string) map[string]bool {
	names := map[string]bool{}
	for _, part := range strings.Split(header, ",") {
		if name := strings.ToLower(strings.TrimSpace(part)); name != "" {
			names[name] = true
		}
	}
	return names
}

func envelopeHeaders(raw map[string]any) (http.Header, error) {
	h := http.Header{}
	for k, v := range raw {
		switch value := v.(type) {
		case string:
			h.Add(k, value)
		case []any:
			for _, item := range value {
				s, ok := item.(string)
				if !ok {
					return nil, fmt.Errorf("header %q: values must be strings", k)
				}
				h.Add(k, s)
			}
		default:
			return nil, fmt.Errorf("header %q: value must be a string or list of strings", k)
		}
	}
	return h, nil
}

// envelopeHost returns the envelope's Host override, if any. Go's
// http.Header canonicalizes the name, so a client's `host:` and `Host:`
// are one key here; the FIRST value is the one the request would carry.
func envelopeHost(h http.Header) string {
	for k, vs := range h {
		if strings.EqualFold(k, "Host") && len(vs) > 0 {
			return vs[0]
		}
	}
	return ""
}

// inject swaps the value in for each placeholder that takes it, in the
// header values and the URL's query (§5.3), and returns the URL to send and
// whether it placed any.
func inject(h http.Header, rawURL string, takes func(string) bool, value string) (string, bool) {
	placed := false
	for k, vs := range h {
		for i, v := range vs {
			if swapped, ok := swapHeader(v, takes, value); ok {
				vs[i] = swapped
				placed = true
			}
		}
		h[k] = vs
	}
	sendURL, inQuery := swapQuery(rawURL, takes, value)
	return sendURL, placed || inQuery
}

// swapHeader reads a header as the library's substitute does: raw only.
func swapHeader(v string, takes func(string) bool, value string) (string, bool) {
	var out strings.Builder
	swapped := false
	for i := 0; i < len(v); {
		if n, ref := rawPlaceholderAt(v, i); n > 0 && takes(ref) {
			out.WriteString(value)
			i += n
			swapped = true
			continue
		}
		out.WriteByte(v[i])
		i++
	}
	if !swapped {
		return v, false
	}
	return out.String(), true
}

func rawPlaceholderAt(v string, i int) (int, string) {
	const head = "[station:"
	if !strings.HasPrefix(v[i:], head) {
		return 0, ""
	}
	start := i + len(head)
	for j := start; j < len(v); j++ {
		if v[j] == ']' && j > start {
			return j + 1 - i, v[start:j]
		}
		if !refByte(v[j]) {
			return 0, ""
		}
	}
	return 0, ""
}

// swapQuery puts the value, percent-encoded strictly, at each placeholder in
// the query that takes it; the path, the fragment and the rest stay as sent.
func swapQuery(rawURL string, takes func(string) bool, value string) (string, bool) {
	q := strings.IndexByte(rawURL, '?')
	hash := strings.IndexByte(rawURL, '#')
	if q < 0 || (hash >= 0 && hash < q) {
		return rawURL, false
	}
	end := len(rawURL)
	if hash >= 0 {
		end = hash
	}
	query := rawURL[q+1 : end]
	var out strings.Builder
	swapped := false
	for i := 0; i < len(query); {
		if n, ref := placeholderAt(query, i); n > 0 && takes(ref) {
			out.WriteString(encodeQueryValue(value))
			i += n
			swapped = true
			continue
		}
		out.WriteByte(query[i])
		i++
	}
	if !swapped {
		return rawURL, false
	}
	return rawURL[:q+1] + out.String() + rawURL[end:], true
}

// placeholderAt is the length and decoded ref of the placeholder at q[i:],
// or 0. An SDK may percent-encode each character, in either hex case, as it
// encodes any query value; the ref inside is §6.1's.
func placeholderAt(q string, i int) (int, string) {
	const head = "[station:"
	j := i
	for k := 0; k < len(head); k++ {
		if j >= len(q) {
			return 0, ""
		}
		b, n := queryUnit(q, j)
		if b != head[k] {
			return 0, ""
		}
		j += n
	}
	var ref []byte
	for j < len(q) {
		b, n := queryUnit(q, j)
		if b == ']' && len(ref) > 0 {
			return j + n - i, string(ref)
		}
		if !refByte(b) {
			return 0, ""
		}
		ref = append(ref, b)
		j += n
	}
	return 0, ""
}

// queryUnit reads one character of a query at i: a %XX escape decoded,
// or the byte itself.
func queryUnit(q string, i int) (byte, int) {
	if q[i] == '%' && i+2 < len(q) {
		if hi, ok := unhex(q[i+1]); ok {
			if lo, ok := unhex(q[i+2]); ok {
				return hi<<4 | lo, 3
			}
		}
	}
	return q[i], 1
}

func unhex(c byte) (byte, bool) {
	switch {
	case '0' <= c && c <= '9':
		return c - '0', true
	case 'a' <= c && c <= 'f':
		return c - 'a' + 10, true
	case 'A' <= c && c <= 'F':
		return c - 'A' + 10, true
	}
	return 0, false
}

func refByte(b byte) bool {
	return ('a' <= b && b <= 'z') || ('A' <= b && b <= 'Z') || ('0' <= b && b <= '9') ||
		strings.IndexByte(".~_-/@$", b) >= 0
}

func (s *Server) handleForward(w http.ResponseWriter, r *http.Request) {
	id := r.Header.Get("Station-Session")
	if id == "" {
		writeError(w, http.StatusBadRequest, CodeNoSession, "missing Station-Session header")
		return
	}
	if !s.sessions.Touch(id) {
		writeError(w, http.StatusNotFound, CodeNoSession, "unknown or expired session; re-register")
		return
	}
	sess, _ := s.sessions.Get(id)
	ref := sess.Plugin
	if sp := r.Header.Get("Station-Plugin"); sp != "" && sp != ref {
		writeError(w, http.StatusBadRequest, CodeForwardInvalid,
			fmt.Sprintf("Station-Plugin %q does not match the session's instance %q", sp, ref))
		return
	}
	corr := r.Header.Get("Station-Corr")
	redactNames := parseRedactNames(r.Header.Get("Station-Redact"))
	grantToken := r.Header.Get("Station-Grant")

	// Station-Credential (R1) is read by presence: a library that resolved
	// an empty value places it, as a direct send would.
	credential, hasCredential := "", false
	if vs := r.Header.Values("Station-Credential"); len(vs) > 0 {
		v, ok := credentialHeader(vs[0])
		if len(vs) > 1 || !ok {
			writeError(w, http.StatusBadRequest, CodeForwardInvalid,
				"Station-Credential must be one value, percent-encoded as a query value is, with upper-case hex")
			return
		}
		if grantToken != "" {
			writeError(w, http.StatusBadRequest, CodeForwardInvalid,
				"Station-Credential and Station-Grant together: the library resolves the credential or the proxy does, not both")
			return
		}
		credential, hasCredential = v, true
	}

	body, err := io.ReadAll(http.MaxBytesReader(w, r.Body, s.cfg.ForwardBodyLimit))
	if err != nil {
		var mbe *http.MaxBytesError
		if errors.As(err, &mbe) {
			writeError(w, http.StatusRequestEntityTooLarge, CodeBodyLimit,
				fmt.Sprintf("forward body over the %d byte limit", s.cfg.ForwardBodyLimit))
			return
		}
		writeError(w, http.StatusBadRequest, CodeForwardInvalid, "unreadable request body")
		return
	}

	var env forwardEnvelope
	if err := jsjson.Unmarshal(body, &env); err != nil {
		writeError(w, http.StatusBadRequest, CodeForwardInvalid,
			"envelope is not a JSON object: "+err.Error())
		return
	}
	target, err := url.Parse(env.URL)
	if err != nil || !target.IsAbs() || (target.Scheme != "http" && target.Scheme != "https") || target.Hostname() == "" {
		writeError(w, http.StatusBadRequest, CodeForwardInvalid,
			fmt.Sprintf("envelope url must be an absolute http(s) URL, got %q", env.URL))
		return
	}
	method := strings.ToUpper(env.Method)
	if method == "" {
		method = http.MethodGet
	}
	upHeaders, err := envelopeHeaders(env.Headers)
	if err != nil {
		writeError(w, http.StatusBadRequest, CodeForwardInvalid, err.Error())
		return
	}

	eff := s.policy.EffectiveFor(ref)
	// §16's allowlist, then its kill switch, in the library's order and
	// before any credential is resolved, approved or not: the proxy-side
	// profile decides, whatever the client believes or whether it checks
	// at all. The envelope names no operation, so only the method is
	// checked here.
	if code := allowCheck(eff.Allow, nil, method); code != allowOK {
		writeError(w, http.StatusForbidden, code, allowRefusal(code, ref, nil, method))
		return
	}
	if eff.Mode == ModeBlock {
		writeError(w, http.StatusForbidden, CodeBlocked, blockedMessage(ref))
		return
	}
	if eff.State == StateApproved {
		hosts := narrowHosts(eff.Hosts, descriptorBase(sess.Descriptor))
		if !hostAllowed(hosts, target.Hostname(), target.Port()) {
			writeError(w, http.StatusForbidden, CodeHostAllow,
				fmt.Sprintf("egress to %q denied by the hosts policy for %q (allowed: %s)",
					target.Hostname(), ref, strings.Join(hosts, ", ")))
			return
		}
	}

	if host := envelopeHost(upHeaders); host != "" &&
		!strings.EqualFold(host, target.Host) && !strings.EqualFold(host, target.Hostname()) {
		writeError(w, http.StatusForbidden, CodeHostAllow,
			fmt.Sprintf("envelope Host %q does not match the target authority %q for %q: "+
				"only the URL's authority is policed, so an override cannot re-aim the request",
				host, target.Host, ref))
		return
	}

	var transient []string
	if hasCredential {
		transient = append(transient, credential)
	}
	auth := descriptorAuth(sess.Descriptor)
	for name := range redactNames {
		for _, v := range upHeaders.Values(name) {
			transient = append(append(transient, v, afterScheme(v)), headerSecrets(name, v, auth)...)
		}
	}

	// R2 injection (§5.3): a valid per-instance grant lets the proxy
	// resolve the credential through ITS OWN sekreto by ITS OWN mapping
	// - the names and the kind come from proxy-side config and the
	// approval (§8.3), never from anything the client sent.
	injected := false
	sendURL := env.URL
	if grantToken != "" {
		grant, reason := s.grants.Validate(grantToken, ref, id, eff.Version)
		if grant == nil {
			writeError(w, http.StatusForbidden, CodeGrantExpired, reason)
			return
		}
		if !placesNone(grant.Kind, auth) {
			value, rerr := s.broker.credential(ref, grant.Secrets, grant.Kind)
			if rerr != nil {
				writeError(w, http.StatusBadGateway, rerr.code, rerr.message)
				return
			}
			var placed bool
			sendURL, placed = inject(upHeaders, env.URL, s.placeholders(ref), value)
			if !placed {
				sendURL = fillCredential(auth, upHeaders, sendURL, value)
			}
			injected = true
		}
	} else if hasCredential {
		// The library placed its headers itself (Station-Redact); what is
		// left for the proxy is the query, which the capture records with
		// the placeholder still in it.
		var placed bool
		sendURL, placed = inject(upHeaders, env.URL, s.placeholders(ref), credential)
		if !placed {
			writeError(w, http.StatusBadRequest, CodeForwardInvalid,
				"Station-Credential given, but the envelope holds no placeholder to place it in")
			return
		}
	}

	ureq, err := http.NewRequestWithContext(r.Context(), method, sendURL,
		bytes.NewReader(env.Body.bytes))
	if err != nil {
		writeError(w, http.StatusBadRequest, CodeForwardInvalid, err.Error())
		return
	}
	for k, vs := range upHeaders {
		if strings.EqualFold(k, "Host") {
			if len(vs) > 0 {
				ureq.Host = vs[0]
			}
			continue
		}
		ureq.Header[http.CanonicalHeaderKey(k)] = vs
	}

	start := s.cfg.Now()
	ures, err := s.upstream.Do(ureq)
	if err != nil {
		s.recordCapture(&exchange{
			sess: sess, corr: corr, eff: eff, redactNames: redactNames,
			transient: transient, injected: injected, auth: auth, env: &env,
			envHeaders: env.Headers, status: 0,
			duration: s.cfg.Now().Sub(start), upstreamErr: err.Error(),
		})
		// The error quotes the URL sent, which may hold a placed credential.
		msg, _ := scrubText("upstream request failed: "+err.Error(), transient)
		writeError(w, http.StatusBadGateway, CodeUpstream, s.broker.scrub(msg))
		return
	}
	defer ures.Body.Close()

	out := w.Header()
	out.Set("Station-Status", strconv.Itoa(ures.StatusCode))
	for k, vs := range ures.Header {
		for _, v := range vs {
			out.Add("Station-Up-"+k, v)
		}
	}
	out.Set("Content-Type", "application/octet-stream")
	w.WriteHeader(http.StatusOK)

	capBody := &cappedBuffer{max: s.cfg.CaptureBodyLimit}
	src := &readFailure{r: ures.Body}
	_, _ = io.Copy(w, io.TeeReader(src, capBody))
	bodyErr := ""
	if r.Context().Err() == nil {
		bodyErr = src.failure()
	}

	s.recordCapture(&exchange{
		sess: sess, corr: corr, eff: eff, redactNames: redactNames,
		transient: transient, injected: injected, auth: auth, env: &env,
		envHeaders: env.Headers, status: ures.StatusCode,
		resHeaders: ures.Header, resBody: capBody,
		duration: s.cfg.Now().Sub(start), bodyErr: bodyErr,
	})

	if bodyErr != "" {
		// The status is already sent, so only an answer cut short can say
		// the body failed. Flushing first puts the status on the wire, so
		// the link reads a cut answer rather than a lost proxy.
		_ = http.NewResponseController(w).Flush()
		panic(http.ErrAbortHandler)
	}
}

// readFailure keeps the error its reader failed with, as io.Copy's does not
// say which side failed.
type readFailure struct {
	r   io.Reader
	err error
}

func (f *readFailure) Read(p []byte) (int, error) {
	n, err := f.r.Read(p)
	if err != nil && err != io.EOF {
		f.err = err
	}
	return n, err
}

func (f *readFailure) failure() string {
	if f.err == nil {
		return ""
	}
	return f.err.Error()
}

func descriptorBase(descriptor json.RawMessage) string {
	var probe struct {
		Base string `json:"base"`
	}
	_ = jsjson.Unmarshal(descriptor, &probe)
	return probe.Base
}

func descriptorAuth(descriptor json.RawMessage) *mcpAuth {
	var probe struct {
		Auth *mcpAuth `json:"auth"`
	}
	_ = jsjson.Unmarshal(descriptor, &probe)
	return probe.Auth
}

type exchange struct {
	sess        Session
	corr        string
	eff         Effective
	redactNames map[string]bool
	transient   []string
	injected    bool
	auth        *mcpAuth
	env         *forwardEnvelope
	envHeaders  map[string]any
	status      int
	resHeaders  http.Header
	resBody     *cappedBuffer
	duration    time.Duration
	upstreamErr string
	bodyErr     string
}

// credentialHeaderNames names the headers a capture at depth headers would
// show redacted or holding a placeholder that takes the instance's value,
// but for the one-time headers a replay mints afresh.
func (x *exchange) credentialHeaderNames(headers http.Header, takes func(string) bool) []string {
	var names []string
	for k, vs := range headers {
		lk := strings.ToLower(k)
		if isOneTimeHeader(k) {
			continue
		}
		for _, v := range vs {
			_, holds := swapHeader(v, takes, "")
			if v != "" && (redactHeaderList[lk] || x.redactNames[lk] || holds || x.unmarked(k, v)) {
				names = append(names, http.CanonicalHeaderKey(k))
				break
			}
		}
	}
	sort.Strings(names)
	return names
}

// unmarked is whether a listed header, or the one the descriptor names, holds a
// credential no Station-Redact marks, as one an SDK keeps and places itself.
func (x *exchange) unmarked(name string, value string) bool {
	where, place := credentialPlace(x.auth)
	listed := redactHeaderList[strings.ToLower(name)] && !isOneTimeHeader(name) ||
		where == "header" && strings.EqualFold(name, place)
	return listed && value != "" && !x.redactNames[strings.ToLower(name)] && !placeholderRe.MatchString(value)
}

// lossyHeader names a header the scrub changed and no replay restores, if any.
func (x *exchange) lossyHeader(sent http.Header, kept http.Header) string {
	for _, name := range sortedKeysOf(sent) {
		lk := strings.ToLower(name)
		if !redactHeaderList[lk] && !x.redactNames[lk] && !slices.Equal(sent[name], kept[name]) {
			return name
		}
	}
	return ""
}

// A guessed credential leaves its own place whatever it is, and the rest of the
// capture only where it reads as a key: from the first length unless it is words
// alone, as `undefined` is, and from the second in any case.
const (
	guessedLength    = 8
	guessedKeyLength = 16
	dummyLength      = 4
)

var wordsRe = regexp.MustCompile(`^(?:(?:^|[-_./@ ]+)(?:\p{Lu}?[\p{Ll}\p{Lm}\p{Lo}\p{M}]+|\p{Lu}+))+[-_./@ ]*$`)

func queryText(written string) string {
	if read, err := url.QueryUnescape(written); err == nil {
		return read
	}
	return written
}

// guesses is each value that reads as a key, as written and as a URL reads it.
func guesses(written ...string) (secrets []string) {
	for _, text := range written {
		inPath, _ := url.PathUnescape(text)
		inQuery := queryText(text)
		if wordsRe.MatchString(inQuery) && utf8.RuneCountInString(inQuery) < guessedKeyLength {
			continue
		}
		for _, secret := range []string{text, inPath, inQuery} {
			if utf8.RuneCountInString(secret) >= guessedLength && !slices.Contains(secrets, secret) {
				secrets = append(secrets, secret)
			}
		}
	}
	return secrets
}

// afterScheme is the last word of a header's value, if a scheme is before it.
func afterScheme(value string) string {
	value = strings.TrimSpace(value)
	if at := strings.LastIndexByte(value, ' '); at >= 0 {
		return value[at+1:]
	}
	return ""
}

func headerSecrets(name string, value string, auth *mcpAuth) []string {
	if strings.EqualFold(name, "Cookie") {
		return cookieSecrets(value, auth)
	}
	value = strings.TrimSpace(value)
	scheme, rest, schemed := strings.Cut(value, " ")
	rest, last := strings.TrimSpace(rest), ""
	if !strings.ContainsAny(strings.TrimRight(rest, "="), "=:") {
		last = afterScheme(value)
	}
	if !schemed || strings.Contains(scheme, "=") {
		rest = value
	}
	// `key="KEY"`, `ApiKey user:KEY` and `Bearer Bearer KEY`.
	at := strings.IndexAny(rest, "=:")
	secrets := guesses(value, rest, strings.Trim(rest[at+1:], `"`), last)
	named, _ := namedCredentials(value, nil, true)
	secrets = append(secrets, named...)
	if strings.EqualFold(scheme, "Basic") {
		if pair, err := base64.RawStdEncoding.DecodeString(strings.TrimRight(last, "=")); err == nil {
			user, password, _ := strings.Cut(string(pair), ":")
			secrets = append(secrets, pairSecrets(user, password)...)
		}
	}
	return secrets
}

// pairSecrets is a user:password pair, also as Basic sends it, and each half that
// may be the key: the user name only beside a dummy password, and if it is no name.
func pairSecrets(user string, password string) []string {
	pair, key := user+":"+password, ""
	dummy := len(password) < dummyLength || len(user) >= guessedKeyLength && wordsRe.MatchString(password)
	named := wordsRe.MatchString(user) || strings.Contains(user, "@")
	if dummy && !named {
		key = user
	}
	return guesses(pair, base64.StdEncoding.EncodeToString([]byte(pair)), password, key)
}

// cookieSecrets is each credential cookie but the proxy's own.
func cookieSecrets(value string, auth *mcpAuth) []string {
	_, place := credentialPlace(auth)
	var secrets []string
	for _, pair := range strings.Split(value, ";") {
		key, written, _ := strings.Cut(strings.TrimSpace(pair), "=")
		written = strings.Trim(written, `"`)
		read := queryText(written)
		likely := utf8.RuneCountInString(read) >= guessedKeyLength && !wordsRe.MatchString(read)
		if (key == place || likely) && !placeholderRe.MatchString(written) {
			secrets = append(secrets, guesses(written)...)
		}
	}
	return secrets
}

func until(text string, stops string) string {
	if end := strings.IndexAny(text, stops); end >= 0 {
		return text[:end]
	}
	return text
}

// queryPairs is each `&name=value` of a parameter in the URL, as written, also
// where an SDK wrote a second `?` or a bare `#` before it.
func queryPairs(rawURL string, name string) []string {
	var pairs []string
	for at := 0; at < len(rawURL); at++ {
		if strings.IndexByte("?&#", rawURL[at]) < 0 {
			continue
		}
		written, value, _ := strings.Cut(until(rawURL[at+1:], "?&#"), "=")
		if key, err := url.QueryUnescape(written); err == nil && key == name && value != "" {
			end := at + 1 + len(until(rawURL[at+1:], "&#"))
			pairs = append(pairs, rawURL[at:end])
			at = end - 1
		}
	}
	return pairs
}

// urlPairRe finds the user:password@ of a URL, which is sent as Basic.
var urlPairRe = regexp.MustCompile(`^[^/?#]*//([^/?#]+)@`)

// unmarkedCredentials is what to scrub of those in the headers, each of which it
// blanks, and in the URL, and whether there are any.
func (x *exchange) unmarkedCredentials(headers http.Header) (secrets []string, found bool) {
	for k, vs := range headers {
		cookie := strings.EqualFold(k, "Cookie") && !x.redactNames["cookie"]
		for i, v := range vs {
			unmarked := x.unmarked(k, v)
			if !unmarked && !cookie {
				continue
			}
			if held := headerSecrets(k, v, x.auth); unmarked || len(held) > 0 {
				secrets, found = append(secrets, held...), true
				vs[i] = redactedMarker
			}
		}
	}
	if m := urlPairRe.FindStringSubmatch(x.env.URL); m != nil {
		user, password, paired := strings.Cut(m[1], ":")
		user, _ = url.PathUnescape(user)
		password, _ = url.PathUnescape(password)
		if held := pairSecrets(user, password); paired || slices.Contains(held, user) {
			secrets, found = append(append(secrets, m[1]), held...), true
		}
	}
	if where, name := credentialPlace(x.auth); where == "query" {
		for _, pair := range queryPairs(x.env.URL, name) {
			_, written, _ := strings.Cut(pair, "=")
			if placeholderRe.MatchString(queryText(written)) {
				continue
			}
			held := guesses(written)
			if !slices.Contains(held, written) {
				held = append(held, pair)
			}
			secrets, found = append(secrets, held...), true
		}
	}
	return secrets, found
}

// bodyCredentialRe finds credential-shaped assignments in a request
// body, `client_secret=...` in a form post or `"refresh_token": "..."`
// in JSON, which §15's header rule cannot see. It tests the shape, as the
// proxy cannot know the value. A body cut at its bound may not close a string.
var bodyCredentialRe = regexp.MustCompile(
	`(?i)([^\s{,;-][ \t]+)?(?:\b|%5B)(?:client[_-]?secret|client[_-]?assertion|refresh[_-]?token|` +
		`access[_-]?token|id[_-]?token|session[_-]?token|private[_-]?key|` +
		`api[_-]?key|apikey|password|passwd|passcode|credential|assertion|` +
		`secret|token|bearer)("|\]|%5D)?\s*` +
		`(?:[:=]\s*"((?:[^"\\]|\\.)*)|([:=])\s*([^"'&,\s}\]][^"&,\s}\]]*))`)

// namedCredentials is what to scrub of those the values do not wholly cover, in
// a body or a header's parameters, and whether there are any.
func namedCredentials(text string, values []string, header bool) (secrets []string, found bool) {
	forms := formsOf(values)
	for _, m := range bodyCredentialRe.FindAllStringSubmatch(text, -1) {
		before, closed, quoted, sign, bare := m[1], m[2], m[3], m[4], m[5]
		value, read := quoted+bare, ""
		if value == "" || placeholderRe.MatchString(value) {
			continue
		}
		if left, _ := forms.redact(value); left == redactedMarker {
			continue
		}
		found = true
		switch {
		case quoted != "":
			_ = jsjson.Unmarshal([]byte(`"`+quoted+`"`), &read)
		case header || before == "":
			read = until(bare, ";")
		case closed == "" && sign == ":":
			// A body's `the token: abc` may be prose.
			continue
		}
		secrets = append(secrets, guesses(value, read)...)
	}
	return secrets, found
}

func (s *Server) recordCapture(x *exchange) uint64 {
	depth := x.eff.Capture
	if depth != "meta" && depth != "headers" && depth != "full" {
		depth = "meta"
	}

	envHdr, _ := envelopeHeaders(x.envHeaders)

	// Scrub set: this exchange's transient Station-Redact values plus
	// every value the proxy's broker ever resolved (§5.3, §7 - exact
	// match, no length floor). Computed before the degrade check
	// because that check asks exactly what this set can cover.
	values := append(append([]string(nil), x.transient...), s.broker.heldValues()...)

	sentReqBody := x.env.Body.bytes
	if len(sentReqBody) > s.cfg.CaptureBodyLimit {
		sentReqBody = sentReqBody[:s.cfg.CaptureBodyLimit]
	}
	// Bytes are stored by size alone, as no scrub or JSON string holds them
	// faithfully, yet the degrade check reads them: a response may echo them.
	storedReqBody := ""
	if !x.env.Body.binary {
		storedReqBody = string(sentReqBody)
	}

	unmarked, carries := x.unmarkedCredentials(envHdr)
	var answer answerScan
	var resHeaders http.Header
	resBody := ""
	if depth != "meta" {
		secrets, found := namedCredentials(string(sentReqBody), values, false)
		unmarked, carries = append(unmarked, secrets...), carries || found
		resHeaders = answer.headers(x.resHeaders)
		if x.resBody != nil {
			resBody = answer.text(x.resBody.buf.String())
		}
	}
	degraded := false
	if depth == "full" && carries {
		// §15: a body may hold the credential in a form the proxy cannot
		// find, so store none, and say so in status.
		depth = "headers"
		degraded = true
	}
	values = append(append(values, unmarked...), answer.secrets...)

	entry := &CaptureEntry{
		Session:  x.sess.ID,
		Plugin:   x.sess.Plugin,
		Corr:     x.corr,
		Depth:    depth,
		Degraded: degraded,
	}
	entry.ReqMethod = strings.ToUpper(x.env.Method)
	if entry.ReqMethod == "" {
		entry.ReqMethod = http.MethodGet
	}
	reqURL, urlRedacted := scrubText(x.env.URL, values)
	entry.ReqURL = reqURL
	entry.ReqBodyBytes = int64(len(x.env.Body.bytes))
	entry.ReqBinary = x.env.Body.binary
	entry.Injected = x.injected
	entry.Status = x.status
	entry.DurationMs = x.duration.Milliseconds()
	if x.resBody != nil {
		entry.ResBodyBytes = x.resBody.total
	}

	replayable, reason := true, ""
	if urlRedacted {
		replayable, reason = false, lossyURL
	}
	if depth == "meta" {
		entry.CredentialHeaders = x.credentialHeaderNames(envHdr, s.placeholders(x.sess.Plugin))
	}
	if depth == "headers" || depth == "full" {
		entry.ReqHeaders = scrubHeaders(envHdr, x.redactNames, values)
		if name := x.lossyHeader(envHdr, entry.ReqHeaders); name != "" {
			replayable, reason = false, "its "+name+" header was redacted at capture"
		}
		if x.resHeaders != nil {
			entry.ResHeaders = scrubHeaders(resHeaders, nil, values)
		}
	}
	if depth == "full" {
		entry.ReqTruncated = !x.env.Body.binary && len(storedReqBody) < len(x.env.Body.bytes)
		scrubbed, changed := scrubText(storedReqBody, values)
		entry.ReqBody = scrubbed

		// §8.5: replayable is false when the request body was truncated
		// or redaction replaced bytes the request needs. Redacted AUTH
		// HEADERS are the exception - replay restores those through the
		// credential path (§6) - so header redaction above never clears
		// the flag.
		if x.env.Body.binary && len(x.env.Body.bytes) > 0 {
			replayable, reason = false, "request body is bytes, which the capture records by size alone"
		} else if entry.ReqTruncated {
			replayable, reason = false, "request body truncated at capture"
		} else if changed {
			replayable, reason = false, "redaction replaced request-body bytes"
		}

		if x.resBody != nil {
			entry.ResBody, _ = scrubText(resBody, values)
			entry.ResTruncated = x.resBody.truncated()
		}
	} else if len(x.env.Body.bytes) > 0 {
		// A body the store never held cannot be re-issued byte-for-byte.
		replayable, reason = false, "request body not captured at depth "+depth
	}
	if x.upstreamErr != "" {
		msg, _ := scrubText("upstream error: "+x.upstreamErr, values)
		entry.Reason = msg
		replayable = false
		if reason == "" {
			reason = "upstream never answered"
		}
	}
	entry.Replayable = replayable
	if !replayable && entry.Reason == "" {
		entry.Reason = reason
	}
	if x.bodyErr != "" {
		msg, _ := scrubText("upstream body failed: "+x.bodyErr, values)
		if entry.Reason != "" {
			msg = entry.Reason + "; " + msg
		}
		entry.Reason = msg
	}

	return s.captures.Add(entry)
}
