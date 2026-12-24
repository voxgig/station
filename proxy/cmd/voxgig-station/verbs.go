package main

import (
	"bufio"
	"context"
	"flag"
	"fmt"
	"net/http"
	"net/url"
	"os"
	"os/signal"
	"sort"
	"strings"
	"syscall"

	"github.com/voxgig/station/proxy/internal/jsjson"
)

// statusCmd pretty-prints GET /v1/status (--json for the raw body).
func statusCmd(args []string) error {
	fs := flag.NewFlagSet("status", flag.ExitOnError)
	urlF, tokenF, tokenFileF := clientFlags(fs)
	jsonF := fs.Bool("json", false, "print the raw JSON")
	if err := fs.Parse(args); err != nil {
		return err
	}
	c, err := resolveClient(*urlF, *tokenF, *tokenFileF)
	if err != nil {
		return err
	}
	if err := c.verifyProof(); err != nil {
		return err
	}
	resp, err := c.do(http.MethodGet, "/v1/status", nil)
	if err != nil {
		return err
	}
	st, err := decodeOrError(resp)
	if err != nil {
		return err
	}
	if *jsonF {
		return printJSON(st)
	}
	printStatus(st)
	return nil
}

func printJSON(v map[string]any) error {
	text, err := jsjson.MarshalIndent(v)
	if err != nil {
		return err
	}
	_, err = fmt.Fprintln(stdout, string(text))
	return err
}

func printStatus(st map[string]any) {
	num := func(v any) int64 {
		f, _ := v.(float64)
		return int64(f)
	}
	str := func(v any) string {
		s, _ := v.(string)
		return s
	}
	m := func(v any) map[string]any {
		mm, _ := v.(map[string]any)
		if mm == nil {
			return map[string]any{}
		}
		return mm
	}
	list := func(v any) []any {
		l, _ := v.([]any)
		return l
	}

	where := str(st["listen"])
	if socket := str(st["socket"]); socket != "" {
		where += " and unix:" + socket
	}
	fmt.Fprintf(stdout, "voxgig-station %s at %s — protocol %d, up %ds\n",
		str(st["version"]), where, num(st["protocol"]), num(st["uptimeSeconds"]))

	plugins := list(st["plugins"])
	fmt.Fprintf(stdout, "\nplugins (%d):\n", len(plugins))
	if len(plugins) == 0 {
		fmt.Fprintln(stdout, "  (none registered)")
	}
	for _, p := range plugins {
		pm := m(p)
		fmt.Fprintf(stdout, "  %-30s %-9s %-5s %-4s sessions:%d\n",
			str(pm["plugin"]), str(pm["state"]), str(pm["mode"]), str(pm["rung"]), num(pm["sessions"]))
	}

	resolution := m(st["secretResolution"])
	refs := make([]string, 0, len(resolution))
	for ref := range resolution {
		refs = append(refs, ref)
	}
	sort.Strings(refs)
	fmt.Fprintf(stdout, "\nsecrets (%d):\n", len(refs))
	if len(refs) == 0 {
		fmt.Fprintln(stdout, "  (none)")
	}
	for _, ref := range refs {
		fmt.Fprintf(stdout, "  %-30s %s\n", ref, str(resolution[ref]))
	}

	sessions := list(st["sessions"])
	fmt.Fprintf(stdout, "\nsessions (%d):\n", len(sessions))
	if len(sessions) == 0 {
		fmt.Fprintln(stdout, "  (none)")
	}
	for _, s := range sessions {
		sm := m(s)
		proc := m(sm["process"])
		fmt.Fprintf(stdout, "  %s  %-30s %-9s pid:%d lang:%s app:%s events:%d expires:%s\n",
			str(sm["session"])[:8], str(sm["plugin"]), str(sm["state"]),
			num(proc["pid"]), str(proc["lang"]), str(proc["app"]),
			num(sm["events"]), str(sm["expiresAt"]))
	}

	ev := m(st["events"])
	ring := m(ev["ring"])
	fmt.Fprintf(stdout, "\nevents: ring %d/%d (total %d, dropped %d), invalid %d, tap subscribers %d (dropped %d)\n",
		num(ring["size"]), num(ring["capacity"]), num(ring["total"]), num(ring["dropped"]),
		num(ev["invalid"]), num(ev["tapSubscribers"]), num(ev["tapDropped"]))

	cap := m(st["captures"])
	fmt.Fprintf(stdout, "captures: %d entries / %d bytes (bounds %d entries / %d bytes), evicted %d, degraded %d\n",
		num(cap["entries"]), num(cap["bytes"]), num(cap["maxEntries"]), num(cap["maxBytes"]),
		num(cap["evicted"]), num(cap["degraded"]))
	if age := num(cap["maxAgeSeconds"]); age > 0 {
		fmt.Fprintf(stdout, "  age bound %ds, expired %d\n", age, num(cap["expired"]))
	}
	if file := str(cap["file"]); file != "" {
		fmt.Fprintf(stdout, "  kept in %s too: restored %d at start, %d writes failed\n",
			file, num(cap["restored"]), num(cap["fileFailures"]))
		if last := str(cap["lastFileFailure"]); last != "" {
			fmt.Fprintf(stdout, "  last failure: %s\n", last)
		}
	}

	fmt.Fprintf(stdout, "grants: %d active\n", num(m(st["grants"])["active"]))

	pol := m(st["policy"])
	file := str(pol["configFile"])
	if file == "" {
		file = "(no proxy-side station.json)"
	}
	fmt.Fprintf(stdout, "policy: profile %q from %s\n", str(pol["profile"]), file)
	fmt.Fprintf(stdout, "  covered:  %s\n", joinAny(list(pol["covered"])))
	fmt.Fprintf(stdout, "  approved: %s\n", joinAny(list(pol["approved"])))

	bounds := m(st["bounds"])
	keys := make([]string, 0, len(bounds))
	for k := range bounds {
		keys = append(keys, k)
	}
	sort.Strings(keys)
	fmt.Fprintf(stdout, "bounds:")
	for _, k := range keys {
		fmt.Fprintf(stdout, " %s=%d", k, num(bounds[k]))
	}
	fmt.Fprintln(stdout)
}

