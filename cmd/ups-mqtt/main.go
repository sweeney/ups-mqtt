package main

import (
	"context"
	"errors"
	"flag"
	"fmt"
	"log"
	"os/signal"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"time"

	"github.com/sweeney/ups-mqtt/internal/config"
	"github.com/sweeney/ups-mqtt/internal/metrics"
	"github.com/sweeney/ups-mqtt/internal/nut"
	"github.com/sweeney/ups-mqtt/internal/outages"
	"github.com/sweeney/ups-mqtt/internal/publisher"
	"github.com/sweeney/ups-mqtt/internal/retry"
)

func main() {
	configPath := flag.String("config", "/etc/ups-mqtt/config.toml", "path to config file")
	flag.Parse()

	cfg, err := config.Load(*configPath, "./config.toml")
	if err != nil {
		log.Fatalf("loading config: %v", err)
	}

	log.Printf("ups-mqtt starting (NUT: %s:%d, UPS: %s, label: %s, MQTT: %s)",
		cfg.NUT.Host, cfg.NUT.Port, cfg.NUT.UPSName, cfg.NUT.EffectiveLabel(), cfg.MQTT.Broker)

	// The clock's monotonic zero is process start, which is also the best
	// estimate for the end of an outage that ended while nothing was running.
	tracker := outages.NewTracker(outages.NewSystemClock(), outageStore(cfg))

	ctx, cancel := signal.NotifyContext(context.Background(), syscall.SIGTERM, syscall.SIGINT)
	defer cancel()

	// Connect to MQTT broker first so LWT is registered before we talk to NUT.
	lwtTopic := publisher.StateTopic(cfg.MQTT.TopicPrefix, cfg.NUT.EffectiveLabel())
	// The will is made afresh at every connect, so its timestamp and
	// clock_synced are that connection's: after the reconnect that follows
	// the first clock sync, it no longer says the clock is unsynced.
	lwtPayload := func() string { return publisher.FormatOffline(tracker.ClockSynced()) }

	pub, err := publisher.NewMQTTPublisher(cfg.MQTT, lwtTopic, lwtPayload)
	if err != nil {
		log.Fatalf("configuring MQTT: %v", err)
	}

	// The broker may not be reachable yet at boot: a local one still
	// starting, or a remote one whose name does not resolve until the network
	// is up.  Exiting and leaning on systemd's restart risks its start-rate
	// limit, after which nothing is published at all.
	connectMQTT := func() error { return pub.Connect(ctx) }
	if _, err := retry.Connect(ctx, "MQTT", startupBackoff, connectMQTT, retry.Sleep); err != nil {
		log.Printf("MQTT connection interrupted: %v", err)
		return
	}
	defer pub.Close() //nolint:errcheck
	log.Printf("connected to MQTT broker %s", cfg.MQTT.Broker)

	// Connect to NUT with exponential backoff, interruptible by signal.
	nutClient, err := connectNUT(ctx, cfg.NUT)
	if err != nil {
		log.Printf("NUT connection interrupted: %v", err)
		return
	}
	defer nutClient.Close() //nolint:errcheck
	log.Printf("connected to NUT at %s:%d", cfg.NUT.Host, cfg.NUT.Port)

	d := &daemon{
		cfg:         cfg,
		poller:      nutClient,
		pub:         pub,
		reconnected: pub.Reconnected(),
		outage:      outageState{tracker: tracker},
	}
	log.Printf("polling every %s, sampling every %s", cfg.NUT.PollInterval, cfg.NUT.EffectiveSampleInterval())
	d.run(ctx, lwtTopic)
}

