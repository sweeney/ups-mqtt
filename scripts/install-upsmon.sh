#!/usr/bin/env bash
# install-upsmon.sh — configure NUT's upsmon so this host shuts down cleanly
# when its UPS runs flat, and comes back when power does.
#
# On 2026-11-18 the Pi's UPS ran flat and the Pi lost power hard: upsmon
# (nut-monitor) had failed at every boot since it was installed, because
# upsmon.conf had no MONITOR line and upsd.users no user for it — both were
# untouched package defaults (docs/live-tests.md).  This sets them up:
#
#   upsd.users   a user with the upsmon primary role (an existing one is
#                reused; otherwise [upsmon], with a generated password)
#   upsmon.conf  MONITOR <ups>@localhost for that user, in a marked block
#                this script owns, plus POWERDOWNFLAG and SHUTDOWNCMD if the
#                file does not set them already
#   nut.conf     POWEROFF_WAIT (default 120 s; an existing value is kept)
#
# then reloads upsd, enables and restarts nut-monitor, and checks that upsmon
# has logged in to upsd.
#
# What happens on low battery: upsmon shuts the host down.  At the very end
# of the shutdown, filesystems already read-only, NUT's systemd-shutdown hook
# (nutshutdown) tells the UPS to cut its output and restore it when mains is
# back (upsdrvctl shutdown), then sleeps POWEROFF_WAIT and reboots.  So the
# host never stays halted with power on: if mains returned during the
# shutdown, or the UPS ignored the command, it reboots; if mains is still
# off, the UPS dies during the sleep, on clean filesystems.  This is NUT's own
# "power race" handling; nothing here depends on the UPS honouring the
# command.  It has not yet been tried on this UPS: see "Testing it" below.
#
# Usage (on the host, as root; reading /etc/nut needs root even for --check):
#   sudo ./install-upsmon.sh --check     # show what would change; change nothing
#   sudo ./install-upsmon.sh             # apply, after a confirmation prompt
#   sudo ./install-upsmon.sh --yes       # apply without prompting
#   ... --ups NAME           the UPS to monitor (default: the only one in ups.conf)
#   ... --poweroff-wait SECS POWEROFF_WAIT to set (default: keep one already
#                            set, else 120)
# From a checkout: ./deploy.sh --install-upsmon --site NAME [--check]
#
# Safe to re-run: it changes only what differs, and says "up to date"
# otherwise.  Each file it changes is backed up beside it first
# (<file>.bak-install-upsmon-<time>).  The generated password is never
# printed; diffs show <password>.  If upsd stops answering after the reload,
# every file is restored and upsd reloaded again, since ups-mqtt depends on
# it.
#
# Testing it, once installed (needs someone able to reach the host, in case):
#   on mains:  sudo upsmon -c fsd
# The host shuts down; the UPS should cut and restore its output within
# seconds (the router on it too), and if it ignores the command the host
# reboots after POWEROFF_WAIT.  Either way it should be back within a few
# minutes.
#
# Exit codes: 0 up to date (or installed), 1 changes needed (--check) or
# aborted at the prompt, 2 error.
#
# INSTALL_UPSMON_ROOT prefixes every file path so tests can run against a
# fixture tree; INSTALL_UPSMON_TTY=1 lets them answer the prompt from a file;
# INSTALL_UPSMON_SETTLE is how long to wait for upsmon to log in (default
# 15 s).  See scripts/test/install-upsmon_test.sh.
set -euo pipefail

ROOT="${INSTALL_UPSMON_ROOT:-}"
NUT="${ROOT}/etc/nut"
NUT_CONF="${NUT}/nut.conf"
UPS_CONF="${NUT}/ups.conf"
USERS="${NUT}/upsd.users"
UPSMON_CONF="${NUT}/upsmon.conf"
HOOK=""
for h in /usr/lib/systemd/system-shutdown/nutshutdown /lib/systemd/system-shutdown/nutshutdown; do
  [[ -f "${ROOT}${h}" ]] && { HOOK="${ROOT}${h}"; break; }
done
SETTLE="${INSTALL_UPSMON_SETTLE:-15}"
BEGIN="# BEGIN install-upsmon.sh"
END="# END install-upsmon.sh"
DEFAULT_WAIT=120

die() { echo "ERROR: $*" >&2; exit 2; }
say() { echo "==> $*"; }
usage() { sed -n '2,/^set -euo/p' "$0" | grep '^#' | sed 's/^# \{0,1\}//'; }