func joinAny(items []any) string {
	if len(items) == 0 {
		return "(none)"
	}
	out := make([]string, 0, len(items))
	for _, item := range items {
		s, _ := item.(string)
		out = append(out, s)
	}
	return strings.Join(out, ", ")
}

// approveCmd blesses one instance's base/hosts/name triple through the
// RUNNING daemon (POST /v1/approve/{ref}). The daemon owns approval
// state - this verb never writes a state file itself: with the daemon
// down there is exactly one authority to consult and it is absent, so
// the remedy is to start it, not to fork the state (§8.3).
func approveCmd(args []string) error {
	fs := flag.NewFlagSet("approve", flag.ExitOnError)
	urlF, tokenF, tokenFileF := clientFlags(fs)
	positionals, err := parseArgs(fs, args)
	if err != nil {
		return err
	}
	if len(positionals) != 1 || positionals[0] == "" {
		return fmt.Errorf("usage: voxgig-station approve <instance-ref> [flags]")
	}
	ref := positionals[0]
	c, err := resolveClient(*urlF, *tokenF, *tokenFileF)
	if err != nil {
		return err
	}
	if err := c.verifyProof(); err != nil {
		return err
	}
	resp, err := c.do(http.MethodPost, "/v1/approve/"+url.PathEscape(ref), nil)
	if err != nil {
		return err
	}
	body, err := decodeOrError(resp)
	if err != nil {
		return err
	}
	approval, _ := body["approval"].(map[string]any)
	hosts, _ := approval["hosts"].([]any)
	fmt.Fprintf(stdout, "approved %s\n  hosts:  %s\n  secret: %s (name only - values never leave the stores)\n",
		ref, joinAny(hosts), approval["secret"])
	kind, _ := approval["kind"].(string)
	switch kind {
	case "":
		kind = "none recorded, so the proxy places the first credential alone"
	case "hmac":
		kind = "hmac (the SDK signs each request; the proxy places nothing)"
	}
	fmt.Fprintf(stdout, "  kind:   %s\n", kind)
	if names, _ := approval["secrets"].([]any); approval["kind"] == "basic" && len(names) > 1 {
		fmt.Fprintf(stdout, "  second: %s (Basic's second credential, empty where no store has it)\n", names[1])
	}
	return nil
}