// daemon is the poll loop and what it carries between samples.
type daemon struct {
	cfg    *config.Config
	poller nut.Poller
	pub    publisher.Publisher
	// reconnected signals that the broker connection was lost and is back.
	reconnected <-chan struct{}
	outage      outageState

	// What the last publish said, and when.  A sample that differs from it
	// in power state is published at once, at most once per poll.
	published         bool
	lastPublish       time.Time
	lastChangePublish time.Time
	lastOnBattery     bool
	lastLow           bool
	lowAnnounced      bool // low battery published in this outage

	// Failed samples in a row, and when one was last logged, so a NUT
	// outage is not logged on every sample.
	pollErrors    int
	lastPollErrAt time.Time

	// Whether NUT is failing and since when, on the tracker's monotonic
	// clock; whether the state topic has been told the UPS is unreachable;
	// and whether computed/* has been cleared since.  See noteUnreachable.
	failing         bool
	failingSince    time.Duration
	unreachable     bool
	computedCleared bool

	// The impossible readings last logged, and when, so a device stuck
	// sending one is logged when that starts and stops, not every sample.
	implausible   string
	implausibleAt time.Time

	// Whether low battery was last logged as on, and when, so it is logged
	// as it starts and ends, at most once a poll interval.
	lowLogged   bool
	lowLoggedAt time.Time
}

// run samples the UPS every sample interval until ctx is cancelled, then
// makes a final poll and announces the clean shutdown on lwtTopic.
//
// Everything is published every poll interval, and also at once when a
// sample finds the UPS has gone on or off battery or reached low battery:
// outage times are then accurate to a sample (2 s by default) rather than a
// poll, without publishing any more often.  The publish rate matters behind
// a bridge, whose queue holds the outage messages while its uplink is down.
//
// After a reconnect it publishes at once rather than waiting for the next
// poll, and re-sends the outage clear.  Publishes made while the connection
// was down failed and were not queued (see publisher.MQTTPublisher), so the
// broker's retained topics are brought back to the current truth: the
// outage payload or its clear, state, and any last_outage still due.
func (d *daemon) run(ctx context.Context, lwtTopic string) {
	ticker := time.NewTicker(d.cfg.NUT.EffectiveSampleInterval())
	defer ticker.Stop()

	d.sample(time.Now(), false)
loop:
	for {
		select {
		case now := <-ticker.C:
			d.sample(now, false)
		case <-d.reconnected:
			log.Printf("republishing current state after reconnecting")
			d.outage.clear = false
			d.sample(time.Now(), true)
		case <-ctx.Done():
			break loop
		}
	}

	log.Println("shutting down…")
	ticker.Stop()

	// Attempt a final poll so subscribers see fresh state on exit.  Against
	// a dead broker it fails fast rather than holding up the stop.
	if err := doPoll(d.poller, d.pub, d.cfg, &d.outage); err != nil {
		log.Printf("final poll failed (%v); skipping final state snapshot", err)
	}

	// Always publish the offline announcement.
	if err := publishOffline(d.pub, lwtTopic, d.cfg.MQTT.EffectiveEventQOS(), d.outage.tracker.ClockSynced()); err != nil {
		log.Printf("publishing offline announcement: %v", err)
	}

	log.Println("offline announcement sent, exiting")
}

