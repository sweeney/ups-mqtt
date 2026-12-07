#!/usr/bin/env bash
#
# install-nut-head.sh — run NUT built from its master branch on the macOS
# host, for the CyberPower that keeps dropping off the USB bus (#37), and
# undo that.
#
# NUT master has usb_request_min_gap_us (networkupstools/nut#3814): a minimum
# time between USB control requests, 100 µs by default for 0764:0501.  These
# CyberPowers refuse a request that arrives too soon after the previous answer,
# then refuse everything until a USB reset (networkupstools/nut#3808).  No
# release has it yet (2.8.5 is the latest), so this builds master with
# Homebrew, `brew install --HEAD nut`, and restarts NUT's two LaunchDaemons on
# the new binaries.  No ups.conf change is needed: the driver applies the
# default itself and reports it as driver.parameter.usb_request_min_gap_us,
# which is how this checks that it worked.
#
# Usage (as yourself, not root: Homebrew refuses root; it asks for sudo only
# to restart the daemons):
#   ./scripts/install-nut-head.sh --check     # report, change nothing
#   ./scripts/install-nut-head.sh             # build, install, restart, verify
#   ./scripts/install-nut-head.sh --yes       # the same without the prompt
#   ./scripts/install-nut-head.sh rollback [--check] [--yes]
#                                             # back to the released bottle
#
# What it changes, after saying so and asking:
#   - upgrades libusb if Homebrew has a newer one (1.0.30 has darwin fixes);
#   - unlinks the installed nut and builds master (several minutes); if the
#     build fails, the old nut is linked again and nothing is restarted;
#   - pins nut, so `brew upgrade` does not quietly swap it for a bottle;
#   - restarts the driver and upsd: the UPS is unreadable for a minute or so,
#     and ups-mqtt may publish ups_reachable:false meanwhile, then recovers.
#
# Safe to re-run: with master installed and the driver reporting the gap, it
# does nothing.  With master installed but the old driver still running (the
# restart failed or was skipped), it only restarts.
#
# Exit codes: 0 done or nothing to do; 1 --check found work to do, aborted, or
# a step failed (the message says what state it left); 2 a precondition failed,
# nothing changed.
set -euo pipefail

UPS="cyberpower"
DRIVER_LABEL="org.nut.usbhid-ups-cyberpower"
UPSD_LABEL="org.nut.upsd"
LAUNCHD_DIR="${NUT_LAUNCHD_DIR:-/Library/LaunchDaemons}"
DRIVER_PLIST="${LAUNCHD_DIR}/${DRIVER_LABEL}.plist"
UPSD_PLIST="${LAUNCHD_DIR}/${UPSD_LABEL}.plist"
NUT_GIT="https://github.com/networkupstools/nut.git"
WANT_GAP=100
VERIFY_SECS="${NUT_VERIFY_SECS:-90}"

die()  { echo "ERROR: $*" >&2; exit 2; }
fail() { echo "FAILED: $*" >&2; exit 1; }
say()  { echo "$*"; }

usage() { sed -n '/^# Usage/,/^#   \.\/scripts\/install-nut-head.sh rollback/p' "$0" | sed 's/^# \{0,1\}//'; }

MODE=install CHECK=0 YES=0
for arg in "$@"; do
  case "$arg" in
    rollback)       MODE=rollback ;;
    --check|--dry-run) CHECK=1 ;;
    --yes|-y)       YES=1 ;;
    -h|--help)      usage; exit 0 ;;
    *)              usage >&2; die "unknown argument: $arg" ;;
  esac
done

# ── Preconditions ──────────────────────────────────────────────────────────
[[ "$(uname -s)" == Darwin ]] || die "this is for the macOS host (NUT from Homebrew, run by launchd)"
[[ "$(id -u)" -ne 0 ]] || die "run as yourself, not root: Homebrew refuses root; this asks for sudo only to restart the daemons"
command -v brew >/dev/null || die "brew not found"
command -v upsc >/dev/null || die "upsc not found: is NUT installed?"
[[ -f "$DRIVER_PLIST" ]] || die "no $DRIVER_PLIST: the driver is not set up as a LaunchDaemon (see nut/*.plist.example)"
[[ -f "$UPSD_PLIST" ]]   || die "no $UPSD_PLIST: upsd is not set up as a LaunchDaemon (see nut/*.plist.example)"

