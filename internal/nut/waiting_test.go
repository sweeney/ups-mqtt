package nut

import (
	"errors"
	"fmt"
	"testing"
)

// upsd gives ups.status WAIT while its driver has not yet read the UPS: on
// 2026-11-23, the first answer after the CyberPower was replugged was
// {"ups.status":"WAIT"} and nothing a reading is made of.  It must not be
// taken for one (#36).

func TestCheckReading(t *testing.T) {
	cases := []struct {
		name string
		vars []Variable
		want error
	}{
		{"WAIT", []Variable{{"driver.name", "usbhid-ups"}, {"ups.status", "WAIT"}}, ErrDriverWaiting},
		{"WAIT padded", []Variable{{"ups.status", " WAIT "}}, ErrDriverWaiting},
		{"on mains", []Variable{{"ups.status", "OL"}}, nil},
		{"on battery, low", []Variable{{"ups.status", "OB LB"}}, nil},
		{"off", []Variable{{"ups.status", "OFF"}}, nil},
		{"WAIT among other tokens", []Variable{{"ups.status", "OL WAIT"}}, nil},
		{"WAIT in another variable", []Variable{{"ups.alarm", "WAIT"}, {"ups.status", "OL"}}, nil},
		{"no status", []Variable{{"battery.charge", "100"}}, nil},
		{"nothing", nil, nil},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			if got := CheckReading(c.vars); !errors.Is(got, c.want) {
				t.Errorf("CheckReading = %v, want %v", got, c.want)
			}
		})
	}
}

// Through the real protocol: upsd answers LIST VAR normally, so Poll
// succeeds; it is the reading that is not one.  These lines are not a
// capture.  What is known of the real answer is the state ups-mqtt published
// from it on 2026-11-23, whose variables were only {"ups.status":"WAIT"}
// after driver.* was filtered out (publisher.noisyVariableFamilies), so the
// driver.* lines here are a guess at what was dropped.  A real capture would
// need the driver restarted on the host while LIST VAR is polled; replace
// these with it when one is taken (testdata/live-tests/<date>/).
func TestCheckReading_ThroughPoll(t *testing.T) {
	s := newFakeUPSD(t)
	s.Lines = []string{
		`VAR testups driver.name "usbhid-ups"`,
		`VAR testups driver.parameter.port "auto"`,
		`VAR testups ups.status "WAIT"`,
	}
	s.start(t)
	vars, err := s.client(t, "", "").Poll()
	if err != nil {
		t.Fatalf("Poll: %v", err)
	}
	if err := CheckReading(vars); !errors.Is(err, ErrDriverWaiting) {
		t.Errorf("CheckReading = %v, want ErrDriverWaiting", err)
	}
}

func TestCause_DriverWaiting(t *testing.T) {
	err := fmt.Errorf("reading %q: %w", "cyberpower", ErrDriverWaiting)
	if got := Cause(err); got != "WAIT" {
		t.Errorf("Cause(%v) = %q, want WAIT", err, got)
	}
}
