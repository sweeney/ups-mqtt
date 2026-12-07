#!/usr/bin/env bash
# Tests for install-nut-head.sh.  It drives Homebrew, launchd and a real UPS,
# so these run it with stand-ins on PATH for brew, git, upsc, launchctl,
# sudo, pgrep, uname, id and sleep.  The stand-ins keep their state in files
# ($ST): which nut is installed, and what the running driver reports, which a
# launchctl bootstrap of the driver changes to match the installed nut, as the
# real restart would.  Every call is appended to $ST/calls, so a test can
# check what was changed and in what order.
#
#   bash scripts/test/install-nut-head_test.sh
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
SCRIPT="$HERE/../install-nut-head.sh"

PASS=0
FAIL=0
check() {
  if eval "$2"; then PASS=$((PASS + 1)); else FAIL=$((FAIL + 1)); echo "FAIL: $1"; echo "$OUT" | sed 's/^/    /'; fi
}

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
BIN="$TMP/bin"
mkdir -p "$BIN"

cat > "$BIN/brew" <<'EOF'
#!/usr/bin/env bash
echo "brew $*" >> "$ST/calls"
case "$*" in
  "list --versions nut")    [ -s "$ST/nut" ] && echo "nut $(cat "$ST/nut")"; exit 0 ;;
  "list --versions libusb") echo "libusb $(cat "$ST/libusb")" ;;
  "outdated --quiet libusb") [ "$(cat "$ST/libusb")" = 1.0.29 ] && { echo libusb; exit 1; }; exit 0 ;;
  "upgrade libusb")         echo 1.0.30 > "$ST/libusb" ;;
  "unlink nut"|"link nut"|"pin nut"|"unpin nut") ;;
  "install --HEAD nut")     [ -n "${FAKE_BUILD_FAILS:-}" ] && exit 1; echo "2.8.5 HEAD-b3808a0" > "$ST/nut" ;;
  "uninstall --force nut")  : > "$ST/nut" ;;
  "install nut")            echo 2.8.5 > "$ST/nut" ;;
  *) echo "unexpected: brew $*" >&2; exit 99 ;;
esac
EOF
cat > "$BIN/upsc" <<'EOF'
#!/usr/bin/env bash
[ -f "$ST/driver" ] || exit 1
v=$(grep "^$2: " "$ST/driver" | sed "s/^$2: //") || exit 1
[ -n "$v" ] && echo "$v"
EOF
# launchd: a job is loaded while $ST/loaded.<label> exists.  bootout unloads
# it only after FAKE_UNLOAD_POLLS more `print`s (unloading is asynchronous),
# and bootstrap of a job still loaded fails with 5, as the real one did on
# 2026-12-07.  FAKE_EIO_ONCE makes the first bootstrap fail regardless.
cat > "$BIN/launchctl" <<'EOF'
#!/usr/bin/env bash
case "$1" in
  print)
    label=${2#system/}
    f="$ST/loaded.$label"
    [ -f "$f" ] || exit 113
    n=$(cat "$f")
    if [ -n "$n" ]; then
      if [ "$n" -le 0 ]; then rm -f "$f"; exit 113; fi
      echo $((n - 1)) > "$f"
    fi
    exit 0 ;;
  bootout)
    label=${2#system/}
    echo "launchctl $*" >> "$ST/calls"
    [ -f "$ST/loaded.$label" ] && echo "${FAKE_UNLOAD_POLLS:-0}" > "$ST/loaded.$label"
    exit 0 ;;
  bootstrap)
    echo "launchctl $*" >> "$ST/calls"
    label=$(basename "$3" .plist)
    if [ -n "${FAKE_EIO_ONCE:-}" ] && [ ! -f "$ST/eio-done" ]; then
      touch "$ST/eio-done"; echo "Bootstrap failed: 5: Input/output error" >&2; exit 5
    fi
    if [ -f "$ST/loaded.$label" ]; then echo "Bootstrap failed: 5: Input/output error" >&2; exit 5; fi
    : > "$ST/loaded.$label" ;;
