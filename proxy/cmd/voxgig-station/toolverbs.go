package main

import (
	"bytes"
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"net/http"
	"os"
	"sort"
	"strconv"
	"strings"

	"github.com/voxgig/station/proxy/internal/jsjson"
)

// Each verb here is the CLI form of an MCP tool (§6, §7, §11): one
// tools/call on the daemon's MCP endpoint, so the agent gates apply to it
// unchanged.

var stdout io.Writer = os.Stdout

type toolFailure struct {
	Code       string   `json:"code"`
	Message    string   `json:"message"`
	Candidates []string `json:"candidates"`
}

func (e *toolFailure) Error() string {
	text := e.Code + ": " + e.Message
	if len(e.Candidates) > 0 {
		text += " (candidates: " + strings.Join(e.Candidates, ", ") + ")"
	}
	return text
}

func callTool(c *client, name string, args map[string]any) (map[string]any, error) {
	msg, err := jsjson.Marshal(map[string]any{
		"jsonrpc": "2.0", "id": 1, "method": "tools/call",
		"params": map[string]any{"name": name, "arguments": args},
	})
	if err != nil {
		return nil, err
	}
	resp, err := c.do(http.MethodPost, "/v1/mcp", bytes.NewReader(msg))
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	text, err := io.ReadAll(resp.Body)
	if err != nil {
		return nil, err
	}
	if resp.StatusCode != http.StatusOK {
		return nil, fmt.Errorf("daemon refused %s with %d: %s", name, resp.StatusCode, bytes.TrimSpace(text))
	}
	var rpc struct {
		Result *struct {
			Content []struct {
				Text string `json:"text"`
			} `json:"content"`
			IsError bool `json:"isError"`
		} `json:"result"`
		Error *struct {
			Message string `json:"message"`
		} `json:"error"`
	}
	if err := json.Unmarshal(text, &rpc); err != nil {
		return nil, fmt.Errorf("daemon answered %s with a non-JSON body", name)
	}
	if rpc.Error != nil {
		return nil, fmt.Errorf("daemon refused %s: %s", name, rpc.Error.Message)
	}
	if rpc.Result == nil || len(rpc.Result.Content) == 0 {
		return nil, fmt.Errorf("daemon answered %s with no content", name)
	}
	var payload map[string]any
	decoder := json.NewDecoder(strings.NewReader(rpc.Result.Content[0].Text))
	decoder.UseNumber()
	if err := decoder.Decode(&payload); err != nil {
		return nil, fmt.Errorf("daemon answered %s with content that is not JSON", name)
	}
	if rpc.Result.IsError {
		failure := &toolFailure{}
		raw, _ := json.Marshal(payload["error"])
		_ = json.Unmarshal(raw, failure)
		return nil, failure
	}
	return payload, nil
}

func connect(urlF, tokenF, tokenFileF *string) (*client, error) {
	c, err := resolveClient(*urlF, *tokenF, *tokenFileF)
	if err != nil {
		return nil, err
	}
	if err := c.verifyProof(); err != nil {
		return nil, err
	}
	return c, nil
}

func printPayload(payload map[string]any) error {
	return printJSON(payload)
}

func describeCmd(args []string) error {
	fs := flag.NewFlagSet("describe", flag.ExitOnError)
	urlF, tokenF, tokenFileF := clientFlags(fs)
	positionals, err := parseArgs(fs, args)
	if err != nil {
		return err
	}
	if len(positionals) < 1 || len(positionals) > 2 {
		return fmt.Errorf("usage: voxgig-station describe <instance-ref> [entity] [flags]")
	}
	c, err := connect(urlF, tokenF, tokenFileF)
	if err != nil {
		return err
	}
	toolArgs := map[string]any{"plugin": positionals[0]}
	if len(positionals) == 2 {
		toolArgs["entity"] = positionals[1]
	}
	payload, err := callTool(c, "station_describe", toolArgs)
	if err != nil {
		return err
	}
	return printPayload(payload)
}

// queryFlag collects repeated --query name=value pairs.
type queryFlag map[string]any

func (q queryFlag) String() string { return "" }

