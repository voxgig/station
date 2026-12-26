package daemon

import (
	"bytes"
	"crypto/rand"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"regexp"
	"strconv"
	"strings"

	"github.com/voxgig/station/proxy/internal/jsjson"
)

// oneTimeHeaders are stripped from a replay and minted afresh, so the API
// sees a new request rather than a retry of the captured one.
var oneTimeHeaders = []string{"Idempotency-Key"}

const lossyURL = "its URL was redacted at capture"

func isOneTimeHeader(name string) bool {
	for _, one := range oneTimeHeaders {
		if strings.EqualFold(name, one) {
			return true
		}
	}
	return false
}

// replayRequest is a capture rebuilt for sending. Its credential is a
// placeholder, or a header to restore, until the proxy places it.
type replayRequest struct {
	method      string
	capURL      string
	headers     http.Header
	body        []byte
	restore     []string
	placeholder bool
	minted      map[string]string
	set         []string
	notes       []string
}

// toolReplay re-issues one capture through the data plane's gates and
// credential path, each class of header as §6 has it.
func (s *Server) toolReplay(raw json.RawMessage) (any, *toolError) {
	if s.cfg.AgentReadDisabled {
		return nil, &toolError{Code: CodeAgentAllow, Message: "agent.read is disabled on this daemon"}
	}
	args := toolArgs(raw)
	id := argUint(args, "id")
	capture := s.captures.Find(id)
	if capture == nil {
		return nil, &toolError{Code: CodeNoCapture,
			Message: fmt.Sprintf("no capture %d (evicted or never recorded)", id)}
	}
	if !capture.Replayable {
		return nil, &toolError{Code: CodeReplayLossy,
			Message: fmt.Sprintf("capture %d cannot be reconstructed byte-for-byte: %s", id, capture.Reason)}
	}
	ref := capture.Plugin
	eff := s.policy.EffectiveFor(ref)
	// The capture names no operation, so only its method meets §16's allowlist.
	if code := allowCheck(eff.Allow, nil, capture.ReqMethod); code != allowOK {
		return nil, &toolError{Code: code, Message: allowRefusal(code, ref, nil, capture.ReqMethod)}
	}
	// Replay of a mutating capture sits behind the same write gate as a
	// mutating station_call.
	if mutatingMethod(capture.ReqMethod) {
		if !argBool(args, "mutate") {
			return nil, &toolError{Code: CodeAgentAllow,
				Message: fmt.Sprintf("capture %d is a mutating %s; pass mutate:true (and both write gates must be open)", id, capture.ReqMethod)}
		}
		if !s.cfg.AgentWrite {
			return nil, &toolError{Code: CodeAgentAllow,
				Message: "this daemon was started without --agent-write"}
		}
		if !eff.AgentWrite {
			return nil, &toolError{Code: CodeAgentAllow,
				Message: fmt.Sprintf("instance %q has no agent.write policy opt-in (§16)", capture.Plugin)}
		}
	}

	if eff.Mode == ModeBlock {
		return nil, &toolError{Code: CodeBlocked, Message: blockedMessage(ref)}
	}
	rawDesc := s.sessions.LatestDescriptor(ref)
	auth := descriptorAuth(rawDesc)

	takes := s.placeholders(ref)
	req, terr := rebuild(capture, auth, takes)
	if terr != nil {
		return nil, terr
	}
	if terr := req.apply(raw, capture, rawDesc, auth); terr != nil {
		return nil, terr
	}

	target, err := url.Parse(req.capURL)
	if err != nil || !target.IsAbs() || (target.Scheme != "http" && target.Scheme != "https") || target.Hostname() == "" {
		return nil, &toolError{Code: CodeForwardInvalid,
			Message: fmt.Sprintf("capture %d holds no absolute http(s) URL to send to: %q", id, req.capURL)}
	}
	if eff.State == StateApproved {
		hosts := narrowHosts(eff.Hosts, descriptorBase(rawDesc))
		if !hostAllowed(hosts, target.Hostname(), target.Port()) {
			return nil, &toolError{Code: CodeHostAllow,
				Message: fmt.Sprintf("egress to %q denied by the hosts policy for %q (allowed: %s)",
					target.Hostname(), ref, strings.Join(hosts, ", "))}
		}
	}
	if host := envelopeHost(req.headers); host != "" &&
		!strings.EqualFold(host, target.Host) && !strings.EqualFold(host, target.Hostname()) {
		return nil, &toolError{Code: CodeHostAllow,
			Message: fmt.Sprintf("capture %d carries Host %q, which does not match the target authority %q",
				id, host, target.Host)}
	}

	sendHeaders, sendURL := req.headers.Clone(), req.capURL
	capHeaders, capURL := req.headers.Clone(), req.capURL
	injected := false
	credentialNote := "none: the captured request carried no credential for the proxy to place"
	if capture.Injected || len(req.restore) > 0 || req.placeholder {
		if why := cannotPlace(ref, eff, rawDesc, auth); why != "" {
			return nil, &toolError{Code: CodeReplayLossy,
				Message: fmt.Sprintf("capture %d carried a credential, and %s", id, why)}
		}
		value, rerr := s.broker.credential(ref, eff.Secrets, eff.Kind)
		if rerr != nil {
			return nil, &toolError{Code: rerr.code, Message: rerr.message}
		}
		fill := len(req.restore) == 0 && !req.placeholder
		for _, name := range req.restore {
			sendHeaders.Set(name, credential(auth, value))
			capHeaders.Set(name, credential(auth, placeholderFor(ref)))
		}
		sendURL, _ = inject(sendHeaders, sendURL, takes, value)
		if fill {
			sendURL = fillCredential(auth, sendHeaders, sendURL, value)
			capURL = fillCredential(auth, capHeaders, capURL, placeholderFor(ref))
		}
		injected = true
		credentialNote = "sent: resolved proxy-side and placed where the captured request had it"
	}

	ureq, err := http.NewRequest(req.method, sendURL, bytes.NewReader(req.body))
	if err != nil {
		return nil, &toolError{Code: CodeForwardInvalid, Message: s.broker.scrub(err.Error())}
	}
	for k, vs := range sendHeaders {
		if strings.EqualFold(k, "Host") {
			if len(vs) > 0 {
				ureq.Host = vs[0]
			}
			continue
		}
		ureq.Header[k] = vs
	}

	shown := map[string]any{}
	for k, vs := range capHeaders {
		items := make([]any, len(vs))
		for i, v := range vs {
			items[i] = v
		}
		shown[k] = items
	}
	var transient []string
	redactNames := map[string]bool{}
	for name, value := range req.minted {
		transient = append(transient, value)
		redactNames[strings.ToLower(name)] = true
	}
	x := &exchange{
		sess: Session{ID: "agent", Plugin: ref}, corr: fmt.Sprintf("replay:%d", id),
		eff: eff, redactNames: redactNames, transient: transient, injected: injected, auth: auth,
		env:        &forwardEnvelope{URL: capURL, Method: req.method, Body: envelopeBody{bytes: req.body}},
		envHeaders: shown,
	}
	scrubSet := append(append([]string(nil), transient...), s.broker.heldValues()...)

	start := s.cfg.Now()
	ures, err := s.upstream.Do(ureq)
	if err != nil {
		x.duration, x.upstreamErr = s.cfg.Now().Sub(start), err.Error()
		s.recordCapture(x)
		msg, _ := scrubText("upstream request failed: "+err.Error(), scrubSet)
		return nil, &toolError{Code: CodeUpstream, Message: s.broker.scrub(msg)}
	}
	defer ures.Body.Close()

	capBody := &cappedBuffer{max: s.cfg.CaptureBodyLimit}
	src := &readFailure{r: ures.Body}
	_, _ = io.Copy(capBody, src)
	x.status, x.resHeaders, x.resBody = ures.StatusCode, ures.Header, capBody
	x.duration, x.bodyErr = s.cfg.Now().Sub(start), src.failure()
	newID := s.recordCapture(x)
	if x.bodyErr != "" {
		msg, _ := scrubText(fmt.Sprintf("upstream answered %d, and its body failed: %s",
			ures.StatusCode, x.bodyErr), scrubSet)
		return nil, &toolError{Code: CodeUpstream, Message: s.broker.scrub(msg)}
	}

	shownURL, _ := scrubText(capURL, scrubSet)
	responseBody, _ := scrubText(capBody.buf.String(), scrubSet)
	result := map[string]any{
		"replayOf":      id,
		"capture":       newID,
		"request":       map[string]any{"plugin": ref, "method": req.method, "url": shownURL},
		"status":        ures.StatusCode,
		"headers":       scrubHeaders(ures.Header, nil, scrubSet),
		"body":          responseBody,
		"bodyTruncated": capBody.truncated(),
		"durationMs":    x.duration.Milliseconds(),
		"credential":    credentialNote,
		"contentOrigin": "upstream-external",
	}
	if len(req.minted) > 0 {
		names := sortedKeysOf(req.minted)
		result["minted"] = names
		result["dedup"] = fmt.Sprintf("%s minted afresh: the API sees a new request, not a retry of capture %d",
			strings.Join(names, ", "), id)
	}
	if len(req.set) > 0 {
		result["set"] = req.set
	}
	if len(req.notes) > 0 {
		result["notes"] = req.notes
	}
	return result, nil
}

