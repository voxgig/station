package station

// An operation's way out, after the canonical's _transport, routed, direct
// and viaProxy in typescript/src/Station.ts: solo, or through the proxy's
// envelope (design §8.2, docs/design/station-attach.md).

import (
	"context"
	"errors"
	"io"
	"sync"
)

// A lost proxy is probed again first (station-attach.md §6), and an
// operation that must wait for the probe waits once.
func (st *Station) routed(rung string, live bool) Decision {
	link := st.link
	if nil == link {
		return Route(st.proxyMode, "off", rung, live)
	}
	link.poke()
	first := Route(st.proxyMode, link.linkState(false), rung, live)
	if "wait" != first.Then {
		return first
	}
	link.attached(AttachWait)
	return Route(st.proxyMode, link.linkState(true), rung, live)
}

func (st *Station) noProxyRequire(name string, opctx any) error {
	err := fail("station_no_proxy",
		"proxy: \"require\" is set and no proxy is attached"+st.causeOf())
	st.emitErr(name, opctx, err)
	return err
}

// §14: an R2 instance never falls back to the library's own chain.
func (st *Station) noProxyR2(name string, opctx any) error {
	err := fail("station_no_proxy",
		"instance \""+name+"\" resolves its secret through the proxy "+
			"(resolve: proxy), and no proxy is attached"+st.causeOf())
	st.emitErr(name, opctx, err)
	return err
}

func (st *Station) causeOf() string {
	if nil == st.link {
		return ""
	}
	if cause := st.link.currentCause(); "" != cause {
		return " (" + cause + ")"
	}
	return ""
}

func (st *Station) direct(entry *PluginEntry, inner TransportFunc, live bool,
	opctx any, fullurl string, senddef map[string]any) (any, error) {

	name := entry.Name
	if live && "R2" == entry.Rung {
		return nil, st.noProxyR2(name, opctx)
	}
	placeholder := PlaceholderFor(name)
	sendurl, senddef := st.filled(entry, fullurl, senddef)
	placed := false

	// Injection: at the last boundary, below every recording feature,
	// and never into mock transports (§3.3) - in test/mock modes the
	// placeholder rides through untouched, so real credentials never
	// enter in-memory mock stores. Copy-on-inject: the object graph
	// reachable from ctx/spec/ctrl keeps what the SDK put there (§5.3).
	if live && "R1" == entry.Rung && st.carries(placeholder, sendurl, senddef) {
		value, err := st.credentialOf(entry)
		if nil != err {
			st.emitErr(name, opctx, err)
			return nil, err
		}

		sent, headers := Substitute(sendurl, asMap(senddef["headers"]), placeholder, value)
		senddef = cloneFetchdef(senddef)
		senddef["headers"] = headers
		placed = sent != sendurl
		sendurl = sent
		if defurl, is := senddef["url"].(string); is {
			sentdef, _ := Substitute(defurl, nil, placeholder, value)
			senddef["url"] = sentdef
			placed = placed || sentdef != defurl
		}
	}

	corr := st.corrOf(opctx)
	started := nowMs()

	res, err := inner(opctx, sendurl, senddef)
	if nil != err {
		st.emitHTTP(name, corr, fullurl, senddef, 0, started, 0, nowMs())
		st.emitErr(name, opctx, err)
		return res, st.scrubbed(err, placed)
	}
	return st.responded(name, opctx, corr, fullurl, senddef, res, started), nil
}