func (q queryFlag) Set(pair string) error {
	name, value, ok := strings.Cut(pair, "=")
	if !ok || name == "" {
		return fmt.Errorf("want name=value, got %q", pair)
	}
	q[name] = value
	return nil
}

func callCmd(args []string) error {
	fs := flag.NewFlagSet("call", flag.ExitOnError)
	urlF, tokenF, tokenFileF := clientFlags(fs)
	query := queryFlag{}
	fs.Var(query, "query", "a path parameter or query value, as name=value (repeatable)")
	dataF := fs.String("data", "", "the request body as JSON, for a mutating op")
	positionals, err := parseArgs(fs, args)
	if err != nil {
		return err
	}
	if len(positionals) != 3 {
		return fmt.Errorf("usage: voxgig-station call <instance-ref> <entity> <op> [flags]")
	}
	toolArgs := map[string]any{"plugin": positionals[0], "entity": positionals[1], "op": positionals[2]}
	if len(query) > 0 {
		toolArgs["query"] = map[string]any(query)
	}
	if *dataF != "" {
		var data json.RawMessage
		if err := json.Unmarshal([]byte(*dataF), &data); err != nil {
			return fmt.Errorf("--data is not JSON: %v", err)
		}
		toolArgs["data"] = data
	}
	c, err := connect(urlF, tokenF, tokenFileF)
	if err != nil {
		return err
	}
	payload, err := callTool(c, "station_call", toolArgs)
	if err != nil {
		return err
	}
	return printPayload(payload)
}

func trafficCmd(args []string) error {
	fs := flag.NewFlagSet("traffic", flag.ExitOnError)
	urlF, tokenF, tokenFileF := clientFlags(fs)
	pluginF := fs.String("plugin", "", "only captures for this instance ref")
	sinceF := fs.String("since", "", `only captures newer than this, as a duration such as "5m"`)
	grepF := fs.String("grep", "", "only captures whose redacted exchange contains this text")
	beforeF := fs.Uint64("before", 0, "only captures before this id, newest first")
	cursorF := fs.Uint64("cursor", 0, "read forward: only captures after this id, oldest first")
	limitF := fs.Uint64("limit", 0, "most captures to show (default 20, at most 100)")
	jsonF := fs.Bool("json", false, "print the raw JSON")
	positionals, err := parseArgs(fs, args)
	if err != nil {
		return err
	}
	plugin := *pluginF
	if len(positionals) > 1 || (len(positionals) == 1 && plugin != "") {
		return fmt.Errorf("usage: voxgig-station traffic [plugin] [flags] (name the instance once)")
	}
	if len(positionals) == 1 {
		plugin = positionals[0]
	}
	toolArgs := map[string]any{}
	for name, value := range map[string]string{"plugin": plugin, "since": *sinceF, "grep": *grepF} {
		if value != "" {
			toolArgs[name] = value
		}
	}
	page := "--before"
	fs.Visit(func(f *flag.Flag) {
		if "cursor" == f.Name {
			toolArgs["cursor"] = *cursorF
			page = "--cursor"
		}
	})
	if *beforeF > 0 {
		toolArgs["before"] = *beforeF
	}
	if *limitF > 0 {
		toolArgs["limit"] = *limitF
	}
	c, err := connect(urlF, tokenF, tokenFileF)
	if err != nil {
		return err
	}
	payload, err := callTool(c, "station_traffic", toolArgs)
	if err != nil {
		return err
	}
	if *jsonF {
		return printPayload(payload)
	}
	printTraffic(payload, page)
	return nil
}

func printTraffic(payload map[string]any, page string) {
	captures, _ := payload["captures"].([]any)
	if len(captures) == 0 {
		fmt.Fprintln(stdout, "(no captures)")
	}
	for _, item := range captures {
		e, _ := item.(map[string]any)
		flags := []string{}
		for _, name := range []string{"degraded", "reqBinary", "reqTruncated", "resTruncated"} {
			if on, _ := e[name].(bool); on {
				flags = append(flags, name)
			}
		}
		sort.Strings(flags)
		line := fmt.Sprintf("%v  %v  %v  %v %v  %v  %vms  %v",
			e["id"], e["t"], e["plugin"], e["reqMethod"], e["reqUrl"], e["status"], e["durationMs"], e["depth"])
		if len(flags) > 0 {
			line += "  " + strings.Join(flags, " ")
		}
		fmt.Fprintln(stdout, line)
	}
	if more, _ := payload["more"].(bool); more {
		fmt.Fprintf(stdout, "more: %v %v\n", page, payload["next"])
	}
}