// sample reads the UPS once and publishes if a publish is due: force, a
// change of power state, or a poll interval since the last one.  Otherwise
// it only keeps the outage tracker current (its lowest battery charge).
func (d *daemon) sample(now time.Time, force bool) {
	vars, err := readUPS(d.poller, d.cfg.NUT.UPSName)
	if err != nil {
		d.logPollError(now, err)
		d.noteUnreachable(now, err, force)
		return
	}
	if d.pollErrors > 0 {
		log.Printf("NUT answering again after %d failed samples", d.pollErrors)
		d.pollErrors = 0
	}
	d.failing = false
	if d.unreachable {
		// The retained state says the UPS cannot be read until this
		// reading replaces it, so it goes out now, not at the next poll.
		// It publishes computed/* again, which the episode cleared.
		d.unreachable, d.computedCleared = false, false
		force = true
	}

	varMap := nut.VarsToMap(vars)
	m := metrics.Compute(varMap)
	d.noteImplausible(now, varMap)
	d.noteLowBattery(now, varMap, m)
	d.track(varMap, m)

	poll, slack := d.cfg.NUT.PollInterval.Duration, d.slack()
	due := now.Sub(d.lastPublish) >= poll-slack
	// A change of power state is published at once, but at most once per
	// poll interval: power flapping every couple of seconds must not
	// multiply the event rate the bridge queue is sized for.  A change it
	// holds back goes out with the next scheduled publish; the outage
	// times are still the samples', since the tracker follows every one.
	changed := m.OnBattery != d.lastOnBattery || m.LowBattery != d.lastLow
	changeAllowed := now.Sub(d.lastChangePublish) >= poll-slack
	// Low battery is the warning that the host is about to lose power, so
	// its first onset in an outage is not held back.  Like any change it
	// must differ from what was last published, so even low battery
	// flapping with mains publishes at most twice a poll: the scheduled
	// publish and one exempt change.
	firstLow := m.LowBattery && !d.lowAnnounced

	if !force && d.published && !due && !(changed && (changeAllowed || firstLow)) {
		return
	}
	if m.LowBattery {
		d.lowAnnounced = true
	}
	if changed {
		d.lastChangePublish = now
	}
	d.published, d.lastPublish = true, now
	d.lastOnBattery, d.lastLow = m.OnBattery, m.LowBattery
	if err := publishSample(varMap, m, d.pub, d.cfg, &d.outage); err != nil {
		log.Printf("poll error: %v", err)
	}
}

// slack is how much early a publish due every poll interval may go out.  It
// keeps ticker jitter from pushing a publish to the sample after, and is
// capped well below a sample, so where the sample does not divide the poll
// interval, publishing drifts later, never earlier: the publish rate is never
// more than once per poll.
func (d *daemon) slack() time.Duration {
	return min(d.cfg.NUT.EffectiveSampleInterval()/2, 250*time.Millisecond)
}

// noteUnreachable follows a failed sample.  Once NUT has failed for a poll
// interval it publishes publisher.UnreachableState on the state topic, then
// again every poll interval, as the heartbeat would have been, and at once
// on a reconnect (force).  Without it a UPS that leaves its host's USB bus
// leaves the last reading retained, looking current: the daemon is alive and
// connected, so no LWT fires (2026-11-19, four days).  A shorter failure, a
// upsd restart or a re-dial, publishes nothing.
//
// The failure is anchored on the tracker's monotonic clock and turned into
// wall time at each publish, like the outage times, so a clock sync during
// it corrects unreachable_since, which is otherwise one instant for the
// episode.  What is published is nut.Cause, coarse and stable; the error
// itself, with upsd's address and a fresh local port after each failed
// re-dial, goes to the log.
//
// With mqtt.retained on, the retained computed/* topics, which carry no
// timestamp at all, are cleared once an episode (retried until it works):
// unknown is absent.  The outage topic is left alone: it is an event, and
// clearing it without a reading would say the power is back.
func (d *daemon) noteUnreachable(now time.Time, err error, force bool) {
	tr := d.outage.tracker
	if !d.failing {
		d.failing, d.failingSince = true, tr.Mono()
	}
	poll, slack := d.cfg.NUT.PollInterval.Duration, d.slack()
	failingFor := tr.Mono() - d.failingSince
	if failingFor < poll-slack {
		return
	}
	if d.unreachable && !force && now.Sub(d.lastPublish) < poll-slack {
		return
	}
	cfg := publishConfig(d.cfg, &d.outage)
	if !d.unreachable {
		log.Printf("UPS unreachable: NUT has failed for %s (%v); publishing ups_reachable:false on %s until it answers",
			failingFor.Round(time.Second), err, publisher.StateTopic(cfg.Prefix, cfg.UPSName))
	}
	d.unreachable = true
	d.lastPublish = now
	at, since := tr.WallAt(tr.Mono()), tr.WallAt(d.failingSince)
	if perr := publisher.PublishUnreachable(cfg, at, since, nut.Cause(err), d.pub); perr != nil {
		log.Printf("publishing unreachable state: %v", perr)
	}
	if cfg.Retained && !d.computedCleared {
		if cerr := publisher.ClearComputed(cfg, d.pub); cerr != nil {
			log.Printf("clearing computed topics: %v", cerr)
		} else {
			d.computedCleared = true
		}
	}
}