NUT_VERSIONS=$(brew list --versions nut 2>/dev/null | cut -d' ' -f2- || true)
[[ -n "$NUT_VERSIONS" ]] || die "nut is not installed with Homebrew"
is_head() { [[ " $NUT_VERSIONS " == *" HEAD"* ]]; }

# What the running driver says about itself: version and the gap, if any.
upsvar() { upsc "${UPS}@localhost" "$1" 2>/dev/null || true; }
RUNNING_VERSION=$(upsvar driver.version)
RUNNING_GAP=$(upsvar driver.parameter.usb_request_min_gap_us)

LIBUSB_OUTDATED=0
# brew outdated exits 1 when something is outdated, so read what it says.
outdated=$(brew outdated --quiet libusb 2>/dev/null || true)
[[ "$outdated" == *libusb* ]] && LIBUSB_OUTDATED=1

say "nut installed:   $NUT_VERSIONS"
say "driver running:  ${RUNNING_VERSION:-(not answering)}${RUNNING_GAP:+, usb_request_min_gap_us = $RUNNING_GAP}"
say "libusb:          $(brew list --versions libusb 2>/dev/null | cut -d' ' -f2- || echo '?')$([[ $LIBUSB_OUTDATED == 1 ]] && echo ' (newer available)')"

# ── Plan ───────────────────────────────────────────────────────────────────
BUILD=0 RESTART=0 REVERT=0
if [[ $MODE == install ]]; then
  if is_head && [[ "$RUNNING_GAP" == "$WANT_GAP" ]]; then
    say "NUT master is installed and the driver is keeping a ${WANT_GAP} µs request gap: nothing to do."
    exit 0
  fi
  if is_head; then
    RESTART=1
  else
    BUILD=1 RESTART=1
    UPSTREAM=$(git ls-remote "$NUT_GIT" refs/heads/master 2>/dev/null | cut -c1-10 || true)
    say "NUT master:      ${UPSTREAM:-(could not reach GitHub)}"
  fi
else
  if ! is_head; then
    say "nut is the released version, not master: nothing to roll back."
    exit 0
  fi
  REVERT=1 RESTART=1
fi

say ""
say "Plan:"
[[ $BUILD == 1 && $LIBUSB_OUTDATED == 1 ]] && say "  - brew upgrade libusb"
[[ $BUILD == 1 ]]  && say "  - brew unlink nut; brew install --HEAD nut (a build, several minutes); brew pin nut"
[[ $REVERT == 1 ]] && say "  - brew unpin nut; brew uninstall --force nut; brew install nut (the released bottle)"
[[ $RESTART == 1 ]] && say "  - restart NUT (sudo): stop the driver and upsd, start them on the new binaries;
    the UPS is unreadable for a minute or so, and ups-mqtt may publish ups_reachable:false meanwhile"
if [[ $MODE == install ]]; then
  say "  - check the driver reports usb_request_min_gap_us = ${WANT_GAP}"
else
  say "  - check the driver answers again"
fi

if [[ $CHECK == 1 ]]; then
  say ""
  say "--check: nothing changed."
  exit 1
fi

if [[ $YES == 0 && ! -t 0 && -z "${INSTALL_NUT_HEAD_TTY:-}" ]]; then
  die "no terminal to ask for confirmation on; nothing changed (pass --yes)"
fi
if [[ $YES == 0 ]]; then
  read -r -p "Continue? [y/N] " answer || answer=""
  case "$answer" in
    y|Y|yes|YES) ;;
    *) say "Aborted; nothing changed."; exit 1 ;;
  esac
fi