// pluginToolCmd is a verb whose one optional positional names the
// instance, as the tool's optional `plugin` argument.
func pluginToolCmd(verb, tool string, args []string) error {
	fs := flag.NewFlagSet(verb, flag.ExitOnError)
	urlF, tokenF, tokenFileF := clientFlags(fs)
	positionals, err := parseArgs(fs, args)
	if err != nil {
		return err
	}
	if len(positionals) > 1 {
		return fmt.Errorf("usage: voxgig-station %s [instance-ref] [flags]", verb)
	}
	toolArgs := map[string]any{}
	if len(positionals) == 1 {
		toolArgs["plugin"] = positionals[0]
	}
	c, err := connect(urlF, tokenF, tokenFileF)
	if err != nil {
		return err
	}
	payload, err := callTool(c, tool, toolArgs)
	if err != nil {
		return err
	}
	return printPayload(payload)
}

func secretsCmd(args []string) error { return pluginToolCmd("secrets", "station_secrets", args) }

func policyCmd(args []string) error { return pluginToolCmd("policy", "station_policy", args) }

func integrationsCmd(args []string) error {
	fs := flag.NewFlagSet("integrations", flag.ExitOnError)
	urlF, tokenF, tokenFileF := clientFlags(fs)
	positionals, err := parseArgs(fs, args)
	if err != nil {
		return err
	}
	if len(positionals) != 0 {
		return fmt.Errorf("usage: voxgig-station integrations [flags]")
	}
	c, err := connect(urlF, tokenF, tokenFileF)
	if err != nil {
		return err
	}
	payload, err := callTool(c, "station_integrations", map[string]any{})
	if err != nil {
		return err
	}
	return printPayload(payload)
}

// setFlag collects repeated --set where=value changes. A value that
// parses as JSON is that JSON; any other is a string.
type setFlag map[string]any

func (f setFlag) String() string { return "" }

func (f setFlag) Set(pair string) error {
	name, value, ok := strings.Cut(pair, "=")
	if !ok || name == "" {
		return fmt.Errorf("want query.<name>=value, params.<name>=value or body.<path>=value, got %q", pair)
	}
	if json.Valid([]byte(value)) {
		f[name] = json.RawMessage(value)
	} else {
		f[name] = value
	}
	return nil
}

func replayCmd(args []string) error {
	fs := flag.NewFlagSet("replay", flag.ExitOnError)
	urlF, tokenF, tokenFileF := clientFlags(fs)
	mutateF := fs.Bool("mutate", false, "replay a mutating capture; both write gates must be open")
	set := setFlag{}
	fs.Var(set, "set", "change the query, a path parameter or the JSON body, as query.<name>=value, params.<name>=value or body.<path>=value (repeatable)")
	positionals, err := parseArgs(fs, args)
	if err != nil {
		return err
	}
	if len(positionals) != 1 {
		return fmt.Errorf("usage: voxgig-station replay <capture-id> [flags]")
	}
	id, err := strconv.ParseUint(positionals[0], 10, 64)
	if err != nil || id == 0 {
		return fmt.Errorf("a capture id is a positive whole number, got %q", positionals[0])
	}
	toolArgs := map[string]any{"id": id}
	if *mutateF {
		toolArgs["mutate"] = true
	}
	if len(set) > 0 {
		toolArgs["set"] = map[string]any(set)
	}
	c, err := connect(urlF, tokenF, tokenFileF)
	if err != nil {
		return err
	}
	payload, err := callTool(c, "station_replay", toolArgs)
	if err != nil {
		return err
	}
	return printPayload(payload)
}
