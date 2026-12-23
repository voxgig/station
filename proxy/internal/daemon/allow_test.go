package daemon

import (
	"encoding/json"
	"os"
	"path/filepath"
	"testing"
)

// The proxy's allowlist reads as the libraries' does: every case of the
// `allow` section.
func TestAllowFollowsTheCorpus(t *testing.T) {
	text, err := os.ReadFile(filepath.Join("..", "..", "..", "spec", "station.json"))
	if err != nil {
		t.Fatal(err)
	}
	var corpus struct {
		Primary struct {
			Station struct {
				Allow struct {
					Set []struct {
						ID string `json:"id"`
						In struct {
							Allow  any    `json:"allow"`
							Op     *opRef `json:"op"`
							Method string `json:"method"`
						} `json:"in"`
						Out string `json:"out"`
					} `json:"set"`
				} `json:"allow"`
			} `json:"station"`
		} `json:"primary"`
	}
	if err := json.Unmarshal(text, &corpus); err != nil {
		t.Fatal(err)
	}
	set := corpus.Primary.Station.Allow.Set
	if len(set) == 0 {
		t.Fatal("the allow section has no cases")
	}
	for _, c := range set {
		t.Run(c.ID, func(t *testing.T) {
			if got := allowCheck(c.In.Allow, c.In.Op, c.In.Method); got != c.Out {
				t.Errorf("allowCheck = %q, want %q", got, c.Out)
			}
		})
	}
}

func TestAllowRefusalSpeaksAsTheLibrary(t *testing.T) {
	cases := []struct {
		code, method, want string
		op                 *opRef
	}{
		{CodeOpAllow, "", `operation "planet.update:terraform" denied by the allow.op policy of plugin "solar"`,
			&opRef{Entity: "planet", Name: "update", Action: "terraform"}},
		{CodeOpAllow, "", `operation "direct" denied by the allow.op policy of plugin "solar"`,
			&opRef{Name: "direct"}},
		{CodeMethodAllow, "delete", `method "DELETE" denied by the allow.method policy of plugin "solar"`, nil},
	}
	for _, c := range cases {
		if got := allowRefusal(c.code, "solar", c.op, c.method); got != c.want {
			t.Errorf("allowRefusal = %q, want %q", got, c.want)
		}
	}
}
