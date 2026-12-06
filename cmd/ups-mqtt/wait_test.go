package main

import (
	"encoding/json"
	"errors"
	"strings"
	"testing"
	"time"

	"github.com/sweeney/ups-mqtt/internal/nut"
	"github.com/sweeney/ups-mqtt/internal/outages"
	"github.com/sweeney/ups-mqtt/internal/publisher"
)

// upsd answers ups.status WAIT while its driver has not yet read the UPS, as
// on 2026-11-23 when the CyberPower was replugged: the first answer was
// {"ups.status":"WAIT"} and nothing else a reading is made of.  Taken for a
// reading it published on_battery:false, and tracked it would end an outage
// in progress (#36).
func waiting() []nut.Variable {
	return []nut.Variable{
		{Name: "driver.name", Value: "usbhid-ups"},
		{Name: "ups.status", Value: "WAIT"},
	}
}

// feed runs one sample at t0+at with the UPS answering vars.
func feed(d *daemon, clk *outages.FakeClock, t0 time.Time, at time.Duration, vars []nut.Variable) {
	advanceTo(clk, t0.Add(at))
	d.poller = &nut.FakePoller{Variables: vars}
	d.sample(t0.Add(at), false)
}

// statusesOf summarises states as their ups.status, or "-" for a state with
// no reading.
func statusesOf(ss []map[string]any) []any {
	var got []any
	for _, s := range ss {
		vars, _ := s["variables"].(map[string]any)
		if st, ok := vars["ups.status"]; ok {
			got = append(got, st)
		} else {
			got = append(got, "-")
		}
	}
	return got
}

// outageCleared reports whether the outage topic was ever cleared.
func outageCleared(pub *publisher.FakePublisher) bool {
	for _, m := range pub.Messages {
		if m.Topic == sampleOutageTopic && m.Payload == "" {
			return true
		}
	}
	return false
}

// After the UPS has been unreachable, the first reading back is published at
// once.  When the driver comes back it says WAIT first: that must keep the
// UPS unreachable, and the first state with a reading must be a real one.
func TestSample_WaitAfterUnreachableIsNotAReading(t *testing.T) {
	d, pub, clk := samplingDaemon(reading("OL", "100"))
	t0 := clk.Now()
	feed(d, clk, t0, 0, reading("OL", "100"))
	for at := 2 * time.Second; at <= 22*time.Second; at += 2 * time.Second {
		step(d, clk, t0, at, errDriverGone)
	}
	for at := 24 * time.Second; at <= 32*time.Second; at += 2 * time.Second {
		feed(d, clk, t0, at, waiting())
	}
	feed(d, clk, t0, 34*time.Second, reading("OL", "100"))

	ss := states(t, pub)
	if got, want := statusesOf(ss), []any{"OL", "-", "-", "-", "OL"}; !equal(got, want) {
		t.Fatalf("states' ups.status = %v, want %v", got, want)
	}
	if got, want := reachableOf(ss), []any{true, false, false, false, true}; !equal(got, want) {
		t.Errorf("ups_reachable = %v, want %v", got, want)
	}
	// The episode is one episode: WAIT continues it, with its own cause.
	if ss[3]["cause"] != "WAIT" || ss[3]["unreachable_since"] != ss[1]["unreachable_since"] {
		t.Errorf("unreachable during WAIT = %v, want cause WAIT and the episode's unreachable_since %v", ss[3], ss[1]["unreachable_since"])
	}
	// The real reading went out at once, not at the next poll: the last
	// unreachable state was at 32 s, so a publish at 34 s is the forced one.
	if d.lastPublish != t0.Add(34*time.Second) {
		t.Errorf("last publish at %v, want at the OL sample, 34s", d.lastPublish.Sub(t0))
	}
	// No computed value was published from WAIT.
	for _, m := range pub.Messages {
		if m.Topic == "ups/cyberpower/computed/status_display" && m.Payload == "WAIT" {
			t.Error("computed/status_display published WAIT")
		}
	}
}

// The driver restarting, or the UPS dropping off USB and coming back, in the
// middle of a power cut: WAIT must neither end the outage nor start another.
func TestSample_WaitDuringOutageKeepsItOpen(t *testing.T) {
	ob := reading("OB DISCHRG", "80")
	d, pub, clk := samplingDaemon(ob)
	t0 := clk.Now()
	feed(d, clk, t0, 0, ob)
	start := outageStart(t, pub)
	for at := 2 * time.Second; at <= 10*time.Second; at += 2 * time.Second {
		feed(d, clk, t0, at, ob)
	}
	for at := 12 * time.Second; at <= 16*time.Second; at += 2 * time.Second {
		feed(d, clk, t0, at, waiting())
	}
	for at := 18 * time.Second; at <= 40*time.Second; at += 2 * time.Second {
		feed(d, clk, t0, at, ob)
	}

	if outageCleared(pub) {
		t.Error("the outage was cleared on WAIT while the UPS was on battery")
	}
	if _, ok := pub.Retained(sampleLastTopic); ok {
		t.Error("last_outage published: WAIT ended the outage")
	}
	if got := outageStart(t, pub); got != start {
		t.Errorf("outage_started_at %s after WAIT, want %s: a new outage was started", got, start)
	}
	if _, ok := pub.Retained(sampleOutageTopic); !ok {
		t.Error("outage no longer retained")
	}
}

// outageStart is outage_started_at of the retained outage.
func outageStart(t *testing.T, pub *publisher.FakePublisher) string {
	t.Helper()
	m, ok := pub.Retained(sampleOutageTopic)
	if !ok {
		t.Fatal("no outage retained")
	}
	var o publisher.OutageMessage
	if err := json.Unmarshal([]byte(m.Payload), &o); err != nil {
		t.Fatalf("outage %s: %v", m.Payload, err)
	}
	return o.OutageStartedAt
}

