package daemon

import (
	"encoding/json"
	"net/http"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"
)

type corpusCase struct {
	ID string `json:"id"`
	In struct {
		Headers     map[string]string `json:"headers"`
		Place       json.RawMessage   `json:"place"`
		Placeholder string            `json:"placeholder"`
		URL         string            `json:"url"`
		Value       string            `json:"value"`
	} `json:"in"`
	Out struct {
		Headers map[string]string `json:"headers"`
		URL     string            `json:"url"`
	} `json:"out"`
}

func corpusSection(t *testing.T, name string) []corpusCase {
	t.Helper()
	text, err := os.ReadFile(filepath.Join("..", "..", "..", "spec", "station.json"))
	if err != nil {
		t.Fatal(err)
	}
	var corpus struct {
		Primary struct {
			Station map[string]json.RawMessage `json:"station"`
		} `json:"primary"`
	}
	if err := json.Unmarshal(text, &corpus); err != nil {
		t.Fatal(err)
	}
	var section struct {
		Set []corpusCase `json:"set"`
	}
	if err := json.Unmarshal(corpus.Primary.Station[name], &section); err != nil {
		t.Fatal(err)
	}
	if len(section.Set) == 0 {
		t.Fatalf("the %s section has no cases", name)
	}
	return section.Set
}

// ownOf reads a case's placeholder as the instance's own, the one a
// library's session registers.
func ownOf(placeholder string) func(string) bool {
	ref, isPlaceholder := strings.CutPrefix(placeholder, "[station:")
	ref, closed := strings.CutSuffix(ref, "]")
	if !isPlaceholder || !closed {
		return func(string) bool { return false }
	}
	return takesPlaceholder(ref, func(string) bool { return false })
}

func headersOf(values map[string]string) http.Header {
	h := http.Header{}
	for k, v := range values {
		h.Add(k, v)
	}
	return h
}

// The proxy's swap follows the `substitute` section, which the libraries'
// transport wrap runs (§5.3).
func TestSubstituteFollowsTheCorpus(t *testing.T) {
	for _, c := range corpusSection(t, "substitute") {
		t.Run(c.ID, func(t *testing.T) {
			h := headersOf(c.In.Headers)
			sendURL, _ := inject(h, c.In.URL, ownOf(c.In.Placeholder), c.In.Value)
			if sendURL != c.Out.URL {
				t.Errorf("url = %q, want %q", sendURL, c.Out.URL)
			}
			if want := headersOf(c.Out.Headers); !reflect.DeepEqual(h, want) {
				t.Errorf("headers = %v, want %v", h, want)
			}
		})
	}
}

// The proxy's R2 fallback places a missing credential by the `fill`
// section's rules (§5.3, Placement). The value is the placeholder here, so
// each case's out is what the proxy would send before the swap.
func TestFillFollowsTheCorpus(t *testing.T) {
	for _, c := range corpusSection(t, "fill") {
		t.Run(c.ID, func(t *testing.T) {
			if c.ID == "fill#the-placeholder-in-the-request-url-stops-it" {
				t.Skip("an envelope carries one URL, not the SDK's default beside the request's")
			}
			auth := &mcpAuth{Active: false}
			if string(c.In.Place) != "false" {
				if err := json.Unmarshal(c.In.Place, auth); err != nil {
					t.Fatal(err)
				}
				auth.Active = true
			}
			h := headersOf(c.In.Headers)
			sendURL, placed := inject(h, c.In.URL, ownOf(c.In.Placeholder), c.In.Placeholder)
			if !placed {
				sendURL = fillCredential(auth, h, sendURL, c.In.Placeholder)
			}
			if sendURL != c.Out.URL {
				t.Errorf("url = %q, want %q", sendURL, c.Out.URL)
			}
			if want := headersOf(c.Out.Headers); !reflect.DeepEqual(h, want) {
				t.Errorf("headers = %v, want %v", h, want)
			}
		})
	}
}

// A value under any spelling of the name holds the place, as the
// library's header check reads every key of that name.
func TestFillKeepsAValueBesideAnEmptyOne(t *testing.T) {
	auth := &mcpAuth{Active: true, Prefix: "Bearer"}
	h := http.Header{"Authorization": {"", "Bearer caller-token"}}
	fillCredential(auth, h, "https://h/x", "[station:k]")
	if got := h.Values("Authorization"); !reflect.DeepEqual(got, []string{"", "Bearer caller-token"}) {
		t.Errorf("Authorization = %q, want the caller's value kept", got)
	}
}

// A cookie is present by its name, whatever its value: net/http's own
// parser drops one whose value it would not send, and the proxy then
// added a second cookie of that name.
func TestFillReadsACookieByItsName(t *testing.T) {
	auth := &mcpAuth{Active: true, In: "cookie", Name: "session"}
	h := http.Header{"Cookie": {`theme=dark; session=a\b`}}
	fillCredential(auth, h, "https://h/x", "[station:k]")
	if got := h.Values("Cookie"); !reflect.DeepEqual(got, []string{`theme=dark; session=a\b`}) {
		t.Errorf("Cookie = %q, want it as the caller sent it", got)
	}
}
