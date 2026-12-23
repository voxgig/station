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
	"sort"
	"strings"
	"sync"
	"time"

	"github.com/voxgig/station/proxy/internal/jsjson"
)

const (
	TestkitTranscriptVersion = 1

	DefaultTestkitClock = "2026-01-01T00:00:00Z"

	testkitBodyLimit = 32 << 20
)

// Testkit is the daemon's deterministic mode: a clock that moves only when
// a test advances it, and upstream exchanges answered from a transcript
// rather than the network.
type Testkit struct {
	mu        sync.Mutex
	now       time.Time
	exchanges []*testkitExchange
	unmatched int
}

type testkitExchange struct {
	name    string
	method  string
	url     string
	headers map[string]*string
	body    []byte

	status    int
	resHeader http.Header
	resBody   []byte
	err       string

	used bool
}

type transcriptFile struct {
	Transcript *int                 `json:"transcript"`
	Exchanges  []transcriptExchange `json:"exchanges"`
}

type transcriptExchange struct {
	Name     string             `json:"name"`
	Request  transcriptRequest  `json:"request"`
	Response transcriptResponse `json:"response"`
}

type transcriptRequest struct {
	Method  string             `json:"method"`
	URL     string             `json:"url"`
	Headers map[string]*string `json:"headers"`
	Body    *string            `json:"body"`
	Body64  *string            `json:"body64"`
}

type transcriptResponse struct {
	Status  int                     `json:"status"`
	Headers map[string]headerValues `json:"headers"`
	Body    *string                 `json:"body"`
	Body64  *string                 `json:"body64"`
	Error   string                  `json:"error"`
}

type headerValues []string

func (h *headerValues) UnmarshalJSON(data []byte) error {
	var one *string
	if err := json.Unmarshal(data, &one); err == nil && one != nil {
		*h = headerValues{*one}
		return nil
	}
	var many []*string
	if err := json.Unmarshal(data, &many); err != nil || many == nil {
		return errors.New("a response header is a string or a list of strings")
	}
	for _, v := range many {
		if v == nil {
			return errors.New("a response header is a string or a list of strings")
		}
		*h = append(*h, *v)
	}
	return nil
}

func NewTestkit(start time.Time, transcript []byte) (*Testkit, error) {
	t := &Testkit{now: start.UTC()}
	if transcript != nil {
		if err := t.Load(transcript); err != nil {
			return nil, err
		}
	}
	return t, nil
}

func ParseTestkitClock(raw string) (time.Time, error) {
	start, err := time.Parse(time.RFC3339Nano, raw)
	if err != nil {
		return time.Time{}, fmt.Errorf("testkit clock %q is not an RFC 3339 time", raw)
	}
	return start.UTC(), nil
}

func (t *Testkit) Now() time.Time {
	t.mu.Lock()
	defer t.mu.Unlock()
	return t.now
}

func (t *Testkit) Advance(d time.Duration) (time.Time, error) {
	if d < 0 {
		return time.Time{}, errors.New("the testkit clock only moves forward")
	}
	t.mu.Lock()
	defer t.mu.Unlock()
	t.now = t.now.Add(d)
	return t.now, nil
}

// Load replaces the transcript, and with it every exchange's use and the
// unmatched count; the clock keeps its time.
func (t *Testkit) Load(transcript []byte) error {
	exchanges, err := parseTranscript(transcript)
	if err != nil {
		return err
	}
	t.mu.Lock()
	defer t.mu.Unlock()
	t.exchanges = exchanges
	t.unmatched = 0
	return nil
}

func parseTranscript(data []byte) ([]*testkitExchange, error) {
	var file transcriptFile
	if err := decodeStrict(bytes.NewReader(data), &file); err != nil {
		return nil, fmt.Errorf("testkit transcript: %v", err)
	}
	if file.Transcript == nil || *file.Transcript != TestkitTranscriptVersion {
		return nil, fmt.Errorf("testkit transcript: \"transcript\" must be %d", TestkitTranscriptVersion)
	}
	exchanges := make([]*testkitExchange, 0, len(file.Exchanges))
	for i, x := range file.Exchanges {
		compiled, err := compileExchange(x)
		if err != nil {
			label := x.Name
			if label == "" {
				label = fmt.Sprintf("#%d", i)
			}
			return nil, fmt.Errorf("testkit transcript: exchange %s: %v", label, err)
		}
		exchanges = append(exchanges, compiled)
	}
	return exchanges, nil
}