// rebuild reads the request back out of a capture. A header the capture
// holds redacted comes back only when it is the credential's own place,
// which the credential path restores, or a one-time header, which is
// minted afresh; anything else redacted is gone, and so is the replay.
func rebuild(c *CaptureEntry, auth *mcpAuth, takes func(string) bool) (*replayRequest, *toolError) {
	lossy := func(why string) *toolError {
		return &toolError{Code: CodeReplayLossy,
			Message: fmt.Sprintf("capture %d cannot be reconstructed: %s", c.ID, why)}
	}
	if strings.Contains(c.ReqURL, redactedMarker) {
		return nil, lossy(lossyURL)
	}
	r := &replayRequest{
		method:  c.ReqMethod,
		capURL:  c.ReqURL,
		headers: http.Header{},
		body:    []byte(c.ReqBody),
		minted:  map[string]string{},
	}
	where, place := credentialPlace(auth)
	if c.Depth == "meta" {
		r.notes = append(r.notes, "capture depth meta keeps no request headers, so the replay sends none but a credential the proxy places")
		for _, k := range c.CredentialHeaders {
			if where != "header" || !strings.EqualFold(k, place) {
				return nil, lossy(fmt.Sprintf("its %s header carried a credential, which a capture at depth meta does not keep, and replay restores only the credential's own place", k))
			}
			r.restore = append(r.restore, http.CanonicalHeaderKey(k))
		}
	}
	for k, vs := range c.ReqHeaders {
		r.headers[http.CanonicalHeaderKey(k)] = append(r.headers[http.CanonicalHeaderKey(k)], vs...)
	}
	for _, name := range oneTimeHeaders {
		if _, has := r.headers[name]; has {
			key := newIdempotencyKey()
			r.headers.Set(name, key)
			r.minted[name] = key
		}
	}
	for _, k := range sortedKeysOf(r.headers) {
		for _, v := range r.headers[k] {
			if !strings.Contains(v, redactedMarker) {
				if _, holds := swapHeader(v, takes, ""); holds {
					r.placeholder = true
				}
				continue
			}
			if where != "header" || !strings.EqualFold(k, place) || v != redactedMarker {
				return nil, lossy(fmt.Sprintf("its %s header was redacted at capture, and replay restores only the credential's own place", k))
			}
			r.restore = append(r.restore, k)
			break
		}
	}
	for _, k := range r.restore {
		r.headers.Del(k)
	}
	if _, has := swapQuery(c.ReqURL, takes, ""); has {
		r.placeholder = true
	}
	return r, nil
}

