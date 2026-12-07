#!/usr/bin/env bash
# Tests for scripts/install-upsmon.sh.  It runs against a fixture /etc/nut
# (INSTALL_UPSMON_ROOT) modelled on the Pi as found on 2026-11-18: the
# package's default upsmon.conf (POWERDOWNFLAG and SHUTDOWNCMD set, every
# MONITOR example commented out) and upsd.users (no user at all), MODE
# standalone, one UPS.  systemctl and upsc are stubs whose state the tests
# set: whether upsd answers, whether it breaks on reload, whether
# nut-monitor comes up.
#
#   bash scripts/test/install-upsmon_test.sh
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
SCRIPT="$HERE/../install-upsmon.sh"

PASS=0
FAIL=0
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
BIN="$WORK/bin"
STATE="$WORK/state"
mkdir -p "$BIN" "$STATE"

check() {
  local name=$1 cond=$2
  if eval "$cond"; then
    PASS=$((PASS + 1))
  else
    FAIL=$((FAIL + 1))
    echo "FAIL: $name"
    echo "      condition: $cond"
    echo "      exit: $CODE"
    echo "$OUT" | sed 's/^/      | /'
  fi
}

# systemctl: logs every call; is-active/is-enabled answer from $STATE; a
# restart of nut-monitor brings it up unless monitor-fails exists; a reload
# of nut-server breaks upsd if break-on-reload exists.
cat > "$BIN/systemctl" <<EOF
#!/usr/bin/env bash
echo "\$*" >> "$STATE/calls"
case "\$1 \$2" in
  "is-active nut-monitor")  cat "$STATE/active" ;;
  "is-enabled nut-monitor") cat "$STATE/enabled" ;;
  "enable nut-monitor")     echo enabled > "$STATE/enabled" ;;
  "restart nut-monitor")    [[ -e "$STATE/monitor-fails" ]] && echo failed > "$STATE/active" || echo active > "$STATE/active" ;;
  "reload-or-restart nut-server") [[ -e "$STATE/break-on-reload" ]] && touch "$STATE/upsd-down" ;;
esac
exit 0
EOF
# upsc: ups.status while upsd is up; -c lists upsmon's login once it runs.
cat > "$BIN/upsc" <<EOF
#!/usr/bin/env bash
[[ -e "$STATE/upsd-down" ]] && exit 1
if [[ "\$1" == -c ]]; then
  [[ "\$(cat "$STATE/active")" == active ]] && echo 127.0.0.1
  exit 0