func compileExchange(x transcriptExchange) (*testkitExchange, error) {
	req, res := x.Request, x.Response
	if req.Method == "" {
		return nil, errors.New("request.method is required")
	}
	u, err := url.Parse(req.URL)
	if err != nil || (u.Scheme != "http" && u.Scheme != "https") || u.Host == "" {
		return nil, errors.New("request.url must be an absolute http or https URL")
	}
	headers := map[string]*string{}
	for name, value := range req.Headers {
		lower := strings.ToLower(name)
		if _, dup := headers[lower]; dup {
			return nil, fmt.Errorf("request.headers names %s twice", lower)
		}
		headers[lower] = value
	}
	body, err := transcriptBody(req.Body, req.Body64, "request")
	if err != nil {
		return nil, err
	}

	out := &testkitExchange{
		name: x.Name, method: req.Method, url: u.String(), headers: headers, body: body,
	}
	if res.Error != "" {
		if res.Status != 0 || res.Headers != nil || res.Body != nil || res.Body64 != nil {
			return nil, errors.New("response.error stands alone: no status, headers or body beside it")
		}
		out.err = res.Error
		return out, nil
	}
	out.status = res.Status
	if out.status == 0 {
		out.status = http.StatusOK
	}
	if out.status < 100 || out.status > 599 {
		return nil, fmt.Errorf("response.status %d is not an HTTP status", res.Status)
	}
	out.resHeader = http.Header{}
	for name, values := range res.Headers {
		out.resHeader[http.CanonicalHeaderKey(name)] = append(
			out.resHeader[http.CanonicalHeaderKey(name)], values...)
	}
	resBody, err := transcriptBody(res.Body, res.Body64, "response")
	if err != nil {
		return nil, err
	}
	out.resBody = resBody
	return out, nil
}

func transcriptBody(text *string, b64 *string, side string) ([]byte, error) {
	switch {
	case text != nil && b64 != nil:
		return nil, fmt.Errorf("%s has both body and body64", side)
	case text != nil:
		return []byte(*text), nil
	case b64 != nil:
		raw, err := base64.StdEncoding.DecodeString(*b64)
		if err != nil {
			return nil, fmt.Errorf("%s.body64 is not base64", side)
		}
		return raw, nil
	}
	return nil, nil
}

func decodeStrict(r io.Reader, v any) error {
	var value json.RawMessage
	dec := json.NewDecoder(r)
	if err := dec.Decode(&value); err != nil {
		return err
	}
	if _, err := dec.Token(); err != io.EOF {
		return errors.New("trailing data after the JSON value")
	}
	return jsjson.UnmarshalStrict(value, v)
}

// RoundTrip answers from the first unused exchange that matches, so
// concurrent requests each find their own. A request nothing matches is a
// transport failure, as an unreachable host is.
func (t *Testkit) RoundTrip(req *http.Request) (*http.Response, error) {
	var body []byte
	if req.Body != nil {
		var err error
		body, err = io.ReadAll(req.Body)
		req.Body.Close()
		if err != nil {
			return nil, err
		}
	}

	t.mu.Lock()
	var hit *testkitExchange
	for _, x := range t.exchanges {
		if !x.used && x.matches(req, body) {
			hit = x
			break
		}
	}
	if hit == nil {
		t.unmatched++
		t.mu.Unlock()
		return nil, errors.New("testkit: no unused exchange in the transcript matches the request")
	}
	hit.used = true
	t.mu.Unlock()

	if hit.err != "" {
		return nil, errors.New("testkit: " + hit.err)
	}
	return &http.Response{
		Status:        fmt.Sprintf("%d %s", hit.status, http.StatusText(hit.status)),
		StatusCode:    hit.status,
		Proto:         "HTTP/1.1",
		ProtoMajor:    1,
		ProtoMinor:    1,
		Header:        hit.resHeader.Clone(),
		Body:          io.NopCloser(bytes.NewReader(hit.resBody)),
		ContentLength: int64(len(hit.resBody)),
		Request:       req,
	}, nil
}

