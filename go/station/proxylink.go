package station

// The link to the local proxy, a port of the canonical's ProxyLink in
// typescript/src/attach.ts. One mutex stands in for the canonical's single
// thread, and a warning waits for the mutex to be released: the event it
// emits comes back to queueEvent through the buffer's tap.

import (
	"bytes"
	"context"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"math"
	"net"
	"net/http"
	"net/url"
	"os"
	"sort"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"
)

var errTimedOut = errors.New("timed out")

type proxyBinding struct {
	state           string
	resolve         string
	ttlSeconds      float64
	grantTTLSeconds float64
	grant           *string
	carries         any
	// What the long-poll holds from; an approval or a revocation moves it.
	version   float64
	versioned bool
}

func bindingOf(raw any) proxyBinding {
	fields := asMap(raw)
	binding := proxyBinding{resolve: "library", carries: fields["carries"]}
	binding.state, _ = fields["state"].(string)
	if resolve, is := fields["resolve"].(string); is {
		binding.resolve = resolve
	}
	binding.ttlSeconds, _ = fields["ttlSeconds"].(float64)
	binding.grantTTLSeconds, _ = fields["grantTtlSeconds"].(float64)
	if grant, is := fields["grant"].(string); is {
		binding.grant = &grant
	}
	binding.version, binding.versioned = fields["version"].(float64)
	return binding
}

// A create() clone runs under its own ref; instance is the declared one the
// proxy's config names (§6.1).
type proxySession struct {
	id       string
	ref      string
	instance string
	binding  proxyBinding
	at       time.Time
	seq      uint64
	poll     *policyPoll
}

type policyPoll struct {
	cancel context.CancelFunc
}

func (s *proxySession) unfollow() {
	if nil != s.poll {
		s.poll.cancel()
		s.poll = nil
	}
}

type knownInstance struct {
	descriptor map[string]any
	instance   string
}

type pending[T any] struct {
	done chan struct{}
	val  T
}

func newPending[T any]() *pending[T] {
	return &pending[T]{done: make(chan struct{})}
}

func (p *pending[T]) settle(val T) {
	p.val = val
	close(p.done)
}

func (p *pending[T]) wait() T {
	<-p.done
	return p.val
}

func (p *pending[T]) within(wait time.Duration, otherwise T) T {
	timer := time.NewTimer(wait)
	defer timer.Stop()
	select {
	case <-p.done:
		return p.val
	case <-timer.C:
		return otherwise
	}
}

// What a forward came to, by kind: "response", "refused", "lost", "aborted"
// by the caller's own context, or "failed" reading a relayed body.
type forwardOutcome struct {
	kind      string
	response  map[string]any
	status    int
	refused   string
	message   string
	delivered bool
	err       error
}

func (out forwardOutcome) outcome() Outcome {
	if "lost" == out.kind {
		return Outcome{Lost: true, Delivered: out.delivered}
	}
	return Outcome{Refused: out.refused}
}

type proxyLink struct {
	mu sync.Mutex

	state        string
	cause        string
	url          string
	base         *url.URL
	token        string
	probing      *pending[bool]
	everAttached bool
	nextProbe    time.Time
	backoff      int

	known       map[string]knownInstance
	sessions    map[string]*proxySession
	registering map[string]*pending[*proxySession]
	seq         uint64

	queue      []string
	queueRef   []string
	drops      int
	flushing   *pending[struct{}]
	closing    bool
	flushTimer *time.Timer
	beatStop   chan struct{}
	beatEvery  time.Duration

	mode   string
	warn   func(string)
	warns  []string
	app    string
	client *http.Client
}