fi
echo OL
EOF
chmod +x "$BIN"/*

# A fresh fixture tree, as the package left it.
fixture() {
  rm -rf "$WORK/root" "$WORK/after"
  local r="$WORK/root"
  mkdir -p "$r/etc/nut" "$r/usr/sbin" "$r/usr/lib/systemd/system-shutdown"
  printf '# nut.conf\n# POWEROFF_WAIT=15m\nMODE=standalone\n' > "$r/etc/nut/nut.conf"
  printf '[iplug]\n\tdriver = "riello_usb"\n\tport = "auto"\n' > "$r/etc/nut/ups.conf"
  cat > "$r/etc/nut/upsd.users" <<'EOF'
# upsd.users
# [mon]
#	password = pass
#	upsmon primary
EOF
  cat > "$r/etc/nut/upsmon.conf" <<'EOF'
# upsmon.conf
# MONITOR myups@localhost 1 upsmon pass primary
MINSUPPLIES 1
SHUTDOWNCMD "/sbin/shutdown -h +0"
POLLFREQ 5
POWERDOWNFLAG "/etc/killpower"
FINALDELAY 5
EOF
  printf '#!/bin/sh\n# ... POWEROFF_WAIT ...\n' > "$r/usr/lib/systemd/system-shutdown/nutshutdown"
  printf '#!/bin/sh\n' > "$r/usr/sbin/upsmon"
  printf '#!/bin/sh\n' > "$r/usr/sbin/upsdrvctl"
  chmod +x "$r/usr/sbin/"*
  rm -rf "$WORK/pristine"
  cp -R "$r/etc/nut" "$WORK/pristine"
  rm -f "$STATE"/*
  echo failed > "$STATE/active"
  echo enabled > "$STATE/enabled"
  : > "$STATE/calls"
}
NUT="$WORK/root/etc/nut"

run() {
  set +e
  OUT=$(PATH="$BIN:$PATH" INSTALL_UPSMON_ROOT="$WORK/root" INSTALL_UPSMON_SETTLE=2 \
        bash "$SCRIPT" "$@" 2>&1 < "${STDIN:-/dev/null}")
  CODE=$?
  set -e
  CALLS=$(cat "$STATE/calls")
}
unchanged() { diff -r "$WORK/pristine" "$NUT" >/dev/null; }
# restored: the three files are as they were (backups may sit beside them).
restored() {
  cmp -s "$WORK/pristine/upsd.users" "$NUT/upsd.users" &&
    cmp -s "$WORK/pristine/upsmon.conf" "$NUT/upsmon.conf" &&
    cmp -s "$WORK/pristine/nut.conf" "$NUT/nut.conf"
}
changes_made() { grep -qE '^(enable|restart|reset-failed|reload)' <<<"$CALLS"; }
pw() { sed -n 's/^[[:space:]]*password = //p' "$NUT/upsd.users"; }

# ── arguments ──────────────────────────────────────────────────────────────
fixture
run --help
check "help: usage, exit 0"              '[[ $CODE == 0 && $OUT == *"Usage"* ]]'
run --frob
check "unknown arg: exit 2"              '[[ $CODE == 2 && $OUT == *"unknown argument"* ]]'
run --poweroff-wait 2m
check "wait not in seconds: exit 2"      '[[ $CODE == 2 && $OUT == *"whole seconds"* ]] && unchanged'

# ── --check on the Pi as found ─────────────────────────────────────────────
fixture
run --check
check "check: changes needed, exit 1"    '[[ $CODE == 1 ]]'
check "  …changes nothing"               'unchanged && ! changes_made'
check "  …names UPS, user, state"        '[[ $OUT == *"iplug@localhost"* && $OUT == *"upsmon (new)"* && $OUT == *"nut-monitor: failed, enabled"* ]]'
check "  …shows the MONITOR line"        '[[ $OUT == *"+MONITOR iplug@localhost 1 upsmon <password> primary"* ]]'
check "  …and POWEROFF_WAIT=120"         '[[ $OUT == *"+POWEROFF_WAIT=120"* ]]'
check "  …keeps the file's own flags"    '[[ $OUT != *"+POWERDOWNFLAG"* && $OUT != *"+SHUTDOWNCMD"* ]]'
check "  …says what it would do"         '[[ $OUT == *"Would: write upsd.users upsmon.conf nut.conf"* && $OUT == *"Would: enable and restart nut-monitor"* ]]'
check "  …generates no password"         '[[ $OUT != *"generated-on-install"* ]]'

# ── apply ──────────────────────────────────────────────────────────────────
fixture
run --yes
check "apply: exit 0, logged in"         '[[ $CODE == 0 && $OUT == *"nut-monitor active and logged in to upsd as upsmon"* ]]'
check "  …a primary upsmon user"         '[[ "$(awk "/^\\[upsmon\\]/{f=1} f" "$NUT/upsd.users" | head -3 | tr "\t\n" "_|")" =~ ^\[upsmon\]\|_password\ =\ [0-9a-f]{48}\|_upsmon\ primary\|$ ]]'
check "  …MONITOR with the same password" 'grep -qxF "MONITOR iplug@localhost 1 upsmon $(pw) primary" "$NUT/upsmon.conf"'
check "  …one MONITOR, in the block"     '[[ $(grep -c "^MONITOR" "$NUT/upsmon.conf") == 1 ]] && grep -q "^# BEGIN install-upsmon.sh" "$NUT/upsmon.conf"'
check "  …the rest of upsmon.conf kept"  'grep -qxF "FINALDELAY 5" "$NUT/upsmon.conf" && grep -qxF "# MONITOR myups@localhost 1 upsmon pass primary" "$NUT/upsmon.conf"'
check "  …POWEROFF_WAIT=120"             '[[ $(grep -c "^POWEROFF_WAIT=120$" "$NUT/nut.conf") == 1 ]]'
check "  …password never printed"        '[[ $OUT != *"$(pw)"* ]]'
check "  …files 0640"                    '[[ $(stat -c %a "$NUT/upsmon.conf" 2>/dev/null || stat -f %Lp "$NUT/upsmon.conf") == 640 ]]'
check "  …each backed up first"          '[[ $(ls "$NUT"/*.bak-install-upsmon-* | wc -l) -eq 3 ]] && cmp -s "$WORK/pristine/upsmon.conf" "$(ls "$NUT"/upsmon.conf.bak-*)"'
check "  …upsd reloaded, monitor up"     '[[ $CALLS == *"reload-or-restart nut-server"*"enable nut-monitor"*"restart nut-monitor"* ]]'
# shellcheck disable=SC2034  # read in check conditions
first_pw=$(pw)

# ── again: nothing to do ───────────────────────────────────────────────────
cp -R "$NUT" "$WORK/after"
: > "$STATE/calls"
run --yes
check "rerun: up to date, exit 0"        '[[ $CODE == 0 && $OUT == *"up to date"* ]]'
check "  …touches nothing"               'diff -r "$WORK/after" "$NUT" >/dev/null && ! changes_made'
check "  …reuses the user"               '[[ $OUT == *"upsmon (existing, reused)"* && $(pw) == "$first_pw" ]]'
run --check
check "check when done: exit 0"          '[[ $CODE == 0 && $OUT == *"up to date"* ]]'

# Config right but the service down (say it was stopped): only a restart.
echo inactive > "$STATE/active"; : > "$STATE/calls"
run --yes
check "service down: restarted only"     '[[ $CODE == 0 && $CALLS == *"restart nut-monitor"* && $CALLS != *"reload"* ]] && diff -r "$WORK/after" "$NUT" >/dev/null'

# --poweroff-wait replaces the value; an existing one is otherwise kept.
run --yes --poweroff-wait 300
check "new wait: replaced in place"      '[[ $CODE == 0 && $(grep -c "^POWEROFF_WAIT=" "$NUT/nut.conf") == 1 ]] && grep -qx "POWEROFF_WAIT=300" "$NUT/nut.conf"'
run --check
check "  …then kept"                     '[[ $CODE == 0 && $OUT == *"POWEROFF_WAIT: 300 s"* ]]'

# ── an existing primary user is reused ─────────────────────────────────────
fixture
printf '[monuser]\n\tpassword = "s3cr/t&x"\n\tupsmon primary\n' >> "$NUT/upsd.users"
cp "$NUT/upsd.users" "$WORK/users-before"
run --yes
check "existing user: reused"            '[[ $CODE == 0 && $OUT == *"monuser (existing, reused)"* ]] && ! grep -q "^\[upsmon\]" "$NUT/upsd.users"'
check "  …in MONITOR"                    'grep -qxF "MONITOR iplug@localhost 1 monuser s3cr/t&x primary" "$NUT/upsmon.conf"'
check "  …upsd.users untouched"          'cmp -s "$WORK/users-before" "$NUT/upsd.users" && [[ $(ls "$NUT"/upsd.users.bak-* 2>/dev/null | wc -l) -eq 0 ]]'
check "  …no reload needed"              '[[ $CALLS != *"reload"* ]]'
check "  …odd password still masked"     '[[ $OUT != *"s3cr/t&x"* ]]'

# ── refusals: nothing changes ──────────────────────────────────────────────
fixture
echo "MONITOR other@localhost 1 u p primary" >> "$NUT/upsmon.conf"; cp "$NUT/upsmon.conf" "$WORK/pristine/"
run --yes
check "hand-made MONITOR: refused"       '[[ $CODE == 2 && $OUT == *"configured by hand"* ]] && unchanged && ! changes_made'

fixture
sed -i.x 's/^MODE=.*/MODE=none/' "$NUT/nut.conf"; rm -f "$NUT/nut.conf.x"; cp "$NUT/nut.conf" "$WORK/pristine/"
run --yes
check "MODE=none: refused"               '[[ $CODE == 2 && $OUT == *"MODE=none"* ]] && unchanged'