// Low battery stays asserted through WAIT: no "cleared" in the journal, which
// is where a dead host's last minutes are read.
func TestSample_WaitDoesNotClearLowBattery(t *testing.T) {
	logs := captureLogs(t)
	lb := reading("OB LB", "9")
	d, pub, clk := samplingDaemon(lb)
	t0 := clk.Now()
	for at := time.Duration(0); at <= 10*time.Second; at += 2 * time.Second {
		feed(d, clk, t0, at, lb)
	}
	for at := 12 * time.Second; at <= 16*time.Second; at += 2 * time.Second {
		feed(d, clk, t0, at, waiting())
	}
	for at := 18 * time.Second; at <= 40*time.Second; at += 2 * time.Second {
		feed(d, clk, t0, at, lb)
	}
	if got := lines(logs, "low battery cleared"); len(got) != 0 {
		t.Errorf("low battery logged as cleared through WAIT:\n%s", strings.Join(got, "\n"))
	}
	for _, m := range pub.Messages {
		if m.Topic == "ups/cyberpower/computed/low_battery" && m.Payload == "false" {
			t.Error("computed/low_battery published false through WAIT")
		}
	}
}

// The host boots, or the daemon restarts, while on battery, before the
// driver has read the UPS.  A fresh process clears the outage at its first
// reading on mains; WAIT is not that reading, and the resumed outage goes on.
func TestRestartDuringOutage_WaitFirstKeepsOutage(t *testing.T) {
	store := &outages.MemoryStore{}
	pub := &publisher.FakePublisher{}
	ob := reading("OB DISCHRG", "70")

	d1, _, _ := samplingDaemon(ob)
	st1, clk1, _ := newOutageStateWith(store)
	d1.outage, d1.pub = *st1, pub
	t0 := clk1.Now()
	feed(d1, clk1, t0, 0, ob)
	start := outageStart(t, pub)

	d2, _, _ := samplingDaemon(ob)
	st2, clk2, _ := newOutageStateWith(store)
	d2.outage, d2.pub = *st2, pub
	t1 := clk2.Now()
	for at := time.Duration(0); at <= 6*time.Second; at += 2 * time.Second {
		feed(d2, clk2, t1, at, waiting())
	}
	for at := 8 * time.Second; at <= 30*time.Second; at += 2 * time.Second {
		feed(d2, clk2, t1, at, ob)
	}

	if outageCleared(pub) {
		t.Error("the restarted daemon cleared the outage on WAIT")
	}
	if _, ok := pub.Retained(sampleLastTopic); ok {
		t.Error("last_outage published: WAIT ended the resumed outage")
	}
	if got := outageStart(t, pub); got != start {
		t.Errorf("outage_started_at %s, want the resumed %s", got, start)
	}
}

// A brief WAIT on a healthy UPS is a brief failure: logged, nothing
// published, and the next reading picks up as before.
func TestSample_BriefWaitPublishesNothing(t *testing.T) {
	logs := captureLogs(t)
	d, pub, clk := samplingDaemon(reading("OL", "100"))
	t0 := clk.Now()
	feed(d, clk, t0, 0, reading("OL", "100"))
	before := len(pub.Messages)
	feed(d, clk, t0, 2*time.Second, waiting())
	feed(d, clk, t0, 4*time.Second, waiting())
	if n := len(pub.Messages) - before; n != 0 {
		t.Errorf("published %d messages on a brief WAIT", n)
	}
	// One line, naming the UPS as the client's own errors do and saying why.
	got := lines(logs, "poll error")
	if len(got) != 1 || !strings.Contains(got[0], `reading "cyberpower": ups.status is WAIT`) {
		t.Errorf("poll errors logged = %q, want one naming the UPS and WAIT", got)
	}
	for at := 6 * time.Second; at <= 10*time.Second; at += 2 * time.Second {
		feed(d, clk, t0, at, reading("OL", "100"))
	}
	ss := states(t, pub)
	if got, want := reachableOf(ss), []any{true, true}; !equal(got, want) {
		t.Errorf("ups_reachable = %v, want %v", got, want)
	}
}

// A driver stuck in WAIT for a poll interval is reported as such.
func TestSample_LongWaitIsUnreachable(t *testing.T) {
	d, pub, clk := samplingDaemon(reading("OL", "100"))
	t0 := clk.Now()
	feed(d, clk, t0, 0, reading("OL", "100"))
	for at := 2 * time.Second; at <= 14*time.Second; at += 2 * time.Second {
		feed(d, clk, t0, at, waiting())
	}
	ss := states(t, pub)
	if got, want := reachableOf(ss), []any{true, false}; !equal(got, want) {
		t.Fatalf("ups_reachable = %v, want %v", got, want)
	}
	if ss[1]["cause"] != "WAIT" {
		t.Errorf("cause = %v, want WAIT", ss[1]["cause"])
	}
}

// The final poll at shutdown publishes nothing from WAIT.
func TestDoPoll_WaitIsAnError(t *testing.T) {
	pub := &publisher.FakePublisher{}
	err := doPoll(&nut.FakePoller{Variables: waiting()}, pub, rielloCfg, newOutageState())
	if !errors.Is(err, nut.ErrDriverWaiting) || !strings.Contains(err.Error(), `reading "iplug"`) {
		t.Errorf("doPoll = %v, want ErrDriverWaiting naming the UPS", err)
	}
	if len(pub.Messages) != 0 {
		t.Errorf("published %d messages from WAIT", len(pub.Messages))
	}
}
