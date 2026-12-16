package main

import (
	"context"
	"errors"
	"flag"
	"fmt"
	"log"
	"net"
	"net/http"
	"net/url"
	"os"
	"os/signal"
	"path/filepath"
	"syscall"
	"time"

	"github.com/voxgig/station/proxy/internal/daemon"
)

func main() {
	log.SetFlags(0)
	if len(os.Args) < 2 {
		usage(os.Stderr)
		os.Exit(2)
	}
	switch os.Args[1] {
	// `run` is the canonical daemon verb (the §11 quickstart:
	// `voxgig-station run`); `serve` aliases it for operators expecting
	// the conventional name.
	case "run", "serve":
		if err := runCmd(os.Args[2:]); err != nil {
			log.Fatalf("voxgig-station: %v", err)
		}
	case "testkit":
		if err := testkitCmd(os.Args[2:]); err != nil {
			log.Fatalf("voxgig-station: %v", err)
		}
	case "version":
		fmt.Printf("voxgig-station %s (protocol %d)\n", daemon.Version, daemon.Protocol)
	case "help", "-h", "--help":
		usage(os.Stdout)
	default:
		verb, known := verbs[os.Args[1]]
		if !known {
			fmt.Fprintf(os.Stderr, "voxgig-station: unknown command %q\n\n", os.Args[1])
			usage(os.Stderr)
			os.Exit(2)
		}
		exitOnErr(verb(os.Args[2:]))
	}
}

// Every MCP tool has the verb its name gives, less the station_ prefix
// (§6); a test holds that.
var verbs = map[string]func([]string) error{
	"status":       statusCmd,
	"approve":      approveCmd,
	"revoke":       revokeCmd,
	"tap":          tapCmd,
	"mcp":          mcpCmd,
	"traffic":      trafficCmd,
	"integrations": integrationsCmd,
	"describe":     describeCmd,
	"call":         callCmd,
	"replay":       replayCmd,
	"secrets":      secretsCmd,
	"policy":       policyCmd,
}

func exitOnErr(err error) {
	if err == nil {
		return
	}
	log.Fatalf("voxgig-station: %v", err)
}

