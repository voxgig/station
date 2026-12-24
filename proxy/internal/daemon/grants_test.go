package daemon

import (
	"testing"
	"time"
)

func TestGrantsFollowTheirSession(t *testing.T) {
	clk := newFakeClock()
	sessions := NewSessions(time.Minute, clk.Now)
	grants := NewGrants(time.Hour, clk.Now, sessions.Live)
	sess := sessions.Register("p", Process{}, nil, "", nil)
	grants.Issue("p", sess.ID, []string{"s"}, "", 1)
	if n := grants.Active(); n != 1 {
		t.Fatalf("active = %d, want 1", n)
	}
	clk.Advance(2 * time.Minute)
	if n := grants.Active(); n != 0 {
		t.Errorf("active = %d once its session expired, nothing having purged the session, want 0", n)
	}
}
