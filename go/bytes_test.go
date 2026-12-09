package station_test

import (
	"io"
	"reflect"
	"strings"
	"testing"
	"time"

	"github.com/voxgig/station/go/station"
)

// typescript/test/event.test.ts's 'http-event bytes', against the bodies a go
// SDK's fetcher returns: text it has read in full, or a reader it has not.

type chunks struct{ parts []string }

func (c *chunks) Read(p []byte) (int, error) {
	if 0 == len(c.parts) {
		return 0, io.EOF
	}
	n := copy(p, c.parts[0])
	c.parts[0] = c.parts[0][n:]
	if "" == c.parts[0] {
		c.parts = c.parts[1:]
	}
	return n, nil
}

func offStation(t *testing.T) *station.Station {
	t.Helper()
	st, err := station.New(&station.Options{NoConfig: true, Proxy: "off", Config: map[string]any{
		"station": 1,
		"profiles": map[string]any{"default": map[string]any{
			"secrets": map[string]any{"providers": []any{
				map[string]any{"kind": "memory", "values": map[string]string{"VAULT_APIKEY": "v"}},
			}},
		}},
	}})
	if nil != err {
		t.Fatalf("station: %v", err)
	}
	t.Cleanup(st.Close)
	return st
}

func sizes(st *station.Station) [][2]int64 {
	out := [][2]int64{}
	for _, ev := range filterEvents(st.Events(), "http") {
		out = append(out, [2]int64{int64(ev.HTTP.Status), ev.HTTP.Bytes})
	}
	return out
}

func answering(answer func(n int) map[string]any) station.TransportFunc {
	n := 0
	return func(any, string, map[string]any) (any, error) {
		n++
		return answer(n), nil
	}
}

// n x's then 10n y's, each part its own read.
func numbered(n int) map[string]any {
	return map[string]any{"status": 500 + n, "headers": map[string]any{},
		"body": &chunks{parts: []string{strings.Repeat("x", n), strings.Repeat("y", 10*n)}}}
}

func fetchBody(t *testing.T, h *harness, opctx any) io.Reader {
	t.Helper()
	res, err := h.client.fetcher(opctx, "https://h/x", map[string]any{"method": "GET"})
	if nil != err {
		t.Fatal(err)
	}
	body, is := res.(map[string]any)["body"].(io.Reader)
	if !is {
		t.Fatalf("body %T", res.(map[string]any)["body"])
	}
	return body
}

func readOnce(t *testing.T, body io.Reader) {
	t.Helper()
	if _, err := body.Read(make([]byte, 64)); nil != err {
		t.Fatal(err)
	}
}

func expectSizes(t *testing.T, st *station.Station, want [][2]int64, why string) {
	t.Helper()
	if got := sizes(st); !reflect.DeepEqual(want, got) {
		t.Fatalf("%s: sizes %v, want %v", why, got, want)
	}
}

func TestHTTPEventBytesOfABodyWithNoLengthAreCountedAsTheSDKReadsIt(t *testing.T) {
	st := offStation(t)
	h := bindOne(t, st, "vault", []string{"station"}, answering(func(int) map[string]any {
		return map[string]any{"status": 200, "headers": map[string]any{},
			"body": &chunks{parts: []string{`{"a":`, `"caf` + "é" + `"`, `}`}}}
	}), "")

	body := fetchBody(t, h, nil)
	expectSizes(t, st, [][2]int64{}, "not before the body ends")
	time.Sleep(200 * time.Millisecond)
	text, err := io.ReadAll(body)
	if nil != err || `{"a":"caf`+"é"+`"}` != string(text) {
		t.Fatalf("body %q %v", text, err)
	}
	expectSizes(t, st, [][2]int64{{200, 13}}, "twelve characters, one of them two bytes")
	if took := filterEvents(st.Events(), "http")[0].HTTP.DurationMs; 150 <= took {
		t.Fatalf("timed to the headers, not the body: %dms", took)
	}
}

func TestHTTPEventBytesOfADeclaredContentLengthAreReportedAtOnce(t *testing.T) {
	st := offStation(t)
	h := bindOne(t, st, "vault", []string{"station"}, answering(func(int) map[string]any {
		return map[string]any{"status": 201, "headers": map[string]any{"content-length": "7"},
			"body": &chunks{parts: []string{`{"a":1}`}}}
	}), "")

	fetchBody(t, h, nil)
	expectSizes(t, st, [][2]int64{{201, 7}}, "the body unread")
}