esac
if [ "$1" = bootstrap ] && [[ "$3" == *usbhid-ups* ]]; then
  [ -n "${FAKE_DRIVER_DOWN:-}" ] && { rm -f "$ST/driver"; exit 0; }
  if grep -q HEAD "$ST/nut" && [ -z "${FAKE_NO_GAP:-}" ]; then
    printf 'driver.version: 2.8.5.1234-1234+gb3808a0\nups.status: OL\ndriver.parameter.usb_request_min_gap_us: 100\n' > "$ST/driver"
  else
    printf 'driver.version: 2.8.5\nups.status: OL\n' > "$ST/driver"
  fi
fi
exit 0
EOF
cat > "$BIN/sudo" <<'EOF'
#!/usr/bin/env bash
echo "sudo $1" >> "$ST/calls"
exec "$@"
EOF
cat > "$BIN/git" <<'EOF'
#!/usr/bin/env bash
echo "b3808a0607deadbeef	refs/heads/master"
EOF
printf '#!/usr/bin/env bash\nexit 1\n' > "$BIN/pgrep"
printf '#!/usr/bin/env bash\necho "${FAKE_UNAME:-Darwin}"\n' > "$BIN/uname"
printf '#!/usr/bin/env bash\necho "${FAKE_UID:-501}"\n' > "$BIN/id"
printf '#!/usr/bin/env bash\nexit 0\n' > "$BIN/sleep"
chmod +x "$BIN"/*

LD="$TMP/LaunchDaemons"
mkdir -p "$LD"
touch "$LD/org.nut.usbhid-ups-cyberpower.plist" "$LD/org.nut.upsd.plist"

# fresh <nut versions> <libusb> <driver state: old|head|head-nogap|none>
fresh() {
  ST="$TMP/st.$RANDOM$RANDOM"
  mkdir -p "$ST"
  : > "$ST/calls"
  echo "$1" > "$ST/nut"
  echo "$2" > "$ST/libusb"
  : > "$ST/loaded.org.nut.upsd"
  : > "$ST/loaded.org.nut.usbhid-ups-cyberpower"
  case "$3" in
    old)  printf 'driver.version: 2.8.5\nups.status: OL\n' > "$ST/driver" ;;
    head) printf 'driver.version: 2.8.5.1234-1234+gb3808a0\nups.status: OL\ndriver.parameter.usb_request_min_gap_us: 100\n' > "$ST/driver" ;;
    none) ;;
  esac
  export ST
}

# run [env assignments…] -- [args…]: sets OUT and RC.
run() {
  local envs=()
  while [ $# -gt 0 ] && [ "$1" != -- ]; do envs+=("$1"); shift; done
  [ "${1:-}" = -- ] && shift
  set +e
  OUT=$(env PATH="$BIN:$PATH" NUT_LAUNCHD_DIR="$LD" NUT_VERIFY_SECS=4 ${envs[@]+"${envs[@]}"} \
        bash "$SCRIPT" "$@" 2>&1 </dev/null)
  RC=$?
  set -e
}
calls()    { cat "$ST/calls"; }
changed()  { grep -E 'brew (upgrade|unlink|link|install|uninstall|pin|unpin)|launchctl|sudo' "$ST/calls"; }
line_of()  { grep -n -F -- "$1" "$ST/calls" | head -1 | cut -d: -f1; }

check "parses" 'bash -n "$SCRIPT"'

# ── Preconditions ──
fresh 2.8.5 1.0.29 old
run FAKE_UID=0 -- --check
check "refuses root (exit 2)"                     '[ "$RC" -eq 2 ] && grep -q "not root" <<<"$OUT"'
run FAKE_UNAME=Linux -- --check
check "refuses Linux (exit 2)"                    '[ "$RC" -eq 2 ] && grep -q "macOS host" <<<"$OUT"'
run NUT_LAUNCHD_DIR="$TMP/nowhere" -- --check
check "needs the driver LaunchDaemon (exit 2)"    '[ "$RC" -eq 2 ] && grep -q "org.nut.usbhid-ups-cyberpower.plist" <<<"$OUT"'
fresh "" 1.0.29 old
run -- --check
check "needs nut from Homebrew (exit 2)"          '[ "$RC" -eq 2 ] && grep -q "not installed with Homebrew" <<<"$OUT"'
run -- --bogus
check "rejects an unknown argument (exit 2)"      '[ "$RC" -eq 2 ] && grep -q "unknown argument" <<<"$OUT"'

# ── --check ──
fresh 2.8.5 1.0.29 old
run -- --check
check "check: exit 1, work to do"                 '[ "$RC" -eq 1 ]'
check "check: shows the plan"                     'grep -q "brew install --HEAD nut" <<<"$OUT" && grep -q "brew upgrade libusb" <<<"$OUT" && grep -q "restart NUT" <<<"$OUT"'
check "check: names upstream master"              'grep -q "NUT master:      b3808a0607" <<<"$OUT"'
check "check: changes nothing"                    '! changed'

# ── Install ──
fresh 2.8.5 1.0.29 old
run -- --yes
check "install: exit 0"                           '[ "$RC" -eq 0 ]'
check "install: reports the gap"                  'grep -q "usb_request_min_gap_us = 100" <<<"$OUT" && grep -q "^Done: NUT master" <<<"$OUT"'
check "install: libusb upgraded first"            '[ "$(line_of "brew upgrade libusb")" -lt "$(line_of "brew unlink nut")" ]'
check "install: unlink, build, pin, in order"     '[ "$(line_of "brew unlink nut")" -lt "$(line_of "brew install --HEAD nut")" ] && [ "$(line_of "brew install --HEAD nut")" -lt "$(line_of "brew pin nut")" ]'
check "install: restarts after the build"         '[ "$(line_of "brew pin nut")" -lt "$(line_of "launchctl bootout system/org.nut.usbhid-ups-cyberpower")" ]'
check "install: driver stopped before upsd, started after" \
  '[ "$(line_of "launchctl bootout system/org.nut.usbhid-ups-cyberpower")" -lt "$(line_of "launchctl bootout system/org.nut.upsd")" ] && [ "$(line_of "launchctl bootstrap system $LD/org.nut.upsd.plist")" -lt "$(line_of "launchctl bootstrap system $LD/org.nut.usbhid-ups-cyberpower.plist")" ]'
check "install: launchctl only through sudo"      '[ "$(grep -c "^sudo launchctl" "$ST/calls")" -eq "$(grep -c "^launchctl" "$ST/calls")" ]'

fresh 2.8.5 1.0.30 old
run -- --yes
check "current libusb is left alone"              '[ "$RC" -eq 0 ] && ! grep -q "brew upgrade" "$ST/calls"'

# ── Idempotence ──
fresh "2.8.5 HEAD-b3808a0" 1.0.30 head
run -- --yes
check "done already: exit 0, nothing to do"       '[ "$RC" -eq 0 ] && grep -q "nothing to do" <<<"$OUT"'
check "done already: changes nothing"             '! changed'
run -- --check
check "done already: --check exits 0"             '[ "$RC" -eq 0 ]'

fresh "2.8.5 HEAD-b3808a0" 1.0.30 old
run -- --yes
check "built but old driver running: only restarts" '[ "$RC" -eq 0 ] && ! grep -q "brew install" "$ST/calls" && grep -q "launchctl bootstrap" "$ST/calls"'

# ── Failures ──
fresh 2.8.5 1.0.30 old
run FAKE_BUILD_FAILS=1 -- --yes
check "build fails: exit 1"                       '[ "$RC" -eq 1 ] && grep -q "build failed" <<<"$OUT"'
check "build fails: old nut linked again"         'grep -q "brew link nut" "$ST/calls"'
check "build fails: NUT not restarted, not pinned" '! grep -q launchctl "$ST/calls" && ! grep -q "brew pin" "$ST/calls"'

# The failure of 2026-12-07: unloading takes a while after bootout.
fresh 2.8.5 1.0.30 old
run FAKE_UNLOAD_POLLS=3 -- --yes
check "slow unload: waits, then starts (exit 0)"  '[ "$RC" -eq 0 ] && grep -q "usb_request_min_gap_us = 100" <<<"$OUT"'
check "slow unload: each job started once"        '[ "$(grep -c "launchctl bootstrap" "$ST/calls")" -eq 2 ]'

fresh 2.8.5 1.0.30 old
run FAKE_EIO_ONCE=1 -- --yes
check "bootstrap refused once: retried (exit 0)"  '[ "$RC" -eq 0 ] && [ "$(grep -c "launchctl bootstrap system $LD/org.nut.upsd.plist" "$ST/calls")" -eq 2 ]'

fresh 2.8.5 1.0.30 old
run FAKE_UNLOAD_POLLS=99 -- --yes
check "never unloads: exit 1, starts nothing"     '[ "$RC" -eq 1 ] && grep -q "still has org.nut.usbhid-ups-cyberpower loaded" <<<"$OUT" && ! grep -q "launchctl bootstrap" "$ST/calls"'

# Where 2026-12-07 left it: master built, both jobs unloaded, NUT down.
fresh "2.8.5 HEAD-b3808a0" 1.0.30 none
rm -f "$ST"/loaded.*
run -- --yes
check "jobs unloaded, NUT down: starts both (exit 0)" '[ "$RC" -eq 0 ] && grep -q "usb_request_min_gap_us = 100" <<<"$OUT" && ! grep -q "brew install" "$ST/calls"'

fresh 2.8.5 1.0.30 old
run FAKE_NO_GAP=1 -- --yes
check "no gap reported: exit 1, says so"          '[ "$RC" -eq 1 ] && grep -q "does not report usb_request_min_gap_us = 100" <<<"$OUT"'

fresh 2.8.5 1.0.30 old
run FAKE_DRIVER_DOWN=1 -- --yes
check "driver not answering: exit 1, points at ups-doctor" '[ "$RC" -eq 1 ] && grep -q "ups-doctor" <<<"$OUT"'

# ── Confirmation ──
fresh 2.8.5 1.0.30 old
run --
check "no terminal and no --yes: refuses (exit 2)" '[ "$RC" -eq 2 ] && grep -q "pass --yes" <<<"$OUT" && ! changed'
set +e
OUT=$(echo n | env PATH="$BIN:$PATH" NUT_LAUNCHD_DIR="$LD" INSTALL_NUT_HEAD_TTY=1 bash "$SCRIPT" 2>&1); RC=$?
set -e
check "answering no: aborts, changes nothing"     '[ "$RC" -eq 1 ] && grep -q "Aborted; nothing changed" <<<"$OUT" && ! changed'
set +e
OUT=$(echo y | env PATH="$BIN:$PATH" NUT_LAUNCHD_DIR="$LD" NUT_VERIFY_SECS=4 INSTALL_NUT_HEAD_TTY=1 bash "$SCRIPT" 2>&1); RC=$?
set -e
check "answering yes: installs"                   '[ "$RC" -eq 0 ] && grep -q "brew install --HEAD nut" "$ST/calls"'

# ── Rollback ──
fresh "2.8.5 HEAD-b3808a0" 1.0.30 head
run -- rollback --check
check "rollback check: exit 1, plan, no changes"  '[ "$RC" -eq 1 ] && grep -q "brew install nut (the released bottle)" <<<"$OUT" && ! changed'
run -- rollback --yes
check "rollback: exit 0, released driver"         '[ "$RC" -eq 0 ] && grep -q "back on the released NUT" <<<"$OUT" && grep -q "driver:          2.8.5," <<<"$OUT"'
check "rollback: unpin, uninstall, install, restart in order" \
  '[ "$(line_of "brew unpin nut")" -lt "$(line_of "brew uninstall --force nut")" ] && [ "$(line_of "brew uninstall --force nut")" -lt "$(line_of "brew install nut")" ] && [ "$(line_of "brew install nut")" -lt "$(line_of "launchctl bootstrap")" ]'

fresh 2.8.5 1.0.30 old
run -- rollback --yes
check "rollback on a release: nothing to do"      '[ "$RC" -eq 0 ] && grep -q "nothing to roll back" <<<"$OUT" && ! changed'

echo "install-nut-head: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
