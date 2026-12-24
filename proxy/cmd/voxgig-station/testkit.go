package main

import (
	"fmt"
	"log"
	"net"
	"os"

	"github.com/voxgig/station/proxy/internal/daemon"
	"github.com/voxgig/station/proxy/internal/jsjson"
)

const testkitListen = "127.0.0.1:0"

type testkitAnnouncement struct {
	URL       string `json:"url"`
	TokenFile string `json:"tokenFile"`
}

// testkitCmd is run in deterministic mode. Approvals live in memory unless
// --state-file names a file, so each run starts with none.
func testkitCmd(args []string) error {
	f := newDaemonFlags("testkit", testkitListen,
		"approval state file (default: none, approvals live in memory)")
	transcript := f.fs.String("transcript", "",
		"upstream exchanges to answer from (default: none; PUT /v1/testkit/transcript loads one)")
	clock := f.fs.String("clock", daemon.DefaultTestkitClock, "the fixed clock's start, RFC 3339")
	if err := f.fs.Parse(args); err != nil {
		return err
	}
	if f.fs.NArg() > 0 {
		return fmt.Errorf("testkit takes flags only, not %q", f.fs.Arg(0))
	}

	start, err := daemon.ParseTestkitClock(*clock)
	if err != nil {
		return err
	}
	var data []byte
	if *transcript != "" {
		data, err = os.ReadFile(*transcript)
		if err != nil {
			return fmt.Errorf("cannot read the transcript: %w", err)
		}
	}
	kit, err := daemon.NewTestkit(start, data)
	if err != nil {
		return err
	}

	addr, err := f.listenAddr(testkitListen)
	if err != nil {
		return err
	}
	tokenPath, err := f.tokenPath()
	if err != nil {
		return err
	}
	return serve(addr, tokenPath, socketSpec{}, func(listen string) daemon.Config {
		cfg := f.config(listen, tokenPath, *f.stateFile)
		cfg.Testkit = kit
		return cfg
	}, func(ln net.Listener, _ string) {
		line, _ := jsjson.Marshal(testkitAnnouncement{
			URL: "http://" + ln.Addr().String(), TokenFile: tokenPath,
		})
		fmt.Println(string(line))
		log.Printf("voxgig-station %s: testkit listening on http://%s (token file %s, clock %s)",
			daemon.Version, ln.Addr(), tokenPath, *clock)
	})
}