fixture
printf '[other]\n\tdriver = "dummy-ups"\n' >> "$NUT/ups.conf"; cp "$NUT/ups.conf" "$WORK/pristine/"
run --yes
check "two UPSes: asks which"            '[[ $CODE == 2 && $OUT == *"pass --ups NAME"* ]] && unchanged'
run --yes --ups iplug
check "  …--ups picks one"               '[[ $CODE == 0 ]] && grep -q "^MONITOR iplug@localhost" "$NUT/upsmon.conf"'
fixture
run --yes --ups nosuch
check "unknown --ups: refused"           '[[ $CODE == 2 && $OUT == *"no [nosuch]"* ]] && unchanged'

fixture
printf '#!/bin/sh\n# an old hook\n' > "$WORK/root/usr/lib/systemd/system-shutdown/nutshutdown"
run --yes
check "no POWEROFF_WAIT support: refused" '[[ $CODE == 2 && $OUT == *"could stay halted"* ]] && unchanged'

fixture
touch "$STATE/upsd-down"
run --yes
check "upsd not answering: refused"      '[[ $CODE == 2 && $OUT == *"fix upsd first"* ]] && unchanged && ! changes_made'

fixture
printf '[upsmon]\n\tpassword = x\n\tactions = SET\n' >> "$NUT/upsd.users"; cp "$NUT/upsd.users" "$WORK/pristine/"
run --yes
check "[upsmon] without the role: refused" '[[ $CODE == 2 && $OUT == *"without the upsmon primary role"* ]] && unchanged'