func newProxyLink(proxy string, warn func(string), app string) *proxyLink {
	link := &proxyLink{
		state:       "probing",
		backoff:     BackoffMin,
		known:       map[string]knownInstance{},
		sessions:    map[string]*proxySession{},
		registering: map[string]*pending[*proxySession]{},
		mode:        "auto",
		warn:        warn,
		app:         app,
		client:      linkClient(),
	}
	if "require" == proxy {
		link.mode = "require"
	}

	link.mu.Lock()
	defer link.unlock()
	token, has := readToken()
	link.token = token
	open := Opening(proxy, os.Getenv("VOXGIG_STATION_URL"), has)
	if "off" != open.Link {
		link.url = open.URL
	}
	link.base = httpBase(link.url)
	switch open.Link {
	case "off":
		link.state = "closed"
	case "solo":
		link.soloLocked(open.Cause)
	default:
		link.probeLocked()
	}
	return link
}

func (link *proxyLink) unlock() {
	warns := link.warns
	link.warns = nil
	link.mu.Unlock()
	for _, cause := range warns {
		link.warn(cause)
	}
}

// The state Route reads; a probe that outlived its wait counts as failed once
// settled.
func (link *proxyLink) linkState(settled bool) string {
	link.mu.Lock()
	defer link.unlock()
	if "closed" == link.state || (settled && "probing" == link.state) {
		return "solo"
	}
	return link.state
}

func (link *proxyLink) isAttached() bool {
	link.mu.Lock()
	defer link.unlock()
	return "attached" == link.state
}

func (link *proxyLink) currentCause() string {
	link.mu.Lock()
	defer link.unlock()
	return link.cause
}

// Attached within the wait? A probe that already failed answers at once.
func (link *proxyLink) attached(wait int) bool {
	link.mu.Lock()
	link.maybeReprobeLocked()
	if "attached" == link.state {
		link.unlock()
		return true
	}
	probing := link.probing
	link.unlock()
	if nil == probing {
		return false
	}
	return probing.within(millis(wait), false)
}

func (link *proxyLink) bind(ref string, descriptor map[string]any, instance string) {
	link.mu.Lock()
	defer link.unlock()
	link.known[ref] = knownInstance{descriptor: descriptor, instance: instance}
	if "attached" == link.state {
		link.sessionStartLocked(ref)
	}
}

// A lost proxy is probed again, with backoff, without making anyone wait.
func (link *proxyLink) poke() {
	link.mu.Lock()
	defer link.unlock()
	link.maybeReprobeLocked()
}

func (link *proxyLink) session(ref string, wait int) *proxySession {
	link.mu.Lock()
	if have, has := link.sessions[ref]; has {
		link.unlock()
		return have
	}
	registering := link.sessionStartLocked(ref)
	link.unlock()
	return registering.within(millis(wait), nil)
}

func (link *proxyLink) sessionStartLocked(ref string) *pending[*proxySession] {
	if registering, has := link.registering[ref]; has {
		return registering
	}
	registering := newPending[*proxySession]()
	link.registering[ref] = registering
	go func() {
		s := link.register(ref, registering)
		link.mu.Lock()
		link.settledLocked(ref, registering)
		link.unlock()
		registering.settle(s)
	}()
	return registering
}

func (link *proxyLink) settledLocked(ref string, registering *pending[*proxySession]) {
	if link.registering[ref] == registering {
		delete(link.registering, ref)
	}
}

// A fresh session and grant (§3.4: a grant renews only by re-registering).
func (link *proxyLink) renew(ref string) *proxySession {
	link.mu.Lock()
	old := link.sessions[ref]
	delete(link.sessions, ref)
	if nil != old {
		old.unfollow()
	}
	link.unlock()
	if nil != old {
		go link.end(old.id)
	}
	return link.session(ref, AttachWait)
}

func (link *proxyLink) ageing(s *proxySession) bool {
	ttl := s.binding.grantTTLSeconds
	return 0 < ttl && time.Since(s.at) > time.Duration(ttl*float64(time.Second)*2/3)
}

// Lost after attaching (§14): solo now, and probe again with backoff.
func (link *proxyLink) lose(cause string) {
	link.mu.Lock()
	defer link.unlock()
	link.loseLocked(cause)
}