CHECK=0 YES=0 UPS="" WAIT=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --check|--dry-run) CHECK=1 ;;
    --yes|-y)          YES=1 ;;
    --ups)             [[ $# -ge 2 ]] || die "--ups needs a name"; UPS=$2; shift ;;
    --poweroff-wait)   [[ $# -ge 2 ]] || die "--poweroff-wait needs seconds"; WAIT=$2; shift ;;
    -h|--help)         usage; exit 0 ;;
    *)                 usage >&2; die "unknown argument: $1" ;;
  esac
  shift
done
[[ -z "$WAIT" || "$WAIT" =~ ^[1-9][0-9]*$ ]] || die "--poweroff-wait takes whole seconds: $WAIT"

# ── Preconditions: nothing changes unless all hold ─────────────────────────
if [[ -z "$ROOT" && $EUID -ne 0 ]]; then
  die "needs root, even for --check (/etc/nut is not readable otherwise): run with sudo"
fi
for f in "$NUT_CONF" "$UPS_CONF" "$USERS" "$UPSMON_CONF"; do
  [[ -f "$f" ]] || die "${f#"$ROOT"} not found; is NUT (nut-server, nut-client) installed?"
done

# value FILE KEY: the last active KEY=value in a shell-style file, unquoted.
value() {
  sed -n "s/^[[:space:]]*$2[[:space:]]*=[[:space:]]*//p" "$1" | tail -1 | sed -E 's/^"(.*)"[[:space:]]*$/\1/; s/^'"'"'(.*)'"'"'[[:space:]]*$/\1/; s/[[:space:]]*$//'
}
MODE=$(value "$NUT_CONF" MODE)
case "$MODE" in
  standalone|netserver) ;;
  *) die "nut.conf has MODE=${MODE:-<unset>}; upsmon here needs standalone or netserver (this host runs upsd for its own UPS)" ;;
esac

