package daemon

import (
	"fmt"
	"slices"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"
	"unicode/utf16"
	"unicode/utf8"
)

// redactHeaderList is the header redaction list seeded from the debug
// feature's (§1, §15): these header values never enter a capture.
var redactHeaderList = map[string]bool{
	"authorization":   true,
	"cookie":          true,
	"set-cookie":      true,
	"api-key":         true,
	"apikey":          true,
	"x-api-key":       true,
	"idempotency-key": true,
}

type CaptureEntry struct {
	ID      uint64 `json:"id"`
	T       string `json:"t"`
	Session string `json:"session"`
	Plugin  string `json:"plugin"`
	Corr    string `json:"corr,omitempty"`
	// Depth is the capture depth actually stored - `full` degrades to
	// `headers` when the envelope carries an unredactable credential
	// (§15's missing-marker rule; Degraded says so).
	Depth    string `json:"depth"`
	Degraded bool   `json:"degraded,omitempty"`

	ReqMethod    string              `json:"reqMethod"`
	ReqURL       string              `json:"reqUrl"`
	ReqHeaders   map[string][]string `json:"reqHeaders,omitempty"`
	ReqBody      string              `json:"reqBody,omitempty"`
	ReqBodyBytes int64               `json:"reqBodyBytes"`
	ReqTruncated bool                `json:"reqTruncated,omitempty"`
	// ReqBinary: the request body was bytes, recorded by size alone.
	ReqBinary bool `json:"reqBinary,omitempty"`
	// Injected: the proxy placed the credential, which the request as
	// captured holds only as a placeholder or redacted.
	Injected bool `json:"injected,omitempty"`
	// CredentialHeaders: at depth meta, which keeps no header, the
	// request's headers that carried a credential.
	CredentialHeaders []string `json:"credentialHeaders,omitempty"`

	Status       int                 `json:"status"`
	ResHeaders   map[string][]string `json:"resHeaders,omitempty"`
	ResBody      string              `json:"resBody,omitempty"`
	ResBodyBytes int64               `json:"resBodyBytes"`
	ResTruncated bool                `json:"resTruncated,omitempty"`
	DurationMs   int64               `json:"durationMs"`

	Replayable bool   `json:"replayable"`
	Reason     string `json:"reason,omitempty"`

	size int64
	at   time.Time
}

func (e *CaptureEntry) accounting() int64 {
	n := int64(len(e.ReqURL) + len(e.ReqBody) + len(e.ResBody) + len(e.Reason) + 128)
	n += int64(len(e.T) + len(e.Session) + len(e.Plugin) + len(e.Corr) +
		len(e.Depth) + len(e.ReqMethod))
	for _, name := range e.CredentialHeaders {
		n += int64(len(name))
	}
	for k, vs := range e.ReqHeaders {
		n += int64(len(k))
		for _, v := range vs {
			n += int64(len(v))
		}
	}
	for k, vs := range e.ResHeaders {
		n += int64(len(k))
		for _, v := range vs {
			n += int64(len(v))
		}
	}
	return n
}

type CaptureStats struct {
	Entries    int    `json:"entries"`
	Bytes      int64  `json:"bytes"`
	MaxEntries int    `json:"maxEntries"`
	MaxBytes   int64  `json:"maxBytes"`
	Evicted    uint64 `json:"evicted"`
	Total      uint64 `json:"total"`
	Degraded   uint64 `json:"degraded"`

	// Store is memory, or sqlite when File keeps the captures as well.
	Store           string `json:"store"`
	File            string `json:"file,omitempty"`
	MaxAgeSeconds   int64  `json:"maxAgeSeconds,omitempty"`
	Expired         uint64 `json:"expired,omitempty"`
	Restored        uint64 `json:"restored,omitempty"`
	FileFailures    uint64 `json:"fileFailures,omitempty"`
	LastFileFailure string `json:"lastFileFailure,omitempty"`
}

