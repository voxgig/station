package main

import (
	"flag"
	"reflect"
	"strings"
	"testing"
)

func TestParseArgsTakesFlagsAfterAPositional(t *testing.T) {
	cases := []struct {
		args       []string
		url        string
		json       bool
		positional []string
	}{
		{[]string{"solardemo", "--url", "http://x", "--json"}, "http://x", true, []string{"solardemo"}},
		{[]string{"--url", "http://x", "solardemo"}, "http://x", false, []string{"solardemo"}},
		{[]string{"-json", "a", "-url=http://y", "b"}, "http://y", true, []string{"a", "b"}},
		{[]string{"a", "--", "--url", "http://z"}, "", false, []string{"a", "--url", "http://z"}},
		{[]string{"-", "--url", "http://x"}, "http://x", false, []string{"-"}},
		{[]string{}, "", false, nil},
	}
	for _, c := range cases {
		fs := flag.NewFlagSet("t", flag.ContinueOnError)
		url := fs.String("url", "", "")
		json := fs.Bool("json", false, "")
		positionals, err := parseArgs(fs, c.args)
		if err != nil {
			t.Fatalf("%q: %v", c.args, err)
		}
		if *url != c.url || *json != c.json || !reflect.DeepEqual(positionals, c.positional) {
			t.Errorf("%q: url=%q json=%v positionals=%q, want %q %v %q",
				c.args, *url, *json, positionals, c.url, c.json, c.positional)
		}
	}
}

func TestParseArgsRefusesAnUnknownFlagAnywhere(t *testing.T) {
	fs := flag.NewFlagSet("t", flag.ContinueOnError)
	fs.SetOutput(new(strings.Builder))
	if _, err := parseArgs(fs, []string{"a", "--nope"}); err == nil {
		t.Fatal("an undefined flag after a positional must fail, not pass as a positional")
	}
}

// Each verb must dial the --url it was given after its positional:
// before parseArgs, approve refused the line as usage and tap tapped
// every instance on the default address.
func TestVerbsHonourFlagsAfterTheirPositional(t *testing.T) {
	t.Setenv("HOME", t.TempDir())
	t.Setenv("VOXGIG_STATION_URL", "http://127.0.0.1:2")
	verbs := map[string]func([]string) error{"approve": approveCmd, "revoke": revokeCmd, "tap": tapCmd}
	for name, verb := range verbs {
		err := verb([]string{"solardemo", "--url", "http://127.0.0.1:1", "--token", "t"})
		if err == nil || !strings.Contains(err.Error(), "http://127.0.0.1:1") {
			t.Errorf("%s: want a failure to reach http://127.0.0.1:1, got %v", name, err)
		}
	}
}

func TestTapRefusesTwoInstances(t *testing.T) {
	t.Setenv("HOME", t.TempDir())
	for _, args := range [][]string{{"a", "b"}, {"a", "--plugin", "b"}} {
		err := tapCmd(append(args, "--url", "http://127.0.0.1:1", "--token", "t"))
		if err == nil || !strings.Contains(err.Error(), "usage") {
			t.Errorf("%q: want a usage error, got %v", args, err)
		}
	}
}