mapfile -t SECTIONS < <(sed -n 's/^[[:space:]]*\[\([^]]*\)\][[:space:]]*$/\1/p' "$UPS_CONF")
if [[ -z "$UPS" ]]; then
  [[ ${#SECTIONS[@]} -eq 1 ]] || die "ups.conf defines ${#SECTIONS[@]} UPSes (${SECTIONS[*]:-none}); pass --ups NAME"
  UPS=${SECTIONS[0]}
else
  printf '%s\n' "${SECTIONS[@]}" | grep -qxF -- "$UPS" || die "no [$UPS] in ups.conf (it has: ${SECTIONS[*]:-none})"
fi
[[ "$UPS" =~ ^[A-Za-z0-9._-]+$ ]] || die "unexpected UPS name: $UPS"

UPSMON_BIN="" UPSDRVCTL=""
for d in /usr/sbin /sbin; do
  [[ -z "$UPSMON_BIN" && -x "${ROOT}$d/upsmon" ]] && UPSMON_BIN="$d/upsmon"
  [[ -z "$UPSDRVCTL" && -x "${ROOT}$d/upsdrvctl" ]] && UPSDRVCTL="$d/upsdrvctl"
done
[[ -n "$UPSMON_BIN" ]] || die "upsmon not found: install nut-client"
[[ -n "$UPSDRVCTL" ]] || die "upsdrvctl not found: the shutdown hook could not tell the UPS to cycle its output"
[[ -n "$HOOK" ]] || die "NUT's systemd-shutdown hook (nutshutdown) not found: nothing would cycle the UPS or reboot after a shutdown"
grep -q 'POWEROFF_WAIT' "$HOOK" || die "${HOOK#"$ROOT"} does not support POWEROFF_WAIT: the host could stay halted if power returned during a shutdown"

# upsd must already be serving this UPS: upsmon watches it through upsd.
command -v upsc >/dev/null || die "upsc not found"
upsc "${UPS}@localhost" ups.status >/dev/null 2>&1 || die "upsd does not answer for ${UPS}@localhost (upsc ${UPS}@localhost ups.status); fix upsd first"

# A MONITOR line outside our block means someone configured upsmon by hand.
outside() { awk -v b="$BEGIN" -v e="$END" 'index($0, b) == 1 {skip = 1; next} index($0, e) == 1 {skip = 0; next} !skip' "$1"; }
if outside "$UPSMON_CONF" | grep -Eq '^[[:space:]]*MONITOR[[:space:]]'; then
  die "upsmon.conf already has a MONITOR line of its own; configured by hand, so leaving it alone"
fi

# ── Credentials ────────────────────────────────────────────────────────────
# An existing section with the primary (or old "master") role is reused.
read -r USER_NAME USER_PW < <(awk '
  /^[[:space:]]*\[/ { name = $0; gsub(/^[[:space:]]*\[|\][[:space:]]*$/, "", name); pw = ""; role = 0; next }
  /^[[:space:]]*password[[:space:]]*=/ { pw = $0; sub(/^[^=]*=[[:space:]]*/, "", pw); gsub(/^"|"[[:space:]]*$|[[:space:]]+$/, "", pw) }
  /^[[:space:]]*upsmon[[:space:]]+(primary|master)[[:space:]]*$/ { role = 1 }
  role && name != "" && pw != "" && !done { print name, pw; done = 1 }
' "$USERS") || true
NEW_USER=0
if [[ -z "${USER_NAME:-}" ]]; then
  NEW_USER=1
  USER_NAME=upsmon
  grep -Eq '^[[:space:]]*\[upsmon\][[:space:]]*$' "$USERS" && die "upsd.users has an [upsmon] section without the upsmon primary role; fix it by hand"
  if [[ $CHECK == 1 ]]; then
    USER_PW="generated-on-install"
  else
    USER_PW=$(od -An -N24 -tx1 /dev/urandom | tr -d ' \n')
  fi
fi
[[ "$USER_PW" =~ ^[^[:space:]\"]+$ ]] || die "the existing upsmon user's password has spaces or quotes; set a plain one by hand"

# ── Render ─────────────────────────────────────────────────────────────────
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

cp "$USERS" "$WORK/upsd.users"
if [[ $NEW_USER == 1 ]]; then
  cat >> "$WORK/upsd.users" <<EOF

$BEGIN: the user upsmon logs in to upsd as
[upsmon]
	password = ${USER_PW}
	upsmon primary
$END
EOF
fi

{
  outside "$UPSMON_CONF"
  echo "$BEGIN: watch the local UPS; shut this host down on low battery"
  echo "MONITOR ${UPS}@localhost 1 ${USER_NAME} ${USER_PW} primary"
  outside "$UPSMON_CONF" | grep -Eq '^[[:space:]]*POWERDOWNFLAG[[:space:]]' || echo 'POWERDOWNFLAG "/etc/killpower"'
  outside "$UPSMON_CONF" | grep -Eq '^[[:space:]]*SHUTDOWNCMD[[:space:]]' || echo 'SHUTDOWNCMD "/sbin/shutdown -h +0"'
  echo "$END"
} > "$WORK/upsmon.conf"

CURRENT_WAIT=$(value "$NUT_CONF" POWEROFF_WAIT)
[[ -n "$WAIT" ]] || WAIT=${CURRENT_WAIT:-$DEFAULT_WAIT}
if [[ "$CURRENT_WAIT" == "$WAIT" ]]; then
  cp "$NUT_CONF" "$WORK/nut.conf"
elif [[ -n "$CURRENT_WAIT" ]]; then
  sed -E "s/^([[:space:]]*POWEROFF_WAIT[[:space:]]*=).*/\1${WAIT}/" "$NUT_CONF" > "$WORK/nut.conf"
else
  { cat "$NUT_CONF"
    printf '\n%s: after a UPS-initiated shutdown, reboot after this long if power is still on\nPOWEROFF_WAIT=%s\n%s\n' "$BEGIN" "$WAIT" "$END"
  } > "$WORK/nut.conf"
fi

# ── Compare ────────────────────────────────────────────────────────────────
# mask hides the password in what is shown, matching it as a plain string
# (a reused one may hold characters sed would read as a pattern).
mask() {
  PW="$USER_PW" awk '{ s = $0; out = ""
    while ((i = index(s, ENVIRON["PW"])) > 0) { out = out substr(s, 1, i - 1) "<password>"; s = substr(s, i + length(ENVIRON["PW"])) }
    print out s }'
}
CHANGED=()
for name in upsd.users upsmon.conf nut.conf; do
  if ! cmp -s "${NUT}/${name}" "$WORK/${name}"; then
    CHANGED+=("$name")
  fi
done

ACTIVE=$(systemctl is-active nut-monitor 2>/dev/null || true)
ENABLED=$(systemctl is-enabled nut-monitor 2>/dev/null || true)
say "UPS:         ${UPS}@localhost (upsd answers)"
say "upsd user:   ${USER_NAME}$([[ $NEW_USER == 1 ]] && echo " (new)" || echo " (existing, reused)")"
say "nut-monitor: ${ACTIVE:-unknown}, ${ENABLED:-unknown}"
say "POWEROFF_WAIT: ${WAIT} s"

if [[ ${#CHANGED[@]} -eq 0 && "$ACTIVE" == active && "$ENABLED" == enabled ]]; then
  say "up to date — nothing to do"
  exit 0
fi

for name in "${CHANGED[@]}"; do
  echo
  diff -u --label "/etc/nut/${name}" --label "new" "${NUT}/${name}" "$WORK/${name}" | mask || true
done
echo

if [[ $CHECK == 1 ]]; then
  [[ ${#CHANGED[@]} -eq 0 ]] || echo "Would: write ${CHANGED[*]} (backing each up first) and reload upsd"
  echo "Would: enable and restart nut-monitor, then check upsmon logs in to upsd"
  exit 1
fi

# ── Apply ──────────────────────────────────────────────────────────────────
if [[ $YES == 0 && ! -t 0 && -z "${INSTALL_UPSMON_TTY:-}" ]]; then
  die "no terminal to ask for confirmation on; nothing changed. Over ssh, use ssh -t (or pass --yes)"
fi
echo "About to: ${CHANGED[*]:+write ${CHANGED[*]}, reload upsd, }enable and restart nut-monitor."
echo "From then on this host shuts itself down when ${UPS} reports low battery,"
echo "and the UPS is told to cycle its output at the end of that shutdown."
if [[ $YES == 0 ]]; then
  read -r -p "Continue? [y/N] " answer || answer=""
  case "$answer" in
    y|Y|yes|YES) ;;
    *) echo "Aborted; nothing changed."; exit 1 ;;
  esac
fi

STAMP=$(date +%Y%m%d-%H%M%S)
BACKUPS=()
install_file() {   # install_file NAME: put the rendered NAME in place, root:nut 0640
  local name=$1 dst="${NUT}/$1"
  cp -p "$dst" "${dst}.bak-install-upsmon-${STAMP}"
  BACKUPS+=("$name")
  cp "$WORK/$name" "${dst}.new"
  chmod 640 "${dst}.new"
  [[ -n "$ROOT" ]] || chown root:nut "${dst}.new"
  mv -f "${dst}.new" "$dst"
}
restore_all() {
  local name
  for name in "${BACKUPS[@]}"; do
    cp -p "${NUT}/${name}.bak-install-upsmon-${STAMP}" "${NUT}/${name}"
  done
}

for name in "${CHANGED[@]}"; do
  install_file "$name"
  say "wrote /etc/nut/${name} (backup: ${name}.bak-install-upsmon-${STAMP})"
done

if [[ " ${CHANGED[*]} " == *" upsd.users "* ]]; then
  systemctl reload-or-restart nut-server || true
  ok=0
  for _ in 1 2 3 4 5; do
    if upsc "${UPS}@localhost" ups.status >/dev/null 2>&1; then ok=1; break; fi
    sleep 1
  done
  if [[ $ok == 0 ]]; then
    restore_all
    systemctl reload-or-restart nut-server || true
    die "upsd stopped answering after the reload; every file is restored and upsd reloaded. See: journalctl -u nut-server -b"
  fi
  say "upsd reloaded and answering"
fi

systemctl reset-failed nut-monitor 2>/dev/null || true
systemctl enable nut-monitor >/dev/null 2>&1 || die "systemctl enable nut-monitor failed"
systemctl restart nut-monitor || true

# upsmon is working when it is running and logged in to upsd.
for _ in $(seq 1 "$SETTLE"); do
  if [[ "$(systemctl is-active nut-monitor 2>/dev/null || true)" == active ]] &&
     upsc -c "${UPS}@localhost" 2>/dev/null | grep -q .; then
    say "nut-monitor active and logged in to upsd as ${USER_NAME}"
    say "done. To test the shutdown path with someone able to reach this host: sudo upsmon -c fsd"
    exit 0
  fi
  sleep 1
done
echo "ERROR: nut-monitor is $(systemctl is-active nut-monitor 2>/dev/null || true), and upsmon has not logged in to upsd." >&2
echo "       The new configuration is in place (backups beside it). See: journalctl -u nut-monitor -b" >&2
exit 2