// CaptureStore holds entries in insertion order and evicts oldest-first
// when either bound is exceeded, or when an entry outlives maxAge (no read
// re-touches an entry, so LRU order IS insertion order). With a file,
// every change is written through to it as well.
type CaptureStore struct {
	mu         sync.Mutex
	entries    []*CaptureEntry
	bytes      int64
	maxEntries int
	maxBytes   int64
	maxAge     time.Duration
	now        func() time.Time
	nextID     uint64
	evicted    uint64
	expired    uint64
	total      uint64
	degraded   uint64
	restored   uint64

	file         *captureDB
	filePath     string
	fileFailures uint64
	fileFailure  string
	stopSweep    chan struct{}
}

func NewCaptureStore(maxEntries int, maxBytes int64) *CaptureStore {
	if maxEntries <= 0 {
		maxEntries = 1
	}
	if maxBytes <= 0 {
		maxBytes = 1
	}
	return &CaptureStore{maxEntries: maxEntries, maxBytes: maxBytes, now: time.Now}
}

// openCaptureStore builds the daemon's store from its config: in memory
// alone, or kept in a SQLite file too, whose captures it starts with.
func openCaptureStore(cfg Config) (*CaptureStore, error) {
	cs := NewCaptureStore(cfg.CaptureMaxEntries, cfg.CaptureMaxBytes)
	cs.maxAge = cfg.CaptureMaxAge
	if cfg.Now != nil {
		cs.now = cfg.Now
	}
	if cfg.CaptureFile != "" {
		file, err := openCaptureDB(cfg.CaptureFile)
		if err != nil {
			return nil, err
		}
		if err := cs.restore(file); err != nil {
			file.close()
			return nil, fmt.Errorf("capture store %s: %w", cfg.CaptureFile, err)
		}
	}
	if cs.maxAge > 0 {
		cs.stopSweep = make(chan struct{})
		go cs.sweep(sweepInterval(cs.maxAge), cs.stopSweep)
	}
	return cs, nil
}

// sweepInterval keeps an idle store from holding an expired capture, in
// memory or on disk, much past its age.
func sweepInterval(maxAge time.Duration) time.Duration {
	interval := maxAge / 4
	if interval < time.Second {
		interval = time.Second
	}
	if interval > time.Minute {
		interval = time.Minute
	}
	return interval
}

func (cs *CaptureStore) sweep(interval time.Duration, stop chan struct{}) {
	tick := time.NewTicker(interval)
	defer tick.Stop()
	for {
		select {
		case <-stop:
			return
		case <-tick.C:
			cs.mu.Lock()
			cs.expireLocked()
			cs.mu.Unlock()
		}
	}
}

// restore keeps the newest captures the bounds allow, and holds no other:
// once one is declined, so is every older one.
func (cs *CaptureStore) restore(file *captureDB) error {
	cs.mu.Lock()
	defer cs.mu.Unlock()
	var cutoff time.Time
	if cs.maxAge > 0 {
		cutoff = cs.now().Add(-cs.maxAge)
	}
	var kept []*CaptureEntry
	var bytes int64
	var gone uint64
	next, err := file.load(func(e *CaptureEntry) {
		cs.restored++
		e.size = e.accounting()
		e.at = captureTime(e, cs.now)
		expired := e.at.Before(cutoff)
		if gone == 0 && !expired && len(kept) < cs.maxEntries && bytes+e.size <= cs.maxBytes {
			kept = append(kept, e)
			bytes += e.size
			return
		}
		if gone == 0 {
			gone = e.ID
		}
		if expired {
			cs.expired++
		} else {
			cs.evicted++
		}
	})
	if err != nil {
		return err
	}
	cs.file, cs.filePath = file, file.path
	for i := len(kept) - 1; i >= 0; i-- {
		cs.entries = append(cs.entries, kept[i])
	}
	cs.bytes = bytes
	cs.nextID = next
	if gone > 0 {
		return file.drop(gone)
	}
	return nil
}

const captureTimeLayout = "2006-01-02T15:04:05.000Z07:00"