// Without a Content-Length a body the SDK reads as it goes is counted as it
// is read, and the event waits for its end, the operation's next request or
// end, or Close().
func (st *Station) responded(name string, opctx any, corr string, fullurl string,
	senddef map[string]any, res any, started int64) any {

	at := nowMs()
	answer, is := res.(map[string]any)
	if !is {
		st.emitHTTP(name, corr, fullurl, senddef, 0, started, 0, at)
		return res
	}
	status := toInt(answer["status"])
	if declared, has := asMap(answer["headers"])["content-length"]; has {
		st.emitHTTP(name, corr, fullurl, senddef, status, started, int64(toInt(declared)), at)
		return res
	}
	reader, streamed := answer["body"].(io.Reader)
	if !streamed {
		// A string body is the text the SDK's fetcher has read in full.
		text, read := answer["body"].(string)
		var bytes int64
		if read {
			bytes = int64(len(text))
		}
		st.emitHTTP(name, corr, fullurl, senddef, status, started, bytes, at)
		return res
	}

	counted := &countedBody{inner: reader, st: st}
	counted.send = func(bytes int64) {
		st.emitHTTP(name, corr, fullurl, senddef, status, started, bytes, at)
	}
	st.mu.Lock()
	st.waiting = append(st.waiting, counted)
	if nil != opctx {
		if state := st.opLocked(opctx); nil != state {
			state.pending = append(state.pending, counted)
		}
	}
	st.mu.Unlock()

	out := make(map[string]any, len(answer))
	for k, v := range answer {
		out[k] = v
	}
	out["body"] = counted
	return out
}

// The envelope (design §8.2, station-attach.md §4). A gap the wire cannot
// carry goes direct with a warning, or refuses where that would leak.
func (st *Station) viaProxy(entry *PluginEntry, inner TransportFunc, streams func(any) bool,
	opctx any, fullurl string, senddef map[string]any) (any, error) {

	link := st.link
	name := entry.Name
	rung := entry.Rung
	r2 := "R2" == rung
	fullurl, senddef = st.filled(entry, fullurl, senddef)

	sideways := func(why string) (any, error) {
		if "" != Aside(st.proxyMode, rung).Raise {
			err := fail("station_no_proxy", why)
			st.emitErr(name, opctx, err)
			return nil, err
		}
		st.warnOnce(name, why+"; it goes directly instead")
		return st.direct(entry, inner, true, opctx, fullurl, senddef)
	}

	session := link.session(name, AttachWait)
	if nil == session {
		return sideways("instance \"" + name + "\" is not registered with the proxy" + st.causeOf())
	}

	value := ""
	if "R1" == rung && st.carries(PlaceholderFor(name), fullurl, senddef) {
		got, err := st.credentialOf(entry)
		if nil != err {
			st.emitErr(name, opctx, err)
			return nil, err
		}
		value = got
	}
	body := senddef["body"]
	signal, _ := senddef["signal"].(context.Context)
	streaming := nil != streams && streams(opctx)

	corr := st.corrOf(opctx)
	started := nowMs()

	// A grant comes only with a registration, so an approval given since
	// the last one shows up only on the next.
	if r2 && nil == session.binding.grant {
		if fresh := link.renew(name); nil != fresh {
			session = fresh
		}
	}

	for attempt := 0; ; attempt++ {
		if r2 && link.ageing(session) {
			if fresh := link.renew(name); nil != fresh {
				session = fresh
			}
		}

		// What a forward can carry is the binding's to say, and a renewal may change it.
		carries := session.binding.carries
		put := Placed(rung, fullurl, asMap(senddef["headers"]), PlaceholderFor(name), value, carries)
		if "" != put.Gap {
			why := "would capture it"
			if r2 {
				why = "cannot place it"
			}
			return sideways("the credential of \"" + name + "\" goes in the URL, where the proxy " +
				why + " (station-attach.md §7)")
		}
		env := EnvelopeOf(fullurl, asString(senddef["method"]), put.Headers, body, carries)
		if nil == env {
			what := "not text"
			if Carried(carries, "body") {
				what = "neither text nor bytes"
			}
			return sideways("the request body of \"" + name + "\" is " + what +
				", which the proxy cannot carry (station-attach.md §7)")
		}
		secret := 0 < len(put.Redact) || nil != put.Credential

		if r2 && nil == session.binding.grant {
			approve := ""
			if "pending" == session.binding.state {
				approve = "; approve it with `voxgig-station approve " + name + "`"
			}
			err := fail("station_no_proxy", "the proxy holds no grant for \""+name+
				"\": it reports state \""+session.binding.state+"\" and resolve \""+
				session.binding.resolve+"\""+approve)
			st.emitErr(name, opctx, err)
			return nil, err
		}

		var grant *string
		if r2 {
			grant = session.binding.grant
		}
		out := link.forward(session, corr, env, grant, put.Redact, put.Credential, signal, streaming)

		switch out.kind {
		case "response":
			return st.responded(name, opctx, corr, fullurl, senddef, out.response, started), nil
		// Cancelled as a direct send would be, and the link stays as it is.
		case "aborted":
			st.emitHTTP(name, corr, fullurl, senddef, 0, started, 0, nowMs())
			st.emitErr(name, opctx, out.err)
			return nil, out.err
		// The upstream answered, and its body was cut short, as a direct read may be.
		case "failed":
			st.emitHTTP(name, corr, fullurl, senddef, 0, started, 0, nowMs())
			st.emitErr(name, opctx, out.err)
			return nil, st.scrubbed(out.err, secret)
		}

		next := After(st.proxyMode, rung, attempt, out.outcome())
		if "renew" == next.Then {
			if fresh := link.renew(name); nil != fresh {
				session = fresh
				continue
			}
			next = After(st.proxyMode, rung, attempt+1, out.outcome())
		}
		if next.Detach {
			if "lost" == out.kind {
				link.lose("lost: " + out.message)
			} else {
				link.lose("refused: " + out.refused)
			}
		}
		if "direct" == next.Then {
			return st.direct(entry, inner, true, opctx, fullurl, senddef)
		}

		if "lost" == out.kind {
			st.emitHTTP(name, corr, fullurl, senddef, 0, started, 0, nowMs())
			if "" != next.Raise {
				err := fail("station_no_proxy",
					"the proxy was lost during the operation ("+out.message+")")
				st.emitErr(name, opctx, err)
				return nil, err
			}
			err := errors.New("proxy lost during the operation: " + out.message)
			st.emitErr(name, opctx, err)
			return nil, st.scrubbed(err, secret)
		}

		message := st.Redact(out.message)
		if "" == next.Raise {
			st.emitHTTP(name, corr, fullurl, senddef, 0, started, 0, nowMs())
			err := errors.New(message)
			st.emitErr(name, opctx, err)
			return nil, err
		}
		text := message
		if next.Detach {
			text = "the proxy refused the operation (" + out.refused + ": " + message + ")"
		} else if next.Raise != out.refused {
			text = "the proxy refused a request this library built: " + message
		}
		err := fail(next.Raise, text)
		st.emitErr(name, opctx, err)
		return nil, err
	}
}