// track keeps the outage tracker current with every sample, published or
// not, so outage times are accurate to a sample.
func (d *daemon) track(varMap map[string]string, m metrics.Metrics) {
	tr := d.outage.tracker
	tr.Restore(m.OnBattery)
	if m.OnBattery {
		if _, isNew := tr.OnBattery(m.LowBattery, metrics.BatteryChargePct(varMap)); isNew {
			log.Printf("power outage detected — UPS on battery")
		}
		return
	}
	if tr.OnMains() {
		log.Printf("power restored")
		d.lowAnnounced = false // the next outage's low battery is news
	}
}

// noteImplausible logs when the UPS starts or stops sending readings that
// cannot be real (metrics.Implausible).  Nothing is derived from them and
// they are left out of state.variables, so this log is their only trace.
// At most one line a poll interval, so a reading flapping in and out of
// range is logged as it settles, not on every sample.
func (d *daemon) noteImplausible(now time.Time, varMap map[string]string) {
	var names []string
	bad := metrics.Implausible(varMap)
	for _, nv := range bad {
		name, _, _ := strings.Cut(nv, "=")
		names = append(names, name)
	}
	key := strings.Join(names, " ")
	if key == d.implausible {
		return
	}
	if !d.implausibleAt.IsZero() && now.Sub(d.implausibleAt) < d.cfg.NUT.PollInterval.Duration {
		return
	}
	d.implausible, d.implausibleAt = key, now
	if key == "" {
		log.Printf("UPS readings back in range")
		return
	}
	log.Printf("ignoring impossible UPS readings: %s", strings.Join(bad, " "))
}

// noteLowBattery logs low battery starting and ending.  It is the warning
// that the host is about to lose power, and the journal is where an outage
// is pieced together afterwards; on 2026-11-18 it had no trace of it
// (docs/live-tests.md).  The onset gives the battery voltage, verbatim, and
// the charge only when it is plausible.  The onset is never held back: it
// is the line most wanted from a host about to die, whose journal may lose
// its last seconds.  A clear is logged at most once a poll interval after
// the last line, so LB flickering on every sample logs at most a clear and
// an onset a poll interval.
func (d *daemon) noteLowBattery(now time.Time, varMap map[string]string, m metrics.Metrics) {
	if m.LowBattery == d.lowLogged {
		return
	}
	if !m.LowBattery && now.Sub(d.lowLoggedAt) < d.cfg.NUT.PollInterval.Duration {
		return
	}
	d.lowLogged, d.lowLoggedAt = m.LowBattery, now
	if !m.LowBattery {
		log.Printf("low battery cleared (ups.status %s)", varMap["ups.status"])
		return
	}
	detail := "ups.status " + varMap["ups.status"]
	if v, ok := varMap["battery.voltage"]; ok {
		detail += ", battery.voltage " + v
	}
	if c := metrics.BatteryChargePct(varMap); c != nil {
		detail += ", battery.charge " + strconv.FormatFloat(*c, 'f', -1, 64)
	}
	log.Printf("low battery: the UPS reports its battery low (%s)", detail)
}