func (link *proxyLink) loseLocked(cause string) {
	if "attached" != link.state {
		return
	}
	for _, s := range link.sessions {
		s.unfollow()
	}
	link.sessions = map[string]*proxySession{}
	link.registering = map[string]*pending[*proxySession]{}
	link.soloLocked(cause)
}

func (link *proxyLink) queueEvent(ev Event, ref string) {
	link.mu.Lock()
	defer link.unlock()
	if "closed" == link.state {
		return
	}
	if "solo" == link.state && !Reprobes(link.mode, link.everAttached) {
		return
	}
	line, ok := jsonText(ev)
	if !ok {
		return
	}
	link.queue = append(link.queue, line)
	link.queueRef = append(link.queueRef, ref)
	for len(link.queue) > QueueMax {
		link.queue = link.queue[1:]
		link.queueRef = link.queueRef[1:]
		link.drops++
	}
	link.scheduleFlushLocked()
}

func (link *proxyLink) status() *ProxyStatus {
	link.mu.Lock()
	defer link.unlock()
	sessions := make([]ProxySessionStatus, 0, len(link.sessions))
	for _, s := range link.sessions {
		sessions = append(sessions, ProxySessionStatus{
			Instance: s.ref, State: s.binding.state, Resolve: s.binding.resolve,
		})
	}
	sort.Slice(sessions, func(i, j int) bool { return sessions[i].Instance < sessions[j].Instance })
	return &ProxyStatus{
		URL: link.url, State: link.state, Cause: link.cause, Sessions: sessions,
		Events: ProxyEventStatus{Queued: len(link.queue), Dropped: link.drops},
	}
}

func (link *proxyLink) close() {
	link.mu.Lock()
	if "closed" == link.state {
		link.unlock()
		return
	}
	was := link.state
	link.closing = true
	link.stopTimersLocked()
	for _, s := range link.sessions {
		s.unfollow()
	}
	link.unlock()

	if "attached" == was {
		done := make(chan struct{})
		go func() {
			link.flush()
			link.mu.Lock()
			registering := make([]*pending[*proxySession], 0, len(link.registering))
			for _, r := range link.registering {
				registering = append(registering, r)
			}
			link.unlock()
			link.eachSession(link.end)
			// A registration still in flight ends its own session.
			for _, r := range registering {
				r.wait()
			}
			close(done)
		}()
		timer := time.NewTimer(millis(CloseWait))
		select {
		case <-done:
		case <-timer.C:
		}
		timer.Stop()
	}

	link.mu.Lock()
	link.state = "closed"
	link.sessions = map[string]*proxySession{}
	link.unlock()
	link.client.CloseIdleConnections()
}