// cannotPlace says why the proxy cannot place this instance's credential,
// or nothing when it can.
func cannotPlace(ref string, eff Effective, rawDesc json.RawMessage, auth *mcpAuth) string {
	switch {
	case rawDesc == nil:
		return fmt.Sprintf("no live registration of %q holds a descriptor to say where the credential goes; is the application running?", ref)
	case auth != nil && !auth.Active:
		return "its descriptor now switches auth off"
	case placesNone(eff.Kind, auth):
		return "its credential is hmac, which the SDK signs itself, so the proxy places none"
	case eff.Resolve != "proxy":
		return "the application resolves it (R1), so the proxy holds none to place"
	case eff.State != StateApproved:
		return fmt.Sprintf("%s is not approved, so the proxy places none; run voxgig-station approve %s", ref, ref)
	}
	return ""
}

// newIdempotencyKey is a random UUID, the form idempotency keys take.
func newIdempotencyKey() string {
	var b [16]byte
	_, _ = rand.Read(b[:])
	b[6] = b[6]&0x0f | 0x40
	b[8] = b[8]&0x3f | 0x80
	return fmt.Sprintf("%x-%x-%x-%x-%x", b[0:4], b[4:6], b[6:8], b[8:10], b[10:16])
}

// apply makes the changes a replay's set asks for, each bound to the
// query, a path parameter or the JSON body: never the method, the host or
// the path's root.
func (r *replayRequest) apply(raw json.RawMessage, c *CaptureEntry, rawDesc json.RawMessage, auth *mcpAuth) *toolError {
	var args struct {
		Set json.RawMessage `json:"set"`
	}
	_ = jsjson.Unmarshal(raw, &args)
	if len(args.Set) == 0 || string(args.Set) == "null" {
		return nil
	}
	var set map[string]json.RawMessage
	if err := json.Unmarshal(args.Set, &set); err != nil {
		return &toolError{Code: CodeForwardInvalid,
			Message: "set is an object of query.<name>, params.<name> or body.<path> to the value each takes"}
	}
	invalid := func(key string, why string) *toolError {
		return &toolError{Code: CodeForwardInvalid, Message: fmt.Sprintf("set %s: %s", key, why)}
	}

	var body any
	bodySet := false
	for _, key := range sortedKeysOf(set) {
		value := set[key]
		where, name, _ := strings.Cut(key, ".")
		if name == "" {
			return invalid(key, "name the field: query.<name>, params.<name> or body.<path>; the method, host and path root never change")
		}
		switch where {
		case "query":
			text, ok := setText(value)
			if !ok {
				return invalid(key, "a query value is a string, number or boolean")
			}
			if in, place := credentialPlace(auth); in == "query" && strings.EqualFold(name, place) {
				return invalid(key, "that is where the credential goes, which only the credential path sets")
			}
			r.capURL = setQuery(r.capURL, name, text)
		case "params":
			text, ok := setText(value)
			if !ok {
				return invalid(key, "a path parameter is a string, number or boolean")
			}
			var desc mcpDescriptor
			if rawDesc == nil || jsjson.Unmarshal(rawDesc, &desc) != nil {
				return invalid(key, fmt.Sprintf("no live registration of %q holds a descriptor to find the path's parameters in", c.Plugin))
			}
			next, err := setPathParam(r.capURL, &desc, name, text)
			if err != nil {
				return invalid(key, err.Error())
			}
			r.capURL = next
		case "body":
			if !bodySet {
				if len(r.body) == 0 {
					return invalid(key, fmt.Sprintf("capture %d sent no request body", c.ID))
				}
				parsed, err := decodeJSON(r.body)
				if err != nil {
					return invalid(key, "the request body is not JSON: "+err.Error())
				}
				body, bodySet = parsed, true
			}
			parsed, err := decodeJSON(value)
			if err != nil {
				return invalid(key, "the value is not JSON: "+err.Error())
			}
			next, err := setJSONPath(body, strings.Split(name, "."), parsed)
			if err != nil {
				return invalid(key, err.Error())
			}
			body = next
		default:
			return invalid(key, "only query.<name>, params.<name> and body.<path> may change; the method, host and path root never do")
		}
		r.set = append(r.set, key)
	}
	if bodySet {
		var out bytes.Buffer
		if err := encodeJSON(&out, body); err != nil {
			return &toolError{Code: CodeForwardInvalid, Message: "set: " + err.Error()}
		}
		r.body = out.Bytes()
	}
	return nil
}