fixture
rm "$NUT/upsmon.conf"; rm "$WORK/pristine/upsmon.conf"
run --check
check "missing file: refused"            '[[ $CODE == 2 && $OUT == *"upsmon.conf not found"* ]]'

# ── the prompt ─────────────────────────────────────────────────────────────
fixture
run
check "no terminal, no --yes: refused"   '[[ $CODE == 2 && $OUT == *"no terminal"* ]] && unchanged && ! changes_made'
echo n > "$WORK/no"
STDIN="$WORK/no" INSTALL_UPSMON_TTY=1 run
check "answered no: aborted, exit 1"     '[[ $CODE == 1 && $OUT == *"Aborted"* ]] && unchanged && ! changes_made'
echo y > "$WORK/yes"
export INSTALL_UPSMON_TTY=1
STDIN="$WORK/yes" run
unset INSTALL_UPSMON_TTY
check "answered yes: applied"            '[[ $CODE == 0 && $OUT == *"logged in"* ]]'

# ── failures after changing things ─────────────────────────────────────────
# upsd must keep answering: ups-mqtt reads the UPS through it.
fixture
touch "$STATE/break-on-reload"
run --yes
check "upsd breaks on reload: exit 2"    '[[ $CODE == 2 && $OUT == *"every file is restored"* ]]'
check "  …every file restored"           'restored'
check "  …and upsd reloaded again"       '[[ $(grep -c "reload-or-restart nut-server" <<<"$CALLS") == 2 ]]'
check "  …nut-monitor not started"       '[[ $CALLS != *"restart nut-monitor"* ]]'

fixture
touch "$STATE/monitor-fails"
run --yes
check "monitor won't start: exit 2"      '[[ $CODE == 2 && $OUT == *"has not logged in"* && $OUT == *"journalctl -u nut-monitor"* ]]'

bash -n "$SCRIPT" && PASS=$((PASS + 1)) || { FAIL=$((FAIL + 1)); echo "FAIL: parses"; }
echo "install-upsmon: $PASS passed, $FAIL failed"
[[ $FAIL == 0 ]]