func (link *proxyLink) forward(s *proxySession, corr string, env *Envelope, grant *string,
	redact []string, credential *string, signal context.Context, streams bool) forwardOutcome {

	if nil == signal {
		signal = context.Background()
	}
	ctx, cancel := context.WithCancelCause(signal)
	deadline := time.AfterFunc(millis(ForwardTimeout), func() { cancel(errTimedOut) })
	settled := func() {
		deadline.Stop()
		cancel(nil)
	}
	lost := func(err error) forwardOutcome {
		settled()
		if nil != signal.Err() {
			return forwardOutcome{kind: "aborted", err: context.Cause(signal)}
		}
		err = failure(ctx, err)
		return forwardOutcome{kind: "lost", delivered: !undelivered(err), message: describe(err)}
	}

	body, ok := jsonText(env)
	if !ok {
		settled()
		return forwardOutcome{kind: "failed", err: errors.New("the envelope is not JSON")}
	}
	headers := ForwardHeaders(s.id, s.instance, corr, grant, redact, credential)
	res, err := link.send(ctx, "POST", "/v1/forward", headers, []byte(body))
	if nil != err {
		return lost(err)
	}

	raw := rawPairs(res.Header)
	if _, relayed := rawHeader(raw, "station-status"); !relayed {
		text, err := io.ReadAll(res.Body)
		res.Body.Close()
		if nil != err {
			return lost(err)
		}
		settled()
		answer := AnswerOf(raw, text)
		if "lost" == answer.Kind {
			return forwardOutcome{kind: "lost", delivered: true,
				message: "proxy answered " + strconv.Itoa(res.StatusCode) + " without an upstream status"}
		}
		return forwardOutcome{kind: "refused", refused: answer.Code, message: answer.Message}
	}

	// A relayed body may outlast the deadline; the caller's context still holds.
	deadline.Stop()
	answer := AnswerOf(raw, nil)
	if "refused" == answer.Kind {
		res.Body.Close()
		settled()
		return forwardOutcome{kind: "refused", refused: answer.Code, message: answer.Message}
	}
	upheaders := headerMap(answer.Headers)
	streamed := streams && answer.Status < 400
	if answer.Empty {
		res.Body.Close()
		settled()
		if streamed {
			return forwardOutcome{kind: "response", status: answer.Status,
				response: unread(answer.Status, upheaders, http.NoBody)}
		}
		return forwardOutcome{kind: "response", status: answer.Status,
			response: fetched(answer.Status, upheaders, nil)}
	}
	if streamed {
		return forwardOutcome{kind: "response", status: answer.Status, response: unread(answer.Status,
			upheaders, &relayedBody{ReadCloser: res.Body, cancel: func() { cancel(nil) }})}
	}
	text, err := io.ReadAll(res.Body)
	res.Body.Close()
	settled()
	if nil != err {
		if nil != signal.Err() {
			return forwardOutcome{kind: "aborted", err: context.Cause(signal)}
		}
		return forwardOutcome{kind: "failed", err: err}
	}
	return forwardOutcome{kind: "response", status: answer.Status,
		response: fetched(answer.Status, upheaders, text)}
}

func (link *proxyLink) soloLocked(cause string) {
	link.state = "solo"
	link.cause = cause
	link.stopTimersLocked()
	if Reprobes(link.mode, link.everAttached) {
		link.nextProbe = time.Now().Add(millis(link.backoff))
		link.backoff = NextBackoff(link.backoff)
	}
	link.warns = append(link.warns, cause)
}

func (link *proxyLink) maybeReprobeLocked() {
	if "solo" != link.state || nil == link.base {
		return
	}
	if !Reprobes(link.mode, link.everAttached) || time.Now().Before(link.nextProbe) {
		return
	}
	// A proxy started since the last probe may have written the token, or a new one.
	token, has := readToken()
	link.token = token
	if !has {
		link.failedLocked("not found")
		return
	}
	link.state = "probing"
	link.probeLocked()
}

func (link *proxyLink) probeLocked() {
	probing := newPending[bool]()
	link.probing = probing
	token := link.token
	go func() {
		probing.settle(link.probeOnce(token))
	}()
}

func (link *proxyLink) probeOnce(token string) bool {
	random := make([]byte, 32)
	_, _ = rand.Read(random)
	nonce := hex.EncodeToString(random)
	ask := ProbeRequest(token, nonce)
	status, header, body, err := link.call(ask.Method, ask.Path, ask.Headers, nil, ProbeTimeout)

	link.mu.Lock()
	defer link.unlock()
	if nil != err {
		none := Verdict(token, nonce, nil)
		if undelivered(err) {
			return link.failedLocked(none.Cause)
		}
		return link.failedLocked(none.Cause + ": " + describe(err))
	}
	answer := Verdict(token, nonce, &Health{
		Status: status, Proof: header.Get("station-proof"), Body: string(body),
	})
	if "solo" == answer.Link {
		return link.failedLocked(answer.Cause)
	}
	if "closed" == link.state || link.closing {
		return false
	}

	link.state = "attached"
	link.cause = ""
	link.everAttached = true
	link.backoff = BackoffMin
	refs := make([]string, 0, len(link.known))
	for ref := range link.known {
		refs = append(refs, ref)
	}
	sort.Strings(refs)
	for _, ref := range refs {
		link.sessionStartLocked(ref)
	}
	link.startBeatLocked()
	link.scheduleFlushLocked()
	return true
}