func (st *Station) warnOnce(name string, warn string) {
	key := name + "\u0000" + warn
	st.mu.Lock()
	seen := st.warned[key]
	st.warned[key] = true
	st.mu.Unlock()
	if !seen {
		st.emit(Event{T: nowMs(), Kind: "station", Plugin: name, API: RefApi(name),
			Meta: map[string]any{"warn": warn}})
	}
}

// The events of responses an operation has not read to the end.
func (st *Station) settle(opctx any) {
	if nil == opctx {
		return
	}
	st.mu.Lock()
	var pending []*countedBody
	if state := st.opLocked(opctx); nil != state {
		pending = state.pending
		state.pending = nil
	}
	st.mu.Unlock()
	for _, body := range pending {
		body.finish()
	}
}

// The body as the SDK reads it, counted; its event goes at the end, an
// error, Close, or whichever settles it first. Nothing is read ahead.
type countedBody struct {
	inner io.Reader
	st    *Station
	send  func(int64)
	mu    sync.Mutex
	bytes int64
	done  bool
}

func (body *countedBody) Read(p []byte) (int, error) {
	n, err := body.inner.Read(p)
	body.mu.Lock()
	body.bytes += int64(n)
	body.mu.Unlock()
	if nil != err {
		body.finish()
	}
	return n, err
}

func (body *countedBody) Close() error {
	body.finish()
	if closer, is := body.inner.(io.Closer); is {
		return closer.Close()
	}
	return nil
}

func (body *countedBody) finish() {
	body.mu.Lock()
	if body.done {
		body.mu.Unlock()
		return
	}
	body.done = true
	bytes := body.bytes
	body.mu.Unlock()

	st := body.st
	st.mu.Lock()
	for i, one := range st.waiting {
		if one == body {
			st.waiting = append(st.waiting[:i], st.waiting[i+1:]...)
			break
		}
	}
	st.mu.Unlock()
	body.send(bytes)
}