func usage(w *os.File) {
	fmt.Fprintf(w, `voxgig-station - the station companion proxy (design D2)

Usage:
  voxgig-station run [flags]            start the daemon (alias: serve)
  voxgig-station testkit [flags]        the daemon in deterministic mode, for tests
  voxgig-station status [flags]         show plugins, sessions, stores, bounds
  voxgig-station approve <ref> [flags]  bless an instance's base/hosts/name triple
  voxgig-station revoke <ref> [flags]   end an instance's grants; it registers again
  voxgig-station tap [plugin] [flags]   stream live events as NDJSON
  voxgig-station traffic [plugin] [flags]
                                        list recent redacted captures
  voxgig-station integrations [flags]   list instances with their entities and ops
  voxgig-station describe <ref> [entity] [flags]
                                        show an instance's entities and ops
  voxgig-station call <ref> <entity> <op> [flags]
                                        run one op against the upstream
  voxgig-station replay <id> [flags]    re-issue a captured request
  voxgig-station secrets [ref] [flags]  where each secret resolves; never a value
  voxgig-station policy [ref] [flags]   the effective policy per instance
  voxgig-station mcp [flags]            MCP server on stdio (bridges to the daemon)
  voxgig-station version                print version
  voxgig-station help                   this text

Run flags:
  --listen addr          listen address (default %s; or VOXGIG_STATION_URL)
  --token-file path      token file (default ~/.voxgig/station/token)
  --config path          proxy-side station.json (default: cwd-up lookup)
  --profile name         station.json profile (default VOXGIG_STATION_PROFILE, else "default")
  --state-file path      approval state (default: approvals.json beside the token)
  --session-ttl dur      session liveness TTL (default %s)
  --grant-ttl dur        R2 grant TTL (default %s)
  --ring n               event ring capacity (default %d)
  --capture-entries n    capture store entry bound (default %d)
  --capture-bytes n      capture store byte bound (default %d)
  --capture-body n       capture body truncation point (default %d)
  --capture-file path    keep captures in this SQLite file too, so they
                         outlive a restart (default: memory only)
  --capture-age dur      evict captures older than this (default: no age bound)
  --forward-body n       /v1/forward request-body limit (default %d)
  --events-body n        /v1/events batch limit (default %d)
  --register-body n      /v1/register body limit (default %d)
  --event-line n         single event line limit (default %d)
  --tap-buffer n         per-subscriber tap buffer (default %d)
  --poll-timeout dur     policy long-poll hold time (default %s)
  --upstream-timeout dur upstream exchange timeout (default %s)
  --agent-write          arm the daemon half of the mutating-agent gate (default off)
  --agent-read           the agent.read knob (default true locally)

Testkit flags (testkit takes every run flag too):
  --transcript path      upstream exchanges to answer from (default: none)
  --clock time           the fixed clock's start, RFC 3339 (default %s)
  --listen addr          listen address (default %s; or VOXGIG_STATION_URL)
  --state-file path      approval state (default: none, approvals live in memory)

testkit prints {"url","tokenFile"} as one JSON line on stdout once it
listens. Its clock moves only by POST /v1/testkit/clock, and no request
reaches the network: each upstream exchange answers from the transcript.

Verb flags (every verb but run and testkit):
  --url u                daemon URL (default: VOXGIG_STATION_URL, else http://%s)
  --token t              bearer token (default: read the token file)
  --token-file path      token file (default ~/.voxgig/station/token)

traffic flags:
  --plugin ref           only captures for this instance (or name it first)
  --since dur            only captures newer than this, e.g. 5m
  --grep text            only captures whose redacted exchange holds this text
  --cursor id            only captures after this id
  --limit n              most captures to show (default 20, at most 100)
  --json                 print the raw JSON

call flags:
  --query name=value     a path parameter or query value (repeatable)
  --data json            the request body, for a mutating op

replay flags:
  --mutate               replay a mutating capture (the write gates still apply)
  --set where=value      change query.<name>, params.<name> or body.<path>
                         (repeatable); a value that parses as JSON is that JSON

traffic, integrations, describe, call, replay, secrets and policy are
the CLI form of the station_* MCP tools of the same names, and meet the
same gates: a mutating call or replay needs --agent-write on the daemon
and the instance's agent.write policy.

Every verb authenticates the daemon first: a nonce on /v1/health must
come back with a valid Station-Proof before the bearer token is sent.
`, daemon.DefaultListen, daemon.DefaultSessionTTL, daemon.DefaultGrantTTL,
		daemon.DefaultRingCapacity, daemon.DefaultCaptureMaxEntries,
		daemon.DefaultCaptureMaxBytes, daemon.DefaultCaptureBodyLimit,
		daemon.DefaultForwardBodyLimit, daemon.DefaultEventsBodyLimit,
		daemon.DefaultRegisterBodyLimit, daemon.DefaultEventLineLimit,
		daemon.DefaultTapBuffer, daemon.DefaultPolicyPollTimeout,
		daemon.DefaultUpstreamTimeout, daemon.DefaultTestkitClock, testkitListen,
		daemon.DefaultListen)
}

// daemonFlags are the flags run and testkit share: the listen address,
// the token, the proxy's own config, and one flag per bound.
type daemonFlags struct {
	fs              *flag.FlagSet
	listen          *string
	tokenFile       *string
	sessionTTL      *time.Duration
	ringCap         *int
	configPath      *string
	profile         *string
	stateFile       *string
	grantTTL        *time.Duration
	captureEntries  *int
	captureBytes    *int64
	captureBody     *int
	captureFile     *string
	captureAge      *time.Duration
	forwardBody     *int64
	eventsBody      *int64
	upstreamTimeout *time.Duration
	registerBody    *int64
	eventLine       *int
	tapBuffer       *int
	pollTimeout     *time.Duration
	agentWrite      *bool
	agentRead       *bool
}