func (link *proxyLink) failedLocked(cause string) bool {
	if "closed" != link.state {
		link.soloLocked(cause)
	}
	return false
}

func (link *proxyLink) register(ref string, registering *pending[*proxySession]) *proxySession {
	link.mu.Lock()
	if "attached" != link.state {
		probing := link.probing
		link.unlock()
		if nil == probing || !probing.wait() {
			return nil
		}
		link.mu.Lock()
	}
	known, has := link.known[ref]
	link.unlock()
	if !has {
		return nil
	}
	body, ok := jsonText(map[string]any{
		"descriptor": known.descriptor,
		"process":    map[string]any{"pid": os.Getpid(), "lang": "go", "app": link.app},
		"instance":   known.instance,
	})
	if !ok {
		return nil
	}
	status, _, text, err := link.call("POST", "/v1/register",
		map[string]string{"content-type": "application/json"}, []byte(body), CallTimeout)

	orphan, own := "", []string(nil)
	defer func() {
		if "" != orphan {
			if 0 < len(own) {
				link.post(orphan, own)
			}
			link.end(orphan)
		}
	}()
	link.mu.Lock()
	defer link.unlock()
	if nil != err {
		link.loseLocked("lost: " + describe(err))
		return nil
	}
	var parsed any
	_ = json.Unmarshal(text, &parsed)
	id, named := asMap(parsed)["session"].(string)
	if 200 != status || !named {
		code, _, coded := wireError(text)
		if !coded {
			code = "status " + strconv.Itoa(status)
		}
		link.loseLocked("register refused: " + code)
		return nil
	}
	if "attached" != link.state || link.closing {
		orphan = id
		if "attached" == link.state {
			own = link.takeOwnLocked(ref)
		}
		return nil
	}
	link.seq++
	s := &proxySession{
		id: id, ref: ref, instance: known.instance,
		binding: bindingOf(asMap(parsed)["binding"]), at: time.Now(), seq: link.seq,
	}
	link.sessions[ref] = s
	// Settled with the session it publishes, so a renewal from here on registers afresh.
	link.settledLocked(ref, registering)
	link.startBeatLocked()
	link.scheduleFlushLocked()
	link.followLocked(s)
	return s
}

// Held open while the session lives: a version that moves registers the
// instance again, and a poll that fails waits for the next heartbeat.
func (link *proxyLink) followLocked(s *proxySession) {
	if link.closing || "attached" != link.state || nil != s.poll || !s.binding.versioned ||
		s != link.sessions[s.ref] {
		return
	}
	ctx, cancel := context.WithCancel(context.Background())
	poll := &policyPoll{cancel: cancel}
	s.poll = poll
	version := s.binding.version
	path := "/v1/policy/" + url.PathEscape(s.instance) + "?version=" + numberText(version)
	go func() {
		status, _, text, err := link.callWithin(ctx, "GET", path, nil, nil, PollTimeout)
		cancel()
		link.mu.Lock()
		defer link.unlock()
		if poll == s.poll {
			s.poll = nil
		}
		var parsed any
		_ = json.Unmarshal(text, &parsed)
		answered, is := asMap(parsed)["version"].(float64)
		if nil != err || 200 != status || !is || link.closing || s != link.sessions[s.ref] {
			return
		}
		if answered != version {
			go link.renew(s.ref)
			return
		}
		link.followLocked(s)
	}()
}

// The events that waited for this instance's session, which a close ends at once.
func (link *proxyLink) takeOwnLocked(ref string) []string {
	own := []string{}
	keep, keepRef := []string{}, []string{}
	for i, line := range link.queue {
		if ref == link.queueRef[i] {
			own = append(own, line)
		} else {
			keep = append(keep, line)
			keepRef = append(keepRef, link.queueRef[i])
		}
	}
	link.queue, link.queueRef = keep, keepRef
	return own
}