// logPollError logs a failed sample when NUT starts failing, then once a
// poll interval while it goes on.  It goes by time, not the error text: a
// re-dial's error names a new local port every time.
func (d *daemon) logPollError(now time.Time, err error) {
	d.pollErrors++
	if d.pollErrors > 1 && now.Sub(d.lastPollErrAt) < d.cfg.NUT.PollInterval.Duration {
		return
	}
	d.lastPollErrAt = now
	if d.pollErrors > 1 {
		log.Printf("poll error: polling NUT (%d failed samples so far): %v", d.pollErrors, err)
		return
	}
	log.Printf("poll error: polling NUT: %v", err)
}

// publishOffline announces a clean shutdown on the state topic, in the same
// shape the broker would publish as the LWT.  It is an event, so it goes at
// the event QoS like the LWT it stands in for.  clockSynced is the clock's
// sync now, which says whether its timestamp can be trusted.
func publishOffline(pub publisher.Publisher, topic string, qos byte, clockSynced *bool) error {
	return pub.Publish(publisher.Message{
		Topic:    topic,
		Payload:  publisher.FormatOffline(clockSynced),
		Retained: true,
		QOS:      qos,
	})
}

// connectNUT dials upsd, retrying until it succeeds or ctx is cancelled.
func connectNUT(ctx context.Context, cfg config.NUTConfig) (*nut.Client, error) {
	var c *nut.Client
	_, err := retry.Connect(ctx, "NUT", startupBackoff, func() error {
		var err error
		c, err = nut.NewClient(cfg.Host, cfg.Port, cfg.Username, cfg.Password, cfg.UPSName)
		return err
	}, retry.Sleep)
	return c, err
}

// startupBackoff paces the initial connects: 1 s, doubling, capped at 60 s.
var startupBackoff = retry.Backoff{Initial: time.Second, Max: 60 * time.Second}

// doPoll fetches NUT variables, computes metrics, and publishes everything.
//
// The outage message goes out FIRST, before the telemetry topics, and a
// telemetry failure never suppresses it.  Reporting a power cut is the job
// this daemon exists to do; queueing that message behind bulk telemetry on a
// link that is itself degraded by the outage is precisely backwards.
//
// Both halves are attempted on every poll and their errors returned together,
// so a failure in one is never hidden by the other.
func doPoll(poller nut.Poller, pub publisher.Publisher, cfg *config.Config, outage *outageState) error {
	vars, err := readUPS(poller, cfg.NUT.UPSName)
	if err != nil {
		return fmt.Errorf("polling NUT: %w", err)
	}
	varMap := nut.VarsToMap(vars)
	return publishSample(varMap, metrics.Compute(varMap), pub, cfg, outage)
}

// readUPS reads the UPS once.  upsd's WAIT placeholder, given while its
// driver has not yet read the UPS, is a failed read, not a reading
// (nut.CheckReading): taken for one it publishes "on mains" with nothing
// behind it, and tracked it ends an outage in progress (#36).  As a failure
// it is logged, held back as a brief failure is, and published as
// unreachable, cause WAIT, if it lasts.  Its error names ups, as the
// client's own do, so the log says which driver is waiting.
func readUPS(poller nut.Poller, ups string) ([]nut.Variable, error) {
	vars, err := poller.Poll()
	if err != nil {
		return nil, err
	}
	if err := nut.CheckReading(vars); err != nil {
		return nil, fmt.Errorf("reading %q: %w", ups, err)
	}
	return vars, nil
}

// publishSample publishes one reading: the outage message first, then the
// telemetry.  See doPoll.
func publishSample(varMap map[string]string, m metrics.Metrics, pub publisher.Publisher, cfg *config.Config, outage *outageState) error {
	pubCfg := publishConfig(cfg, outage)

	outageErr := publishOutageState(varMap, m, pubCfg, pub, outage)
	telemetryErr := publisher.PublishAll(varMap, m, pubCfg, pub)

	return errors.Join(outageErr, telemetryErr)
}