func captureTime(e *CaptureEntry, now func() time.Time) time.Time {
	if at, err := time.Parse(time.RFC3339, e.T); err == nil {
		return at
	}
	return now()
}

// Close stops the sweep and releases the file; the store stays readable
// in memory.
func (cs *CaptureStore) Close() error {
	cs.mu.Lock()
	defer cs.mu.Unlock()
	if cs.stopSweep != nil {
		close(cs.stopSweep)
		cs.stopSweep = nil
	}
	if cs.file == nil {
		return nil
	}
	err := cs.file.close()
	cs.file = nil
	return err
}

// Add stamps the capture's time with its id, under the lock, so id order
// is time order, which the age bound walks in memory and in the file.
func (cs *CaptureStore) Add(e *CaptureEntry) uint64 {
	cs.mu.Lock()
	defer cs.mu.Unlock()
	e.at = cs.now()
	e.T = e.at.UTC().Format(captureTimeLayout)
	cs.nextID++
	e.ID = cs.nextID
	e.size = e.accounting()
	cs.entries = append(cs.entries, e)
	cs.bytes += e.size
	cs.total++
	if e.Degraded {
		cs.degraded++
	}
	gone := cs.trimLocked()
	if cs.file != nil {
		cs.fileFailed(cs.file.add(e, cs.nextID, gone))
	}
	return e.ID
}

// trimLocked evicts what has outlived maxAge, then what exceeds the
// bounds, and returns the newest id evicted, or 0.
func (cs *CaptureStore) trimLocked() uint64 {
	gone := cs.ageLocked()
	for len(cs.entries) > 0 &&
		(len(cs.entries) > cs.maxEntries || cs.bytes > cs.maxBytes) {
		gone = cs.dropOldestLocked()
		cs.evicted++
	}
	return gone
}

func (cs *CaptureStore) ageLocked() uint64 {
	var gone uint64
	if cs.maxAge <= 0 {
		return gone
	}
	cutoff := cs.now().Add(-cs.maxAge)
	for len(cs.entries) > 0 && cs.entries[0].at.Before(cutoff) {
		gone = cs.dropOldestLocked()
		cs.expired++
	}
	return gone
}

func (cs *CaptureStore) dropOldestLocked() uint64 {
	old := cs.entries[0]
	cs.entries[0] = nil
	cs.entries = cs.entries[1:]
	cs.bytes -= old.size
	return old.ID
}

// expireLocked is the age bound for a read: no read sees an expired
// capture, and the file drops it too.
func (cs *CaptureStore) expireLocked() {
	if gone := cs.ageLocked(); gone > 0 && cs.file != nil {
		cs.fileFailed(cs.file.drop(gone))
	}
}

// fileFailed counts a write the file refused. The capture stays in
// memory: a full disk degrades persistence, never the exchange.
func (cs *CaptureStore) fileFailed(err error) {
	if err != nil {
		cs.fileFailures++
		cs.fileFailure = err.Error()
	}
}

func (cs *CaptureStore) Stats() CaptureStats {
	cs.mu.Lock()
	defer cs.mu.Unlock()
	cs.expireLocked()
	st := CaptureStats{
		Entries:         len(cs.entries),
		Bytes:           cs.bytes,
		MaxEntries:      cs.maxEntries,
		MaxBytes:        cs.maxBytes,
		Evicted:         cs.evicted,
		Total:           cs.total,
		Degraded:        cs.degraded,
		Store:           "memory",
		MaxAgeSeconds:   int64(cs.maxAge / time.Second),
		Expired:         cs.expired,
		Restored:        cs.restored,
		FileFailures:    cs.fileFailures,
		LastFileFailure: cs.fileFailure,
	}
	if cs.filePath != "" {
		st.Store, st.File = "sqlite", cs.filePath
	}
	return st
}