// setText is a set value as the text a URL carries.
func setText(value json.RawMessage) (string, bool) {
	var v any
	if err := json.Unmarshal(value, &v); err != nil {
		return "", false
	}
	switch t := v.(type) {
	case string:
		return t, true
	case float64, bool:
		return strings.TrimSpace(string(value)), true
	}
	return "", false
}

// setQuery sets one query parameter in a raw URL and keeps every other
// byte: the first pair of that name takes the value, later ones go, and
// a name not there is appended.
func setQuery(rawURL string, name string, value string) string {
	end := len(rawURL)
	if hash := strings.IndexByte(rawURL, '#'); hash >= 0 {
		end = hash
	}
	head, query := rawURL[:end], ""
	if q := strings.IndexByte(rawURL[:end], '?'); q >= 0 {
		head, query = rawURL[:q], rawURL[q+1:end]
	}
	pair := encodeQueryValue(name) + "=" + encodeQueryValue(value)
	var parts []string
	done := false
	if query != "" {
		for _, part := range strings.Split(query, "&") {
			key, _, _ := strings.Cut(part, "=")
			if k, err := url.QueryUnescape(key); err == nil && k == name {
				if !done {
					parts = append(parts, pair)
					done = true
				}
				continue
			}
			parts = append(parts, part)
		}
	}
	if !done {
		parts = append(parts, pair)
	}
	return head + "?" + strings.Join(parts, "&") + rawURL[end:]
}