func (x *testkitExchange) matches(req *http.Request, body []byte) bool {
	if !strings.EqualFold(req.Method, x.method) || req.URL.String() != x.url {
		return false
	}
	for name, want := range x.headers {
		got, present := requestHeader(req, name)
		if want == nil {
			if present {
				return false
			}
			continue
		}
		if !present || got != *want {
			return false
		}
	}
	return x.body == nil || bytes.Equal(body, x.body)
}

// requestHeader joins a header's values with ", " across every spelling of
// its name; Host is the request's own field, not a header entry.
func requestHeader(req *http.Request, lower string) (string, bool) {
	if lower == "host" {
		if req.Host != "" {
			return req.Host, true
		}
		return req.URL.Host, true
	}
	var names []string
	for k := range req.Header {
		if strings.ToLower(k) == lower {
			names = append(names, k)
		}
	}
	if len(names) == 0 {
		return "", false
	}
	sort.Strings(names)
	var values []string
	for _, k := range names {
		values = append(values, req.Header[k]...)
	}
	return strings.Join(values, ", "), true
}

type testkitState struct {
	Clock     string                 `json:"clock"`
	Exchanges []testkitExchangeState `json:"exchanges"`
	Unmatched int                    `json:"unmatched"`
}

type testkitExchangeState struct {
	Name string `json:"name"`
	Used bool   `json:"used"`
}

func (t *Testkit) state() testkitState {
	t.mu.Lock()
	defer t.mu.Unlock()
	st := testkitState{
		Clock:     formatTestkitClock(t.now),
		Exchanges: make([]testkitExchangeState, 0, len(t.exchanges)),
		Unmatched: t.unmatched,
	}
	for _, x := range t.exchanges {
		st.Exchanges = append(st.Exchanges, testkitExchangeState{Name: x.name, Used: x.used})
	}
	return st
}

func formatTestkitClock(t time.Time) string {
	return t.UTC().Format(time.RFC3339Nano)
}

func (s *Server) handleTestkit(w http.ResponseWriter, r *http.Request) {
	writeJSON(w, http.StatusOK, s.cfg.Testkit.state())
}

func (s *Server) handleTestkitClock(w http.ResponseWriter, r *http.Request) {
	var req struct {
		Advance *string `json:"advance"`
	}
	err := decodeStrict(http.MaxBytesReader(w, r.Body, testkitBodyLimit), &req)
	if err != nil || req.Advance == nil {
		writeError(w, http.StatusBadRequest, CodeTestkitInvalid,
			`the body is {"advance": "<duration>"}, such as {"advance": "16m"}`)
		return
	}
	d, err := time.ParseDuration(*req.Advance)
	if err != nil {
		writeError(w, http.StatusBadRequest, CodeTestkitInvalid,
			fmt.Sprintf("advance %q is not a duration, such as 16m or 1h30m", *req.Advance))
		return
	}
	now, err := s.cfg.Testkit.Advance(d)
	if err != nil {
		writeError(w, http.StatusBadRequest, CodeTestkitInvalid, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"clock": formatTestkitClock(now)})
}

func (s *Server) handleTestkitTranscript(w http.ResponseWriter, r *http.Request) {
	data, err := io.ReadAll(http.MaxBytesReader(w, r.Body, testkitBodyLimit))
	if err != nil {
		var mbe *http.MaxBytesError
		if errors.As(err, &mbe) {
			writeError(w, http.StatusRequestEntityTooLarge, CodeBodyLimit,
				fmt.Sprintf("transcript over the %d byte limit", testkitBodyLimit))
			return
		}
		writeError(w, http.StatusBadRequest, CodeTestkitInvalid, "unreadable request body")
		return
	}
	if err := s.cfg.Testkit.Load(data); err != nil {
		writeError(w, http.StatusBadRequest, CodeTestkitInvalid, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, s.cfg.Testkit.state())
}