// Snapshot returns the stored entries, oldest first - the seam the
// traffic/replay surface reads from (and the test hook for asserting
// what the store does and does not contain).
func (cs *CaptureStore) Snapshot() []*CaptureEntry {
	cs.mu.Lock()
	defer cs.mu.Unlock()
	cs.expireLocked()
	return append([]*CaptureEntry(nil), cs.entries...)
}

// Query is the cursor-based read over the store (GET /v1/traffic, and
// the station_traffic tool given a cursor): entries with ID > cursor,
// oldest first, filtered by plugin/corr, up to limit. more reports
// whether matching entries remained beyond the limit.
func (cs *CaptureStore) Query(cursor uint64, limit int, plugin string, corr string) (entries []*CaptureEntry, more bool) {
	cs.mu.Lock()
	defer cs.mu.Unlock()
	cs.expireLocked()
	for _, e := range cs.entries {
		if e.ID <= cursor {
			continue
		}
		if plugin != "" && e.Plugin != plugin {
			continue
		}
		if corr != "" && e.Corr != corr {
			continue
		}
		if len(entries) >= limit {
			return entries, true
		}
		entries = append(entries, e)
	}
	return entries, false
}

// Before reads the other way: entries with ID < before, or every entry
// when before is 0, newest first.
func (cs *CaptureStore) Before(before uint64, limit int, plugin string) (entries []*CaptureEntry, more bool) {
	cs.mu.Lock()
	defer cs.mu.Unlock()
	cs.expireLocked()
	for i := len(cs.entries) - 1; i >= 0; i-- {
		e := cs.entries[i]
		if before != 0 && e.ID >= before {
			continue
		}
		if plugin != "" && e.Plugin != plugin {
			continue
		}
		if len(entries) >= limit {
			return entries, true
		}
		entries = append(entries, e)
	}
	return entries, false
}

func (cs *CaptureStore) Find(id uint64) *CaptureEntry {
	cs.mu.Lock()
	defer cs.mu.Unlock()
	cs.expireLocked()
	for _, e := range cs.entries {
		if e.ID == id {
			return e
		}
	}
	return nil
}

// DumpForScan concatenates every stored string field - the surface the
// "secret bytes appear nowhere" guarantee is checked against.
func (cs *CaptureStore) DumpForScan() string {
	cs.mu.Lock()
	defer cs.mu.Unlock()
	cs.expireLocked()
	var b strings.Builder
	for _, e := range cs.entries {
		b.WriteString(e.T)
		b.WriteString(e.Session)
		b.WriteString(e.Plugin)
		b.WriteString(e.Corr)
		b.WriteString(e.ReqMethod)
		b.WriteString(e.ReqURL)
		b.WriteString(e.ReqBody)
		b.WriteString(e.ResBody)
		b.WriteString(e.Reason)
		for k, vs := range e.ReqHeaders {
			b.WriteString(k)
			for _, v := range vs {
				b.WriteString(v)
			}
		}
		for k, vs := range e.ResHeaders {
			b.WriteString(k)
			for _, v := range vs {
				b.WriteString(v)
			}
		}
	}
	return b.String()
}

const upperhex = "0123456789ABCDEF"