func (link *proxyLink) end(id string) {
	_, _, _, _ = link.call("DELETE", "/v1/session", map[string]string{"station-session": id}, nil, CloseWait)
}

func (link *proxyLink) scheduleFlushLocked() {
	if link.closing || nil != link.flushTimer || "attached" != link.state || 0 == len(link.queue) {
		return
	}
	var timer *time.Timer
	timer = time.AfterFunc(millis(FlushDelay), func() {
		link.mu.Lock()
		if link.flushTimer != timer {
			link.unlock()
			return
		}
		link.flushTimer = nil
		link.unlock()
		link.flush()
	})
	link.flushTimer = timer
}

// What was queued behind a batch in flight goes once that batch settles.
func (link *proxyLink) flush() {
	link.mu.Lock()
	for nil != link.flushing {
		flushing := link.flushing
		link.unlock()
		flushing.wait()
		link.mu.Lock()
	}
	flushing := newPending[struct{}]()
	link.flushing = flushing
	link.unlock()

	link.sendQueued()

	link.mu.Lock()
	link.flushing = nil
	link.unlock()
	flushing.settle(struct{}{})
}

func (link *proxyLink) sendQueued() {
	link.mu.Lock()
	if "attached" != link.state || 0 == len(link.sessions) {
		link.unlock()
		return
	}
	var first *proxySession
	for _, s := range link.sessions {
		if nil == first || s.seq < first.seq {
			first = s
		}
	}
	batches := map[string][]string{}
	order := []string{}
	keep, keepRef := []string{}, []string{}
	for i, line := range link.queue {
		ref := link.queueRef[i]
		s := first
		if "" != ref {
			if have, has := link.sessions[ref]; has {
				s = have
			} else if _, known := link.known[ref]; known {
				s = nil
			}
		}
		if nil == s {
			keep = append(keep, line)
			keepRef = append(keepRef, ref)
			continue
		}
		if _, has := batches[s.id]; !has {
			order = append(order, s.id)
		}
		batches[s.id] = append(batches[s.id], line)
	}
	link.queue, link.queueRef = keep, keepRef
	link.unlock()

	var wg sync.WaitGroup
	for _, id := range order {
		wg.Add(1)
		go func(id string, lines []string) {
			defer wg.Done()
			link.post(id, lines)
		}(id, batches[id])
	}
	wg.Wait()
}

func (link *proxyLink) post(id string, lines []string) {
	body := ""
	if 0 < len(lines) {
		body = strings.Join(lines, "\n") + "\n"
	}
	status, _, _, err := link.call("POST", "/v1/events", map[string]string{
		"station-session": id, "content-type": "application/x-ndjson",
	}, []byte(body), CallTimeout)

	link.mu.Lock()
	defer link.unlock()
	if nil != err {
		link.drops += len(lines)
		return
	}
	if 404 == status {
		for ref, s := range link.sessions {
			if s.id == id {
				s.unfollow()
				delete(link.sessions, ref)
				link.sessionStartLocked(ref)
			}
		}
	}
	if 200 != status {
		link.drops += len(lines)
	}
}

// Every third of the shortest session TTL, so none lapses while idle.
func (link *proxyLink) startBeatLocked() {
	if "attached" != link.state {
		return
	}
	every := 60000.0
	for _, s := range link.sessions {
		if ttl := s.binding.ttlSeconds; 0 < ttl {
			every = math.Min(every, ttl*1000/3)
		}
	}
	interval := time.Duration(math.Max(every, 1) * float64(time.Millisecond))
	if nil != link.beatStop {
		if interval >= link.beatEvery {
			return
		}
		close(link.beatStop)
	}
	link.beatEvery = interval
	stop := make(chan struct{})
	link.beatStop = stop
	go func() {
		ticker := time.NewTicker(interval)
		defer ticker.Stop()
		for {
			select {
			case <-stop:
				return
			case <-ticker.C:
				link.mu.Lock()
				for _, s := range link.sessions {
					link.followLocked(s)
				}
				link.unlock()
				link.flush()
				link.eachSession(func(id string) { link.post(id, nil) })
			}
		}
	}()
}

