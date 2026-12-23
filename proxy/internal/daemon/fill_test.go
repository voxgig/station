package daemon

import (
	"encoding/json"
	"net/http"
	"os"
	"path/filepath"
	"reflect"
	"testing"
)

// The proxy's R2 fallback places a missing credential by the `fill`
// section's rules (§5.3, Placement). The value is the placeholder here, so
// each case's out is what the proxy would send before the swap.
func TestFillFollowsTheCorpus(t *testing.T) {
	text, err := os.ReadFile(filepath.Join("..", "..", "..", "spec", "station.json"))
	if err != nil {
		t.Fatal(err)
	}
	var corpus struct {
		Primary struct {
			Station struct {
				Fill struct {
					Set []struct {
						ID string `json:"id"`
						In struct {
							Headers     map[string]string `json:"headers"`
							Place       json.RawMessage   `json:"place"`
							Placeholder string            `json:"placeholder"`
							URL         string            `json:"url"`
						} `json:"in"`
						Out struct {
							Headers map[string]string `json:"headers"`
							URL     string            `json:"url"`
						} `json:"out"`
					} `json:"set"`
				} `json:"fill"`
			} `json:"station"`
		} `json:"primary"`
	}
	if err := json.Unmarshal(text, &corpus); err != nil {
		t.Fatal(err)
	}
	// The proxy swaps any instance's placeholder (TestSwapQuery), and an
	// envelope carries one URL: these two read only the library's request.
	skip := map[string]string{
		"fill#a-sibling-placeholder-holds-the-slot":        "the proxy swaps a sibling's placeholder too",
		"fill#the-placeholder-in-the-request-url-stops-it": "an envelope has no second URL",
	}
	set := corpus.Primary.Station.Fill.Set
	if len(set) == 0 {
		t.Fatal("the fill section has no cases")
	}
	for _, c := range set {
		t.Run(c.ID, func(t *testing.T) {
			if why, has := skip[c.ID]; has {
				t.Skip(why)
			}
			auth := &mcpAuth{Active: false}
			if string(c.In.Place) != "false" {
				if err := json.Unmarshal(c.In.Place, auth); err != nil {
					t.Fatal(err)
				}
				auth.Active = true
			}
			h := http.Header{}
			for k, v := range c.In.Headers {
				h.Add(k, v)
			}
			sendURL, placed := inject(h, c.In.URL, c.In.Placeholder)
			if !placed {
				sendURL = fillCredential(auth, h, sendURL, c.In.Placeholder)
			}
			want := http.Header{}
			for k, v := range c.Out.Headers {
				want.Add(k, v)
			}
			if sendURL != c.Out.URL {
				t.Errorf("url = %q, want %q", sendURL, c.Out.URL)
			}
			if !reflect.DeepEqual(h, want) {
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