// setPathParam sets a path parameter of a raw URL. The descriptor's point
// templates say which segment holds it; every other byte stays.
func setPathParam(rawURL string, desc *mcpDescriptor, name string, value string) (string, error) {
	start, end := pathSpan(rawURL)
	path := rawURL[start:end]
	at, to := -1, -1
	for _, entityName := range sortedKeysOf(desc.Entities) {
		entity := desc.Entities[entityName]
		for _, opName := range sortedKeysOf(entity.Ops) {
			for _, point := range entity.Ops[opName].Points {
				re, group := templatePattern(point.Path, name)
				if re == nil {
					continue
				}
				m := re.FindStringSubmatchIndex(path)
				if m == nil {
					continue
				}
				if at >= 0 && (m[2*group] != at || m[2*group+1] != to) {
					return "", fmt.Errorf("the path %s matches more than one point, which place %q differently", path, name)
				}
				at, to = m[2*group], m[2*group+1]
			}
		}
	}
	if at < 0 {
		return "", fmt.Errorf("no point of the descriptor places a path parameter %q in %s", name, path)
	}
	text, err := pathText(name, value)
	return rawURL[:start+at] + text + rawURL[start+to:], err
}

// pathSpan is where the path of a raw absolute URL starts and ends.
func pathSpan(rawURL string) (int, int) {
	start := 0
	if i := strings.Index(rawURL, "://"); i >= 0 {
		start = len(rawURL)
		if j := strings.IndexAny(rawURL[i+3:], "/?#"); j >= 0 {
			start = i + 3 + j
		}
	}
	end := len(rawURL)
	if j := strings.IndexAny(rawURL[start:], "?#"); j >= 0 {
		end = start + j
	}
	return start, end
}