// revokeCmd ends one instance's grants through the running daemon
// (DELETE /v1/grants/{ref}). Its approval stays, so a library that
// registers again is granted again; mode block is what stops it.
func revokeCmd(args []string) error {
	fs := flag.NewFlagSet("revoke", flag.ExitOnError)
	urlF, tokenF, tokenFileF := clientFlags(fs)
	positionals, err := parseArgs(fs, args)
	if err != nil {
		return err
	}
	if len(positionals) != 1 || positionals[0] == "" {
		return fmt.Errorf("usage: voxgig-station revoke <instance-ref> [flags]")
	}
	ref := positionals[0]
	c, err := resolveClient(*urlF, *tokenF, *tokenFileF)
	if err != nil {
		return err
	}
	if err := c.verifyProof(); err != nil {
		return err
	}
	resp, err := c.do(http.MethodDelete, "/v1/grants/"+url.PathEscape(ref), nil)
	if err != nil {
		return err
	}
	body, err := decodeOrError(resp)
	if err != nil {
		return err
	}
	n, _ := body["revoked"].(float64)
	noun := "grants"
	if n == 1 {
		noun = "grant"
	}
	fmt.Fprintf(stdout, "revoked %d %s of %s\n"+
		"  a library that held one registers again, and is granted again while %s is approved;\n"+
		"  policy mode block, in the daemon's station.json, stops its egress\n", int64(n), noun, ref, ref)
	return nil
}

// tapCmd streams GET /v1/tap to stdout as NDJSON until interrupted.
func tapCmd(args []string) error {
	fs := flag.NewFlagSet("tap", flag.ExitOnError)
	urlF, tokenF, tokenFileF := clientFlags(fs)
	pluginF := fs.String("plugin", "", "only events for this instance ref")
	positionals, err := parseArgs(fs, args)
	if err != nil {
		return err
	}
	// `voxgig-station tap [plugin]` (§6) - the positional form works too.
	plugin := *pluginF
	if len(positionals) > 1 || (len(positionals) == 1 && plugin != "") {
		return fmt.Errorf("usage: voxgig-station tap [plugin] [flags] (name the instance once)")
	}
	if len(positionals) == 1 {
		plugin = positionals[0]
	}
	c, err := resolveClient(*urlF, *tokenF, *tokenFileF)
	if err != nil {
		return err
	}
	if err := c.verifyProof(); err != nil {
		return err
	}

	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()

	path := "/v1/tap"
	if plugin != "" {
		path += "?plugin=" + url.QueryEscape(plugin)
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, c.base+path, nil)
	if err != nil {
		return err
	}
	req.Header.Set("Station-Protocol", "1")
	req.Header.Set("Authorization", "Bearer "+c.token)
	resp, err := c.http.Do(req)
	if err != nil {
		return &daemonDown{base: c.where, err: err}
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		_, err := decodeOrError(resp)
		return err
	}

	if plugin == "" {
		fmt.Fprintln(os.Stderr, "voxgig-station: tapping all instances (ctrl-c to stop)")
	} else {
		fmt.Fprintf(os.Stderr, "voxgig-station: tapping %q (ctrl-c to stop)\n", plugin)
	}
	sc := bufio.NewScanner(resp.Body)
	sc.Buffer(make([]byte, 64*1024), 1<<20)
	for sc.Scan() {
		fmt.Println(sc.Text())
	}
	if ctx.Err() != nil {
		return nil // interrupted by the operator
	}
	return sc.Err()
}
