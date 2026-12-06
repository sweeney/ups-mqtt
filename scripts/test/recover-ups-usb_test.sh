#!/usr/bin/env bash
# Tests for recover-ups-usb.sh.  It needs root and real hardware (pmset,
# ioreg), so this only checks what can be checked without them: it parses,
# it never restarts ups-mqtt, which re-dials NUT by itself — a restart
# would only publish online:false for nothing (scripts/README.md) — and
# not_serving_yet, which decides whether the driver is serving readings
# after the kickstart, run on its own.
#
#   bash scripts/test/recover-ups-usb_test.sh
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
SCRIPT="$HERE/../recover-ups-usb.sh"

PASS=0
FAIL=0
check() {
  if eval "$2"; then PASS=$((PASS + 1)); else FAIL=$((FAIL + 1)); echo "FAIL: $1"; fi
}

check "parses"                         'bash -n "$SCRIPT"'
check "never restarts ups-mqtt"        '! grep -nE "net\.swee\.ups-mqtt|systemctl (restart|start) ups-mqtt" "$SCRIPT"'
check "still kicks the NUT driver"     'grep -q "kickstart -k \"system/\${DRIVER_LABEL}\"" "$SCRIPT"'

# not_serving_yet, taken out of the script and run alone.
eval "$(sed -n '/^not_serving_yet() {/,/^}/p' "$SCRIPT")"
check "not_serving_yet is defined"     'declare -F not_serving_yet >/dev/null'
check "waits on Data stale"            'not_serving_yet "Error: Data stale"'
check "waits on Driver not connected"  'not_serving_yet "Error: Driver not connected"'
check "waits on nothing"               'not_serving_yet ""'
# The driver just kickstarted says WAIT until it has read the UPS (#36).
check "waits on WAIT"                  'not_serving_yet "WAIT"'
check "serves on OL"                   '! not_serving_yet "OL"'
check "serves on OB DISCHRG"           '! not_serving_yet "OB DISCHRG"'
check "serves on OL CHRG"              '! not_serving_yet "OL CHRG"'

echo "recover-ups-usb: $PASS passed, $FAIL failed"
[[ $FAIL == 0 ]]