func (link *proxyLink) stopTimersLocked() {
	if nil != link.flushTimer {
		link.flushTimer.Stop()
		link.flushTimer = nil
	}
	if nil != link.beatStop {
		close(link.beatStop)
		link.beatStop = nil
	}
}

func (link *proxyLink) eachSession(fn func(id string)) {
	link.mu.Lock()
	ids := make([]string, 0, len(link.sessions))
	for _, s := range link.sessions {
		ids = append(ids, s.id)
	}
	link.unlock()
	var wg sync.WaitGroup
	for _, id := range ids {
		wg.Add(1)
		go func(id string) {
			defer wg.Done()
			fn(id)
		}(id)
	}
	wg.Wait()
}

// One call to the proxy, read whole within the timeout.
func (link *proxyLink) call(method string, path string, headers map[string]string,
	body []byte, timeout int) (int, http.Header, []byte, error) {

	return link.callWithin(context.Background(), method, path, headers, body, timeout)
}

func (link *proxyLink) callWithin(parent context.Context, method string, path string,
	headers map[string]string, body []byte, timeout int) (int, http.Header, []byte, error) {

	ctx, cancel := context.WithCancelCause(parent)
	deadline := time.AfterFunc(millis(timeout), func() { cancel(errTimedOut) })
	defer deadline.Stop()
	defer cancel(nil)
	res, err := link.send(ctx, method, path, headers, body)
	if nil != err {
		return 0, nil, nil, failure(ctx, err)
	}
	defer res.Body.Close()
	text, err := io.ReadAll(res.Body)
	if nil != err {
		return 0, nil, nil, failure(ctx, err)
	}
	return res.StatusCode, res.Header, text, nil
}

func (link *proxyLink) send(ctx context.Context, method string, path string,
	headers map[string]string, body []byte) (*http.Response, error) {

	link.mu.Lock()
	base, token := link.base, link.token
	link.unlock()
	if nil == base {
		return nil, errors.New("no proxy URL")
	}
	var reader io.Reader
	if nil != body {
		reader = bytes.NewReader(body)
	}
	target := base.Scheme + "://" + base.Host + strings.TrimRight(base.EscapedPath(), "/") + path
	req, err := http.NewRequestWithContext(ctx, method, target, reader)
	if nil != err {
		return nil, err
	}
	for name, value := range WireHeaders(token, path, headers) {
		req.Header.Set(name, value)
	}
	// As the canonical's request: no agent of its own.
	req.Header.Set("User-Agent", "")
	return link.client.Do(req)
}

// The proxy is reached directly, whatever the environment's proxy settings,
// and its redirects are its answers.
func linkClient() *http.Client {
	var transport *http.Transport
	if def, ok := http.DefaultTransport.(*http.Transport); ok {
		transport = def.Clone()
	} else {
		transport = &http.Transport{}
	}
	transport.Proxy = nil
	transport.DisableCompression = true
	return &http.Client{
		Transport: transport,
		CheckRedirect: func(*http.Request, []*http.Request) error {
			return http.ErrUseLastResponse
		},
	}
}

func failure(ctx context.Context, err error) error {
	if (errors.Is(err, context.Canceled) || errors.Is(err, context.DeadlineExceeded)) &&
		errors.Is(context.Cause(ctx), errTimedOut) {
		return errTimedOut
	}
	return err
}

// Refused before a byte left the process, so a direct send cannot repeat it.
func undelivered(err error) bool {
	var dns *net.DNSError
	return errors.As(err, &dns) ||
		errors.Is(err, syscall.ECONNREFUSED) || errors.Is(err, syscall.EHOSTUNREACH) ||
		errors.Is(err, syscall.ENETUNREACH) || errors.Is(err, syscall.EADDRNOTAVAIL)
}