func TestHTTPEventBytesOfTextReadInFullAreItsLengthAndTheMocksAreNone(t *testing.T) {
	st := offStation(t)
	h := bindOne(t, st, "vault", []string{"station"}, answering(func(n int) map[string]any {
		if 1 == n {
			return map[string]any{"status": 200, "headers": map[string]any{}, "body": "café"}
		}
		return map[string]any{"status": 200, "body": []byte("not-used")}
	}), "")

	for range 2 {
		if _, err := h.client.fetcher(nil, "https://h/x", map[string]any{"method": "GET"}); nil != err {
			t.Fatal(err)
		}
	}
	expectSizes(t, st, [][2]int64{{200, 5}, {200, 0}}, "bytes, not characters; and the mock's body is no response's")
}

func TestHTTPEventBytesOfABodyLeftUnreadAreReportedAtTheNextRequestOrTheEnd(t *testing.T) {
	st := offStation(t)
	h := bindOne(t, st, "vault", []string{"station"}, answering(numbered), "")
	type opKey struct{ n int }
	opctx := &opKey{1}
	send := func() io.Reader {
		return fetchBody(t, h, opctx)
	}
	h.binding.PrePoint(opctx)

	send()
	expectSizes(t, st, [][2]int64{}, "unread")
	second := send()
	expectSizes(t, st, [][2]int64{{501, 0}}, "the next request ends the first")
	if _, err := io.ReadAll(second); nil != err {
		t.Fatal(err)
	}
	readOnce(t, send())
	expectSizes(t, st, [][2]int64{{501, 0}, {502, 22}}, "the second at its end")

	h.binding.PreDone(opctx, station.OpInfo{Entity: "note", Op: "load", Outcome: "ok"})
	expectSizes(t, st, [][2]int64{{501, 0}, {502, 22}, {503, 3}}, "what was read, nothing ahead of it")
	events := st.Events()
	if "http" != events[len(events)-2].Kind || "op" != events[len(events)-1].Kind {
		t.Fatalf("the response's event goes before its operation's: %+v", events[len(events)-2:])
	}
}

func TestHTTPEventBytesOfABodyClosedPartReadAreWhatWasRead(t *testing.T) {
	st := offStation(t)
	h := bindOne(t, st, "vault", []string{"station"}, answering(numbered), "")
	type opKey struct{ n int }
	opctx := &opKey{1}
	h.binding.PrePoint(opctx)

	body := fetchBody(t, h, opctx)
	readOnce(t, body)
	if err := body.(io.Closer).Close(); nil != err {
		t.Fatal(err)
	}
	expectSizes(t, st, [][2]int64{{501, 1}}, "at the close")
	h.binding.PreDone(opctx, station.OpInfo{Entity: "note", Op: "load", Outcome: "ok"})
	expectSizes(t, st, [][2]int64{{501, 1}}, "once")
}

func TestCloseReportsEveryBodyStillUnreadInsideAnOperationOrOutside(t *testing.T) {
	st := offStation(t)
	h := bindOne(t, st, "vault", []string{"station"}, answering(numbered), "")
	type opKey struct{ n int }
	opctx := &opKey{1}
	h.binding.PrePoint(opctx)
	send := func(opctx any) io.Reader {
		return fetchBody(t, h, opctx)
	}

	first := send(nil)
	second := send(nil)
	readOnce(t, first)
	expectSizes(t, st, [][2]int64{}, "outside an operation, the next request ends nothing")
	if _, err := io.ReadAll(second); nil != err {
		t.Fatal(err)
	}
	send(opctx)
	expectSizes(t, st, [][2]int64{{502, 22}}, "the second at its end")

	st.Close()
	want := [][2]int64{{502, 22}, {501, 1}, {503, 0}}
	expectSizes(t, st, want, "what was read by then")
	if _, err := io.ReadAll(first); nil != err {
		t.Fatal(err)
	}
	h.binding.PreDone(opctx, station.OpInfo{Entity: "note", Op: "load", Outcome: "ok"})
	expectSizes(t, st, want, "each once")
}