func newDaemonFlags(name string, defaultListen string, stateHelp string) *daemonFlags {
	fs := flag.NewFlagSet(name, flag.ExitOnError)
	return &daemonFlags{
		fs:              fs,
		listen:          fs.String("listen", "", "listen address host:port (default "+defaultListen+")"),
		tokenFile:       fs.String("token-file", "", "token file path (default ~/.voxgig/station/token)"),
		sessionTTL:      fs.Duration("session-ttl", daemon.DefaultSessionTTL, "session liveness TTL"),
		ringCap:         fs.Int("ring", daemon.DefaultRingCapacity, "event ring capacity (entries)"),
		configPath:      fs.String("config", "", "proxy-side station.json (default: cwd-up lookup, then ~/.voxgig/station.json)"),
		profile:         fs.String("profile", "", "station.json profile (default: VOXGIG_STATION_PROFILE, else \"default\")"),
		stateFile:       fs.String("state-file", "", stateHelp),
		grantTTL:        fs.Duration("grant-ttl", daemon.DefaultGrantTTL, "R2 grant TTL"),
		captureEntries:  fs.Int("capture-entries", daemon.DefaultCaptureMaxEntries, "capture store entry bound"),
		captureBytes:    fs.Int64("capture-bytes", daemon.DefaultCaptureMaxBytes, "capture store byte bound"),
		captureBody:     fs.Int("capture-body", daemon.DefaultCaptureBodyLimit, "capture body truncation point (bytes)"),
		captureFile:     fs.String("capture-file", "", "keep captures in this SQLite file too, so they outlive a restart (default: memory only)"),
		captureAge:      fs.Duration("capture-age", 0, "evict captures older than this (default 0: no age bound)"),
		forwardBody:     fs.Int64("forward-body", daemon.DefaultForwardBodyLimit, "/v1/forward request-body limit (bytes)"),
		eventsBody:      fs.Int64("events-body", daemon.DefaultEventsBodyLimit, "/v1/events batch limit (bytes)"),
		upstreamTimeout: fs.Duration("upstream-timeout", daemon.DefaultUpstreamTimeout, "upstream exchange timeout"),
		registerBody:    fs.Int64("register-body", daemon.DefaultRegisterBodyLimit, "/v1/register body limit (bytes)"),
		eventLine:       fs.Int("event-line", daemon.DefaultEventLineLimit, "single event line limit (bytes)"),
		tapBuffer:       fs.Int("tap-buffer", daemon.DefaultTapBuffer, "per-subscriber tap buffer (events)"),
		pollTimeout:     fs.Duration("poll-timeout", daemon.DefaultPolicyPollTimeout, "policy long-poll hold time"),
		agentWrite:      fs.Bool("agent-write", false, "arm the daemon half of the mutating-agent gate (§7; instance policy agent.write is also required)"),
		agentRead:       fs.Bool("agent-read", true, "the §7 agent.read knob (default true on a local proxy)"),
	}
}

// listenAddr applies §8.1's precedence: the explicit flag outranks
// VOXGIG_STATION_URL, which outranks the verb's default.
func (f *daemonFlags) listenAddr(defaultListen string) (string, error) {
	addr := defaultListen
	if env := os.Getenv("VOXGIG_STATION_URL"); env != "" {
		fromEnv, err := listenFromURL(env)
		if err != nil {
			return "", fmt.Errorf("VOXGIG_STATION_URL: %w", err)
		}
		addr = fromEnv
	}
	if *f.listen != "" {
		addr = *f.listen
	}
	return addr, nil
}

func (f *daemonFlags) tokenPath() (string, error) {
	if *f.tokenFile != "" {
		return *f.tokenFile, nil
	}
	return daemon.DefaultTokenPath()
}

func (f *daemonFlags) config(listen string, tokenPath string, statePath string) daemon.Config {
	cfgPath := *f.configPath
	if cfgPath == "" {
		cfgPath = daemon.FindStationConfig("")
	}
	profileName := *f.profile
	if profileName == "" {
		profileName = os.Getenv("VOXGIG_STATION_PROFILE")
	}
	return daemon.Config{
		Listen:            listen,
		TokenPath:         tokenPath,
		SessionTTL:        *f.sessionTTL,
		RingCapacity:      *f.ringCap,
		StationConfigPath: cfgPath,
		Profile:           profileName,
		StatePath:         statePath,
		GrantTTL:          *f.grantTTL,
		CaptureMaxEntries: *f.captureEntries,
		CaptureMaxBytes:   *f.captureBytes,
		CaptureBodyLimit:  *f.captureBody,
		CaptureFile:       *f.captureFile,
		CaptureMaxAge:     *f.captureAge,
		ForwardBodyLimit:  *f.forwardBody,
		EventsBodyLimit:   *f.eventsBody,
		UpstreamTimeout:   *f.upstreamTimeout,
		RegisterBodyLimit: *f.registerBody,
		EventLineLimit:    *f.eventLine,
		TapBuffer:         *f.tapBuffer,
		PolicyPollTimeout: *f.pollTimeout,
		AgentWrite:        *f.agentWrite,
		AgentReadDisabled: !*f.agentRead,
	}
}