var errnoNames = []struct {
	errno syscall.Errno
	name  string
}{
	{syscall.ECONNREFUSED, "ECONNREFUSED"},
	{syscall.ECONNRESET, "ECONNRESET"},
	{syscall.EHOSTUNREACH, "EHOSTUNREACH"},
	{syscall.ENETUNREACH, "ENETUNREACH"},
	{syscall.EADDRNOTAVAIL, "EADDRNOTAVAIL"},
	{syscall.EPIPE, "EPIPE"},
	{syscall.ETIMEDOUT, "ETIMEDOUT"},
}

// Node's code for a socket error where there is one, as the canonical gives.
func describe(err error) string {
	if errors.Is(err, errTimedOut) || errors.Is(err, context.DeadlineExceeded) {
		return "timed out"
	}
	if errors.Is(err, io.ErrUnexpectedEOF) {
		return "answer cut short"
	}
	if errors.Is(err, io.EOF) {
		return "ECONNRESET"
	}
	var dns *net.DNSError
	if errors.As(err, &dns) {
		return "ENOTFOUND"
	}
	for _, known := range errnoNames {
		if errors.Is(err, known.errno) {
			return known.name
		}
	}
	var uerr *url.Error
	if errors.As(err, &uerr) {
		return uerr.Err.Error()
	}
	return err.Error()
}

func jsonText(value any) (string, bool) {
	var out bytes.Buffer
	encoder := json.NewEncoder(&out)
	encoder.SetEscapeHTML(false)
	if nil != encoder.Encode(jsonNumbers(value)) {
		return "", false
	}
	return strings.TrimSuffix(out.String(), "\n"), true
}

// A number encoding/json writes as JSON.stringify does.
type jsonNumber float64

func (num jsonNumber) MarshalJSON() ([]byte, error) {
	return []byte(numberJSON(float64(num))), nil
}

// The value with each number in a map or a list a jsonNumber.
func jsonNumbers(value any) any {
	switch v := value.(type) {
	case map[string]any:
		out := make(map[string]any, len(v))
		for key, item := range v {
			out[key] = jsonNumbers(item)
		}
		return out
	case []any:
		out := make([]any, len(v))
		for i, item := range v {
			out[i] = jsonNumbers(item)
		}
		return out
	}
	if num, is := tonum(value); is {
		return jsonNumber(num)
	}
	if items, is := listItems(value); is {
		return jsonNumbers(items)
	}
	if entries, is := mapEntries(value); is {
		return jsonNumbers(entries)
	}
	return value
}

func rawPairs(header http.Header) []string {
	names := make([]string, 0, len(header))
	for name := range header {
		names = append(names, name)
	}
	sort.Strings(names)
	raw := []string{}
	for _, name := range names {
		for _, value := range header[name] {
			raw = append(raw, name, value)
		}
	}
	return raw
}

func headerMap(pairs [][2]string) map[string]any {
	out := map[string]any{}
	for _, pair := range pairs {
		if have, has := out[pair[0]].(string); has {
			out[pair[0]] = have + ", " + pair[1]
		} else {
			out[pair[0]] = pair[1]
		}
	}
	return out
}

// The answer as the SDK's own fetcher shapes one it read whole.
func fetched(status int, headers map[string]any, body []byte) map[string]any {
	var parsed any
	unreadable := false
	if 0 < len(bytes.TrimSpace(body)) {
		unreadable = nil != json.Unmarshal(body, &parsed)
	}
	return map[string]any{
		"status":     status,
		"statusText": http.StatusText(status),
		"headers":    headers,
		"json":       func() any { return parsed },
		"body":       string(body),
		"unreadable": unreadable,
	}
}

// A raw success as the SDK's own fetcher leaves one: unread, with no json.
func unread(status int, headers map[string]any, body io.Reader) map[string]any {
	return map[string]any{
		"status":     status,
		"statusText": http.StatusText(status),
		"headers":    headers,
		"body":       body,
	}
}

type relayedBody struct {
	io.ReadCloser
	cancel func()
}

func (body *relayedBody) Close() error {
	err := body.ReadCloser.Close()
	body.cancel()
	return err
}