// templatePattern matches a path that ends in the point's template, and
// numbers the group that holds the named parameter.
func templatePattern(template string, name string) (*regexp.Regexp, int) {
	if !strings.HasPrefix(template, "/") {
		template = "/" + template
	}
	var b strings.Builder
	b.WriteString(`^.*?`)
	group, found, last := 0, 0, 0
	for _, m := range pathParamRe.FindAllStringSubmatchIndex(template, -1) {
		b.WriteString(regexp.QuoteMeta(template[last:m[0]]))
		b.WriteString(`([^/]+)`)
		group++
		if template[m[2]:m[3]] == name {
			found = group
		}
		last = m[1]
	}
	if found == 0 {
		return nil, 0
	}
	b.WriteString(regexp.QuoteMeta(template[last:]))
	b.WriteString(`$`)
	return regexp.MustCompile(b.String()), found
}

// jsonObject keeps an object's keys in the order the body had them, so a
// replay's body set changes the one field and leaves the order alone.
type jsonObject struct {
	keys []string
	vals map[string]any
}

func decodeJSON(text []byte) (any, error) {
	dec := json.NewDecoder(bytes.NewReader(text))
	dec.UseNumber()
	v, err := decodeJSONValue(dec)
	if err != nil {
		return nil, err
	}
	if _, err := dec.Token(); err != io.EOF {
		return nil, errors.New("more than one JSON value")
	}
	return v, nil
}

func decodeJSONValue(dec *json.Decoder) (any, error) {
	tok, err := dec.Token()
	if err != nil {
		return nil, err
	}
	delim, ok := tok.(json.Delim)
	if !ok {
		return tok, nil
	}
	if delim == '[' {
		items := []any{}
		for dec.More() {
			item, err := decodeJSONValue(dec)
			if err != nil {
				return nil, err
			}
			items = append(items, item)
		}
		_, err := dec.Token()
		return items, err
	}
	obj := &jsonObject{vals: map[string]any{}}
	for dec.More() {
		keyTok, err := dec.Token()
		if err != nil {
			return nil, err
		}
		key, _ := keyTok.(string)
		v, err := decodeJSONValue(dec)
		if err != nil {
			return nil, err
		}
		if _, dup := obj.vals[key]; !dup {
			obj.keys = append(obj.keys, key)
		}
		obj.vals[key] = v
	}
	_, err = dec.Token()
	return obj, err
}

func encodeJSON(out *bytes.Buffer, v any) error {
	switch t := v.(type) {
	case *jsonObject:
		out.WriteByte('{')
		for i, key := range t.keys {
			if i > 0 {
				out.WriteByte(',')
			}
			if err := encodeJSON(out, key); err != nil {
				return err
			}
			out.WriteByte(':')
			if err := encodeJSON(out, t.vals[key]); err != nil {
				return err
			}
		}
		out.WriteByte('}')
	case []any:
		out.WriteByte('[')
		for i, item := range t {
			if i > 0 {
				out.WriteByte(',')
			}
			if err := encodeJSON(out, item); err != nil {
				return err
			}
		}
		out.WriteByte(']')
	default:
		scalar, err := jsjson.Marshal(t)
		if err != nil {
			return err
		}
		out.Write(scalar)
	}
	return nil
}

// setJSONPath sets the value at a dotted path, making the objects a
// missing path needs; an array is indexed by number.
func setJSONPath(node any, path []string, value any) (any, error) {
	if len(path) == 0 {
		return value, nil
	}
	switch t := node.(type) {
	case *jsonObject:
		child, has := t.vals[path[0]]
		if !has && len(path) > 1 {
			child = &jsonObject{vals: map[string]any{}}
		}
		next, err := setJSONPath(child, path[1:], value)
		if err != nil {
			return nil, err
		}
		if !has {
			t.keys = append(t.keys, path[0])
		}
		t.vals[path[0]] = next
		return t, nil
	case []any:
		i, err := strconv.Atoi(path[0])
		if err != nil || i < 0 || i >= len(t) {
			return nil, fmt.Errorf("%q is not an index of an array of %d", path[0], len(t))
		}
		next, err := setJSONPath(t[i], path[1:], value)
		if err != nil {
			return nil, err
		}
		t[i] = next
		return t, nil
	}
	return nil, fmt.Errorf("%q is a field of a value that is neither an object nor an array", path[0])
}