# ── Apply ──────────────────────────────────────────────────────────────────
if [[ $BUILD == 1 ]]; then
  if [[ $LIBUSB_OUTDATED == 1 ]]; then
    say "==> brew upgrade libusb"
    brew upgrade libusb || fail "brew upgrade libusb; nut and the daemons are unchanged"
  fi
  say "==> brew unlink nut"
  brew unlink nut >/dev/null
  say "==> brew install --HEAD nut"
  if ! brew install --HEAD nut; then
    # The daemons still run the old binaries, whose keg is still installed;
    # linking it again puts /opt/homebrew/bin back as it was.
    brew link nut >/dev/null || true
    fail "the build failed; the released nut is linked again and NUT was not restarted"
  fi
  brew pin nut
fi

if [[ $REVERT == 1 ]]; then
  say "==> brew unpin nut; brew uninstall --force nut; brew install nut"
  brew unpin nut 2>/dev/null || true
  brew uninstall --force nut
  brew install nut || fail "brew install nut failed: NUT is NOT installed now; the daemons keep running until restarted. Re-run this script."
fi

# bootout returns before launchd has finished unloading the job, and a
# bootstrap meanwhile fails with "5: Input/output error" (2026-12-07), so wait
# until launchd no longer knows the job.
wait_unloaded() {
  local label=$1
  for _ in $(seq 1 20); do
    launchctl print "system/${label}" >/dev/null 2>&1 || return 0
    sleep 1
  done
  fail "launchd still has ${label} loaded 20 s after bootout; nothing was started. Check: launchctl print system/${label}"
}
# Start a job, retrying a refusal a few times in case launchd is still settling.
start() {
  local label=$1 plist=$2
  for _ in 1 2 3; do
    sudo launchctl bootstrap system "$plist" && return 0
    launchctl print "system/${label}" >/dev/null 2>&1 && return 0   # loaded after all
    sleep 2
  done
  fail "could not start ${label}: sudo launchctl bootstrap system ${plist}"
}

if [[ $RESTART == 1 ]]; then
  say "==> restarting NUT (sudo)"
  sudo launchctl bootout "system/${DRIVER_LABEL}" 2>/dev/null || true
  # The driver must have let go of the USB device before a new one claims it
  # (scripts/restart-nut-driver.sh).
  for _ in $(seq 1 10); do
    pgrep -f "usbhid-ups -a ${UPS}" >/dev/null || break
    sleep 1
  done
  sudo launchctl bootout "system/${UPSD_LABEL}" 2>/dev/null || true
  wait_unloaded "$DRIVER_LABEL"
  wait_unloaded "$UPSD_LABEL"
  start "$UPSD_LABEL" "$UPSD_PLIST"
  start "$DRIVER_LABEL" "$DRIVER_PLIST"
fi

# ── Verify ─────────────────────────────────────────────────────────────────
say "==> waiting for the driver (up to ${VERIFY_SECS}s)"
status="" waited=0
while (( waited < VERIFY_SECS )); do
  status=$(upsvar ups.status)
  [[ -n "$status" && "$status" != WAIT ]] && break
  sleep 2; waited=$((waited + 2))
done
[[ -n "$status" && "$status" != WAIT ]] \
  || fail "the driver is not answering (ups.status '${status}'). Is the UPS on the USB bus? sudo ./scripts/ups-doctor.sh diagnose"

version=$(upsvar driver.version)
gap=$(upsvar driver.parameter.usb_request_min_gap_us)
say "driver:          ${version}, ups.status ${status}${gap:+, usb_request_min_gap_us = $gap}"
if [[ $MODE == install ]]; then
  [[ "$gap" == "$WANT_GAP" ]] \
    || fail "the driver answers but does not report usb_request_min_gap_us = ${WANT_GAP}: is master older than networkupstools/nut#3814?"
  say "Done: NUT master is running with a ${WANT_GAP} µs request gap. Undo: ./scripts/install-nut-head.sh rollback"
else
  say "Done: back on the released NUT."
fi