func runCmd(args []string) error {
	f := newDaemonFlags("run", daemon.DefaultListen,
		"approval state file (default: approvals.json beside the token file)")
	socket := f.fs.String("socket", "",
		"also listen on this unix socket, or off (default: station.sock beside the token file)")
	if err := f.fs.Parse(args); err != nil {
		return err
	}
	addr, err := f.listenAddr(daemon.DefaultListen)
	if err != nil {
		return err
	}
	tokenPath, err := f.tokenPath()
	if err != nil {
		return err
	}
	// Approval state lives beside the token file (§8.3): triples only,
	// never values.
	statePath := *f.stateFile
	if statePath == "" {
		statePath = filepath.Join(filepath.Dir(tokenPath), "approvals.json")
	}
	return serve(addr, tokenPath, socketFor(*socket, tokenPath), func(listen string) daemon.Config {
		return f.config(listen, tokenPath, statePath)
	}, func(ln net.Listener, socket string) {
		where := "http://" + ln.Addr().String()
		if socket != "" {
			where += " and unix:" + socket
		}
		log.Printf("voxgig-station %s: listening on %s (token file %s)",
			daemon.Version, where, tokenPath)
	})
}

// serve binds addr, builds the daemon from the bound address, so a ":0"
// bind still yields a correct Host/Origin allowlist, and serves until a
// signal. A socket at the default path that cannot be bound leaves TCP
// alone, with a warning; one named by --socket is fatal. The token value
// itself is never logged.
func serve(addr string, tokenPath string, sock socketSpec, config func(listen string) daemon.Config, announce func(ln net.Listener, socket string)) error {
	token, err := daemon.LoadOrCreateToken(tokenPath)
	if err != nil {
		return err
	}
	ln, err := net.Listen("tcp", addr)
	if err != nil {
		return fmt.Errorf("cannot listen on %s: %w", addr, err)
	}
	var sockLn net.Listener
	if sock.path != "" {
		sockLn, err = listenSocket(sock.path)
		if err != nil && sock.explicit {
			ln.Close()
			return fmt.Errorf("cannot listen on the unix socket: %w", err)
		}
		if err != nil {
			log.Printf("voxgig-station: no unix socket (%v); listening on TCP alone", err)
			sockLn = nil
		}
	}
	cfg := config(ln.Addr().String())
	if sockLn != nil {
		cfg.Socket = sock.path
	}
	srv, err := daemon.NewServer(cfg, token)
	if err != nil {
		ln.Close()
		if sockLn != nil {
			sockLn.Close()
		}
		return err
	}
	defer srv.Close()

	httpSrv := srv.HTTPServer()

	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()

	errCh := make(chan error, 2)
	go func() { errCh <- httpSrv.Serve(ln) }()
	if sockLn != nil {
		go func() { errCh <- httpSrv.Serve(sockLn) }()
	}

	announce(ln, cfg.Socket)

	select {
	case <-ctx.Done():
		shutdownCtx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		if err := httpSrv.Shutdown(shutdownCtx); err != nil {
			// A forward still waiting on its upstream keeps Shutdown
			// waiting; after the grace period, cut it off.
			_ = httpSrv.Close()
		}
		return nil
	case err := <-errCh:
		if errors.Is(err, http.ErrServerClosed) {
			return nil
		}
		httpSrv.Close()
		return err
	}
}

// listenFromURL turns a VOXGIG_STATION_URL value (a base URL, e.g.
// http://127.0.0.1:8299) into a listen address, defaulting the port to
// 8299 when absent. Only http is meaningful for a local loopback daemon;
// TLS is remote mode, a later phase (§8.4).
func listenFromURL(raw string) (string, error) {
	u, err := url.Parse(raw)
	if err != nil {
		return "", fmt.Errorf("not a URL: %q", raw)
	}
	if u.Scheme != "http" {
		return "", fmt.Errorf("unsupported scheme %q (local daemon speaks http)", u.Scheme)
	}
	if u.Host == "" {
		return "", fmt.Errorf("no host in %q", raw)
	}
	if u.Port() == "" {
		return net.JoinHostPort(u.Hostname(), "8299"), nil
	}
	return u.Host, nil
}