// publishConfig is what a publish needs from the config, with the clock's
// sync now.
func publishConfig(cfg *config.Config, outage *outageState) publisher.PublishConfig {
	return publisher.PublishConfig{
		Prefix:       cfg.MQTT.TopicPrefix,
		UPSName:      cfg.NUT.EffectiveLabel(),
		Retained:     cfg.MQTT.Retained,
		TelemetryQOS: cfg.MQTT.EffectiveTelemetryQOS(),
		EventQOS:     cfg.MQTT.EffectiveEventQOS(),
		ClockSynced:  outage.tracker.ClockSynced(),
	}
}

// outageStore returns where the outage in progress is persisted, so that a
// restart or power loss does not forget it.
func outageStore(cfg *config.Config) outages.Store {
	dir, source := cfg.EffectiveStateDir()
	if dir == "" {
		log.Printf("warning: no state directory (state_dir, or $STATE_DIRECTORY from the unit or plist); " +
			"an outage in progress will be forgotten across a restart")
		return outages.NopStore{}
	}
	path := filepath.Join(dir, outages.StateFileName)
	log.Printf("outage state: %s (from %s)", path, source)
	return &outages.FileStore{Path: path}
}

// outageState is what this process knows about the retained outage topic,
// plus the tracker following the outage itself.
type outageState struct {
	// clear is true once this process has confirmed the retained outage
	// topic empty.  It starts false: a previous process may have died
	// mid-outage — the host losing power is exactly how that happens — and
	// left its outage message retained on the broker, so the first poll on
	// mains clears it whether or not this process ever saw the outage.
	clear bool

	tracker *outages.Tracker
}

// publishOutageState publishes the outage message while the UPS is on battery,
// clears the retained topic once mains are restored, and then publishes the
// last_outage summary.
//
// The outage is marked clear only after the retained message has actually
// been cleared, so a failed clear is retried on the next poll rather than
// leaving a stale retained message asserting an outage that has already
// ended.  last_outage goes out only after the clear, and a failed publish is
// likewise retried on the next poll.
func publishOutageState(
	vars map[string]string,
	m metrics.Metrics,
	pubCfg publisher.PublishConfig,
	pub publisher.Publisher,
	st *outageState,
) error {
	tr := st.tracker
	tr.Restore(m.OnBattery)

	if m.OnBattery {
		st.clear = false
		o, isNew := tr.OnBattery(m.LowBattery, metrics.BatteryChargePct(vars))
		if isNew {
			log.Printf("power outage detected — UPS on battery")
		}
		if err := publisher.PublishOutage(vars, m, o.StartedAt, o.ClockSynced, pubCfg, pub); err != nil {
			return fmt.Errorf("publishing outage: %w", err)
		}
		// A summary of an earlier outage may still be waiting.
		return publishLastOutage(tr, pubCfg, pub)
	}

	if tr.OnMains() {
		log.Printf("power restored")
	}
	if !st.clear {
		if err := publisher.ClearOutage(pubCfg, pub); err != nil {
			return fmt.Errorf("clearing outage: %w", err)
		}
		st.clear = true
	}
	return publishLastOutage(tr, pubCfg, pub)
}

// publishLastOutage publishes the summary of an ended outage, if one is due.
func publishLastOutage(tr *outages.Tracker, pubCfg publisher.PublishConfig, pub publisher.Publisher) error {
	s, ok := tr.Due()
	if !ok {
		return nil
	}
	if err := publisher.PublishLastOutage(s, pubCfg, pub); err != nil {
		return fmt.Errorf("publishing last_outage: %w", err)
	}
	tr.Published(s)

	kind := "last_outage"
	if !s.Final {
		kind = "interim last_outage (clock not synced; a corrected one will follow)"
	}
	log.Printf("published %s: %s → %s (%s, spans restart: %v)", kind,
		s.StartedAt.Format(time.RFC3339), s.EndedAt.Format(time.RFC3339), s.Duration(), s.SpansRestart)
	return nil
}