// encodeQueryValue is the libraries' strict query encoding (§5.3).
func encodeQueryValue(value string) string {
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

// scrubText redacts every value, with no length floor (§7), and reports
// whether it replaced any.
func scrubText(text string, values []string) (string, bool) {
	return formsOf(values).redact(text)
}

// scrubForms holds each value as it is, percent-encoded and with a `+` for each
// space, by first byte and sorted.
type scrubForms [256][]string

func formsOf(values []string) *scrubForms {
	forms, known := new(scrubForms), map[string]bool{"": true}
	for _, value := range values {
		for _, form := range []string{value, encodeQueryValue(value), strings.ReplaceAll(value, " ", "+")} {
			if !known[form] {
				known[form] = true
				forms[form[0]] = append(forms[form[0]], form)
			}
		}
	}
	for _, alike := range forms {
		slices.Sort(alike)
	}
	return forms
}

// redact matches every form against the original text and redacts the
// union of the matches, so no replacement can split another value.
func (forms *scrubForms) redact(text string) (string, bool) {
	var out strings.Builder
	kept := 0
	for i := 0; i < len(text); i++ {
		stop := i + forms.match(text[i:])
		if stop == i {
			continue
		}
		for j := i + 1; j < stop; j++ {
			stop = max(stop, j+forms.match(text[j:]))
		}
		out.WriteString(text[kept:i] + redactedMarker)
		i, kept = stop-1, stop
	}
	if kept == 0 {
		return text, false
	}
	return out.String() + text[kept:], true
}

// match is how much of the start of text spells a form: as it is, as a JSON
// string escapes it, or with any part of it percent-encoded.
func (forms *scrubForms) match(text string) int {
	size := 0
	for _, char := range []func(string) (string, int){rawChar, jsonChar, percentChar} {
		first, _ := char(text)
		size = max(size, longest(forms[first[0]], text, char))
	}
	return size
}

// longest is how much of the start of text spells the longest of these forms. It
// narrows them byte by byte, as thousands of cookies may start alike.
func longest(forms []string, text string, read func(string) (string, int)) int {
	size, depth := 0, 0
	for at := 0; at < len(text) && len(forms) > 0; {
		if len(forms) == 1 && len(text)-at < len(forms[0])-depth {
			break
		}
		char, step := read(text[at:])
		at += step
		for i := range len(char) {
			if len(forms) > 0 && len(forms[0]) == depth {
				forms = forms[1:]
			}
			forms = having(forms, depth, char[i])
			depth++
		}
		if len(forms) > 0 && len(forms[0]) == depth {
			size = at
		}
	}
	return size
}

// having is those of some sorted forms, alike before depth, with b there.
func having(forms []string, depth int, b byte) []string {
	count := len(forms)
	if count == 0 || forms[0][depth] == b && forms[count-1][depth] == b {
		return forms
	}
	low := sort.Search(count, func(i int) bool { return forms[i][depth] >= b })
	high := sort.Search(count, func(i int) bool { return forms[i][depth] > b })
	return forms[low:high]
}

func rawChar(text string) (string, int) { return text[:1], 1 }

func percentChar(text string) (string, int) {
	if b, size := queryUnit(text, 0); size == 3 {
		return string([]byte{b}), size
	}
	return jsonChar(text)
}

// jsonChar is what the start of text stands for in a JSON string, and how
// long it is. A backslash that begins no escape stands for itself.
func jsonChar(text string) (string, int) {
	if text[0] != '\\' || len(text) == 1 {
		return text[:1], 1
	}
	if at := strings.IndexByte(`"\/bfnrt`, text[1]); at >= 0 {
		return "\"\\/\b\f\n\r\t"[at : at+1], 2
	}
	unit := func(at int) rune {
		if len(text) < at+6 || text[at:at+2] != `\u` {
			return -1
		}
		n, err := strconv.ParseUint(text[at+2:at+6], 16, 16)
		if err != nil {
			return -1
		}
		return rune(n)
	}
	char := unit(0)
	if char < 0 {
		return text[:1], 1
	}
	if pair := utf16.DecodeRune(char, unit(6)); pair != utf8.RuneError {
		return string(pair), 12
	}
	return string(char), 6
}

// scrubHeaders copies headers with redact-list and named-credential
// values replaced, and every scrub value removed from any header value.
// names are additional lowercased header names to redact (the
// exchange's Station-Redact set).
func scrubHeaders(headers map[string][]string, names map[string]bool, values []string) map[string][]string {
	if headers == nil {
		return nil
	}
	forms := formsOf(values)
	out := make(map[string][]string, len(headers))
	for k, vs := range headers {
		lk := strings.ToLower(k)
		cp := make([]string, len(vs))
		for i, v := range vs {
			if redactHeaderList[lk] || names[lk] {
				cp[i] = redactedMarker
				continue
			}
			cp[i], _ = forms.redact(v)
		}
		out[k] = cp
	}
	return out
}
