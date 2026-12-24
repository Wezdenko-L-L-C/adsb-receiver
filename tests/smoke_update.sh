#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
#
# tests/smoke_update.sh: a sandbox smoke test of setup/update.sh and setup/bootstrap.sh, run end to
# end without root. The real scripts are copied into a temporary directory with sed, which remaps
# their fixed paths (/opt, /var/lib, /var/log, /run and /etc's adsb-receiver directories, and the
# clone URL, and the lock holder's /proc/<PID>/cgroup, which becomes one file the window cases
# write) into that directory and neuters the root checks, the root ownership of what they
# install, dpkg and the 5-second reboot countdown. Every remap is asserted before anything runs:
# the sandbox form must be in the copy and the original must not, so a reformatted line in either
# script stops the suite by name instead of reaching the real paths. A throwaway git
# repository stands in for the project, with fake steps and foundation scripts that print what
# they were run with and fail, sleep or hold the recording lock on cue. systemctl is a stub on
# PATH, so nothing is enabled and nothing reboots; it logs every call, and plays the maintenance window
# for the W cases and the HU cases (where its window start runs the sandbox's update.sh). The HU
# cases also run bin/adsb-at-home and bin/adsb-home-update, remapped the same way, against a stub
# nmcli. Each case prints PASS or FAIL, and the exit
# status is the verdict: 0 only if every case passed and exactly EXPECTED_CHECKS cases ran.
# It refuses to run as root: it is for the workstation and CI, never a rig.
#
# Run: bash tests/smoke_update.sh    (SMOKE_KEEP=1 keeps the sandbox and prints where it is)
# Needs: bash, git, python3 with PyYAML, flock and setsid (util-linux), coreutils.
# Wall-clock heavy for its size: the signal cases wait for a step to start sleeping and the lock
# cases sleep, so a run mostly idles (about 30 s on the author's machine before the W cases, which
# add one 5 s poll of bootstrap.sh's wait; not re-timed since).
set -uo pipefail
# The number of check cases a full run makes. Bump it when cases are added or removed: a run that
# makes fewer (a section skipped by an early return, a wait loop that timed out) fails.
readonly EXPECTED_CHECKS=340
((EUID != 0)) || { echo "refusing to run as root: the sandbox remaps real system paths by sed"; exit 1; }
# The sandbox is not under systemd; update.sh adds a <N> journal prefix to its marker line when it is.
unset INVOCATION_ID
REAL=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
SB=$(mktemp -d) || { echo "mktemp failed"; exit 1; }
[[ -n $SB && -d $SB ]] || { echo "mktemp gave no sandbox directory: '$SB'"; exit 1; }
cleanup() { if [[ ${SMOKE_KEEP:-} == 1 ]]; then echo "sandbox kept: $SB"; else rm -rf "${SB:?}"; fi; }
trap cleanup EXIT
mkdir -p "$SB"/{opt,var,log,run,etc,src,bin,home}; chmod 0755 "$SB/home"
NPASS=0 NFAIL=0
ok()   { echo "PASS: $*"; NPASS=$((NPASS+1)); }
bad()  { echo "FAIL: $*"; NFAIL=$((NFAIL+1)); }
check() { local d=$1; shift; if "$@"; then ok "$d"; else bad "$d"; fi; }

# Both scripts name the recording lock's holder by its PID's cgroup. In the sandbox that is one file,
# $SB/cgroup, which the window cases write (a process here has no adsb-writer.service cgroup); with
# no file, no unit is named, as for a holder outside any unit.
remap_update() {
  sed -e "s#/opt/adsb-receiver#$SB/opt#; s#^readonly STATE=/var/lib/adsb-receiver#readonly STATE=$SB/var#; s#/var/log/adsb-receiver#$SB/log#; s#^readonly RUN_DIR=/run/adsb-receiver#readonly RUN_DIR=$SB/run#; s#^readonly HOME_DIR=/run/adsb-home-update#readonly HOME_DIR=$SB/home#; s#/etc/adsb-receiver/station.yml#$SB/etc/station.yml#" \
      -e 's#((EUID == 0)) || {#true || {#' -e 's#^  DEBIAN_FRONTEND=noninteractive dpkg --configure -a \\#  true \\#' \
      -e 's#install -m 0600 -o root -g root #install -m 0600 #' \
      -e "s#^readonly SEC_DIR=/etc/adsb-receiver/security#readonly SEC_DIR=$SB/etc/security#" \
      -e "s#^readonly BOOT_DIR=/boot#readonly BOOT_DIR=$SB/boot#" \
      -e "s#\"/proc/\\\$pid/cgroup\"#\"$SB/cgroup\"#" "${UPD_SRC:-$REAL/setup/update.sh}"
}
remap_bootstrap() {
  sed -e "s#local base=/opt/adsb-receiver#local base=$SB/opt#" \
      -e "s#\"/proc/\\\$pid/cgroup\"#\"$SB/cgroup\"#" \
      -e "s#local url=https://github.com/[^ ]*#local url=$SB/src/origin.git#" \
      -e 's#if ((EUID != 0)); then#if false; then#' -e 's#^  sleep 5$#  sleep 0#' \
      -e 's#install -d -m 0755 -o root -g root #install -d -m 0755 #' \
      -e 's#\[\[ \$s == "install ok installed" \]\] || missing+=#true || missing+=#' \
      -e "s#^readonly CLOCK_PREFLIGHT=/usr/local/bin/clock-preflight#readonly CLOCK_PREFLIGHT=$SB/clock-preflight#" \
      "$REAL/setup/bootstrap.sh"
}
U=$SB/update.sh; remap_update >"$U"
B=$SB/bootstrap.sh; remap_bootstrap >"$B"
# <file> then triples of <remap> <sandbox form, must be present> <original, must be absent>,
# all fixed strings. One failing remap names itself and stops the suite.
assert_remaps() {
  local f=$1; shift
  while (($# >= 3)); do
    if ! grep -qF -- "$2" "$f" || grep -qF -- "$3" "$f"; then
      echo "remap failed in ${f##*/}: $1 (want '$2' present and '$3' absent)"; exit 1
    fi
    shift 3
  done
}
# shellcheck disable=SC2016  # $pid is update.sh's text, matched literally
assert_remaps "$U" \
  "BASE"          "readonly BASE=$SB/opt"              "readonly BASE=/opt/adsb-receiver" \
  "STATE"         "readonly STATE=$SB/var"             "readonly STATE=/var/lib/adsb-receiver" \
  "LOG_ROOT"      "readonly LOG_ROOT=$SB/log"          "/var/log/adsb-receiver" \
  "RUN_DIR"       "readonly RUN_DIR=$SB/run"           "readonly RUN_DIR=/run/adsb-receiver" \
  "HOME_DIR"      "readonly HOME_DIR=$SB/home"         "readonly HOME_DIR=/run/adsb-home-update" \
  "ETC_YML"       "readonly ETC_YML=$SB/etc/station.yml" "/etc/adsb-receiver/station.yml" \
  "root check"    "true || {"                          "((EUID == 0))" \
  "dpkg"          "  true \\"                          "DEBIAN_FRONTEND=noninteractive dpkg --configure -a" \
  "root install"  "install -m 0600 \""                 "install -m 0600 -o root -g root" \
  "cgroup"        "\"$SB/cgroup\""                     '"/proc/$pid/cgroup"' \
  "SEC_DIR"       "readonly SEC_DIR=$SB/etc/security"  "readonly SEC_DIR=/etc/adsb-receiver/security" \
  "BOOT_DIR"      "readonly BOOT_DIR=$SB/boot"         "readonly BOOT_DIR=/boot"
# shellcheck disable=SC2016  # $s and $pid are bootstrap.sh's text, matched literally
assert_remaps "$B" \
  "cgroup"        "\"$SB/cgroup\""                     '"/proc/$pid/cgroup"' \
  "base"          "local base=$SB/opt"                 "local base=/opt/adsb-receiver" \
  "clone url"     "local url=$SB/src/origin.git"       "local url=https://github.com/" \
  "root check"    "if false; then"                     "EUID != 0" \
  "reboot sleep"  "  sleep 0"                          "sleep 5" \
  "root install"  "install -d -m 0755 \""              "install -d -m 0755 -o root -g root" \
  "dpkg-query"    "true || missing+="                  '[[ $s == "install ok installed" ]]' \
  "clock check"   "readonly CLOCK_PREFLIGHT=$SB/clock-preflight" "readonly CLOCK_PREFLIGHT=/usr/local/bin/clock-preflight"

# Every call is appended to systemctl.log, so a case can read the order of them. The maintenance window
# (the W cases): its LoadState is the file window-load's (not-found without it); adsb-update's
# ActiveState is update-states' first line, one line per call, then inactive, and its queued jobs
# (list-jobs) are update-jobs' first line, one per call, then none; starting the window fails if
# window-start-fails exists, and otherwise makes it active (window-active, until a stop) and kills
# the process group in writer.pid, as its Conflicts= stops the writer, and waits for the lock.
# For the HU cases adsb-update.service is a small model: run_update gives it a new InvocationID
# (upd-inv), reads activating, runs the sandbox's update.sh, records its exit (ExecMainStatus,
# upd-exit) and ends inactive or failed (upd-state, which then wins over update-states). The
# window's start runs it before returning (window-runs-update), or 2 s after returning, in the
# background (window-async-update: the start returns before the dispatch). The opener's own unit
# reads activating while opener-active exists; the opener timer's LoadState is home-timer-load's.
cat >"$SB/bin/systemctl" <<EOF
#!/usr/bin/env bash
echo "\$*" >>"$SB/systemctl.log"
run_update() {
  echo "inv-\$RANDOM\$RANDOM" >"$SB/upd-inv"; echo activating >"$SB/upd-state"
  rc=0; bash "$SB/update.sh" >"$SB/window-update.out" 2>&1 || rc=\$?
  [[ -s "$SB/upd-force" ]] && rc=\$(cat "$SB/upd-force")   # HU16: the unit's exit, forced
  echo "\$rc" >"$SB/upd-exit"
  if ((rc == 0)); then echo inactive; else echo failed; fi >"$SB/upd-state"
}
case "\$1 \${2:-}" in
  "is-active adsb-home-update.service")
    if [[ -e "$SB/opener-active" ]]; then echo activating; else echo inactive; exit 3; fi ;;
  "is-enabled adsb-update.timer") cat "$SB/timer-state" 2>/dev/null || echo disabled ;;
  "is-enabled "*) echo disabled; exit 1 ;;
  "is-active adsb-pull-window.service"|"is-active adsb-maintenance-window.service")
    if [[ -e "$SB/window-active" ]]; then echo active; else echo inactive; exit 3; fi ;;
  "is-active adsb-update.service")
    if [[ -e "$SB/update-active" ]]; then echo activating; else echo inactive; exit 3; fi ;;
  "is-active adsb-writer.service")
    if [[ -e "$SB/writer-active" ]]; then echo active; else echo inactive; exit 3; fi ;;
  "is-active "*) echo inactive; exit 3 ;;
  "list-jobs --no-legend")
    if [[ -s "$SB/update-jobs" ]]; then head -n1 "$SB/update-jobs"; sed -i 1d "$SB/update-jobs"; fi ;;
  "stop adsb-pull-window.service"|"stop adsb-maintenance-window.service")
    rm -f "$SB/window-active"
    # The window's ExecStopPost= starting the writer, which takes the lock again (writer-returns).
    if [[ -e "$SB/writer-returns" ]]; then
      printf '0::/system.slice/adsb-writer.service\n' >"$SB/cgroup"
      setsid bash -c 'echo \$\$ >"\$1"; exec flock "\$2" sleep 60' _ "$SB/writer.pid" "$SB/run/recording.lock" </dev/null >/dev/null 2>&1 &
    fi ;;
  "reboot "*) echo "FAKE REBOOT"; exit 0 ;;
  "show -p")
    # TS: step 70's one-call snapshot of the opener timer (-p SubState -p ActiveState ...). It
    # fails while ts-show-fails exists; otherwise it pops the first snapshot of ts-snaps (each
    # ends with a "---" line), then repeats ts-snap-default.
    if [[ "\$3 \${5:-}" == "SubState ActiveState" ]]; then
      [[ -e "$SB/ts-show-fails" ]] && { echo "Failed to connect to bus (stub)" >&2; exit 1; }
      if [[ -s "$SB/ts-snaps" ]]; then
        sed '/^---\$/,\$d' "$SB/ts-snaps"; sed -i '1,/^---\$/d' "$SB/ts-snaps"
      else
        cat "$SB/ts-snap-default" 2>/dev/null
      fi
      exit 0
    fi
    case "\$3 \${5:-}" in
      "LoadState adsb-pull-window.service") cat "$SB/window-load" 2>/dev/null || echo not-found ;;
      "LoadState adsb-home-update.timer") cat "$SB/home-timer-load" 2>/dev/null || echo not-found ;;
      "InvocationID adsb-update.service") cat "$SB/upd-inv" 2>/dev/null || echo ;;
      "ExecMainStatus adsb-update.service") cat "$SB/upd-exit" 2>/dev/null || echo 0 ;;
      "ActiveState adsb-update.service")
        if [[ -s "$SB/upd-state" ]]; then cat "$SB/upd-state"
        elif [[ -s "$SB/update-states" ]]; then head -n1 "$SB/update-states"; sed -i 1d "$SB/update-states"; else echo inactive; fi ;;
    esac ;;
  "start adsb-pull-window.service"|"start adsb-maintenance-window.service")
    [[ -e "$SB/window-start-fails" ]] && { echo "Job for adsb-pull-window.service failed (stub)." >&2; exit 1; }
    touch "$SB/window-active"
    # W7: the window's pinned run completes the build; window-applies holds the pin's full SHA.
    if [[ -s "$SB/window-applies" ]]; then
      p=\$(cat "$SB/window-applies")
      ln -sfn "$SB/opt/worktrees/\${p:0:12}" "$SB/opt/applied"; echo "\$p" >"$SB/var/applied-rev"
    fi
    if [[ -f "$SB/writer.pid" ]]; then
      kill -- "-\$(cat "$SB/writer.pid")" 2>/dev/null; rm -f "$SB/writer.pid"
      for _ in \$(seq 1 50); do flock -n "$SB/run/recording.lock" true && break; sleep 0.1; done
    fi
    # The HU cases (above). The update's exit status is its unit's, not the window's: the start
    # succeeds whatever it was.
    if [[ -e "$SB/window-runs-update" ]]; then run_update
    elif [[ -e "$SB/window-async-update" ]]; then (sleep 2; run_update) </dev/null >/dev/null 2>&1 &
    fi ;;
  *) exit 0 ;;
esac
EOF
chmod +x "$SB/bin/systemctl"
# nmcli for the HU cases: prints nmcli.out (terse lines), or fails as with no NetworkManager.
cat >"$SB/bin/nmcli" <<EOF
#!/usr/bin/env bash
echo "\$*" >>"$SB/nmcli.log"
cat "$SB/nmcli.out" 2>/dev/null || exit 8
EOF
chmod +x "$SB/bin/nmcli"
# clock-preflight, for the openers' clock check (the W and HU cases): logs each run and exits
# clock-rc's code (0 without it); at 2 it prints a NOT READY line, as the real one does.
cat >"$SB/clock-preflight" <<EOF
#!/usr/bin/env bash
echo ran >>"$SB/clock-preflight.log"
rc=\$(cat "$SB/clock-rc" 2>/dev/null || echo 0)
[[ \$rc == 2 ]] && echo "xx  NOT READY: the clock is not disciplined: chrony has no reference (Reference ID 00000000)" >&2
exit "\$rc"
EOF
chmod +x "$SB/clock-preflight"
# git, for CK8: a fetch that hangs while slow-fetch exists; everything else is the real git.
REAL_GIT=$(command -v git)
cat >"$SB/bin/git" <<EOF
#!/usr/bin/env bash
if [[ -e "$SB/slow-fetch" && " \$* " == *" fetch "* ]]; then exec sleep 30; fi
exec "$REAL_GIT" "\$@"
EOF
chmod +x "$SB/bin/git"
export PATH=$SB/bin:$PATH

# The home-gated opener and its predicate (the HU cases), remapped like update.sh: the predicate's
# station.yml, and the opener's root check, status.json, the lock holder's cgroup, its poll (1 s)
# and its dispatch bound (4 s), and the updater it runs, which becomes a wrapper that logs its
# arguments and runs the sandbox's update.sh. The paths its unit would pass come from unit_run.
# The login banner (case BN) gets the sandbox's status.json, run directory and applied link.
AH=$SB/adsb-at-home
sed -e "s#^readonly STATION=/etc/adsb-receiver/station.yml#readonly STATION=$SB/etc/station.yml#" \
    -e "s#^readonly OWNER_UID=0 .*#readonly OWNER_UID=$(id -u)#" \
  "$REAL/bin/adsb-at-home" >"$AH"
OP=$SB/adsb-home-update
sed -e "s#^readonly UPDATER=/usr/local/sbin/adsb-update#readonly UPDATER=$SB/adsb-update#" \
    -e "s#^readonly STATUS=/var/lib/adsb-receiver/status.json#readonly STATUS=$SB/var/status.json#" \
    -e 's#^readonly POLL=5$#readonly POLL=1#' -e 's#^readonly WRITER_BOUND=120$#readonly WRITER_BOUND=3#' -e 's#^readonly DISPATCH_BOUND=600$#readonly DISPATCH_BOUND=4#' \
    -e "s#\"/proc/\\\$pid/cgroup\"#\"$SB/cgroup\"#" \
    -e "s#^readonly OWNER_UID=0 .*#readonly OWNER_UID=$(id -u)#" \
    -e "s#^readonly CLOCK_PREFLIGHT=/usr/local/bin/clock-preflight#readonly CLOCK_PREFLIGHT=$SB/clock-preflight#" \
    -e 's#if ((EUID != 0)); then say#if false; then say#' "$REAL/bin/adsb-home-update" >"$OP"
BN=$SB/motd-banner
sed -e "s#^STATUS=.*#STATUS=$SB/var/status.json#; s#^WRITER_JSON=.*#WRITER_JSON=$SB/var/writer.json#" \
    -e "s#^LOCK=.*#LOCK=$SB/run/recording.lock#; s#^FLAG=.*#FLAG=$SB/run/reboot-required#" \
    -e "s#^HOME_STATE=.*#HOME_STATE=$SB/home/home-update-state#; s#^APPLIED=.*#APPLIED=$SB/opt/applied#" \
    "$REAL/setup/files/motd-banner.sh" >"$BN"
cat >"$SB/adsb-update" <<EOF
#!/usr/bin/env bash
echo "\$*" >>"$SB/updater.log"
# HU18: --check's exit and its line, forced from check-force ("<exit> <line>")
if [[ \${1:-} == --check && -s "$SB/check-force" ]]; then
  read -r code msg <"$SB/check-force"; echo "\$msg"; exit "\$code"
fi
exec bash "$SB/update.sh" "\$@"
EOF
chmod +x "$SB/adsb-update"
assert_remaps "$AH" \
  "STATION"       "readonly STATION=$SB/etc/station.yml" "readonly STATION=/etc/adsb-receiver/station.yml" \
  "OWNER_UID"     "readonly OWNER_UID=$(id -u)"        "readonly OWNER_UID=0"
# shellcheck disable=SC2016  # $pid is the opener's text, matched literally
assert_remaps "$OP" \
  "UPDATER"       "readonly UPDATER=$SB/adsb-update"   "readonly UPDATER=/usr/local/sbin/adsb-update" \
  "STATUS"        "readonly STATUS=$SB/var/status.json" "readonly STATUS=/var/lib/adsb-receiver/status.json" \
  "POLL"          "readonly POLL=1"                    "readonly POLL=5" \
  "WRITER_BOUND"  "readonly WRITER_BOUND=3"            "readonly WRITER_BOUND=120" \
  "DISPATCH"      "readonly DISPATCH_BOUND=4"          "readonly DISPATCH_BOUND=600" \
  "cgroup"        "\"$SB/cgroup\""                     '"/proc/$pid/cgroup"' \
  "root check"    "if false; then say"                 "EUID != 0" \
  "OWNER_UID"     "readonly OWNER_UID=$(id -u)"        "readonly OWNER_UID=0" \
  "clock check"   "readonly CLOCK_PREFLIGHT=$SB/clock-preflight" "readonly CLOCK_PREFLIGHT=/usr/local/bin/clock-preflight"
assert_remaps "$BN" \
  "STATUS"        "STATUS=$SB/var/status.json"         "STATUS=/var/lib/adsb-receiver/status.json" \
  "LOCK"          "LOCK=$SB/run/recording.lock"        "LOCK=/run/adsb-receiver/recording.lock" \
  "FLAG"          "FLAG=$SB/run/reboot-required"       "FLAG=/run/adsb-receiver/reboot-required" \
  "HOME_STATE"    "HOME_STATE=$SB/home/home-update-state" "HOME_STATE=/run/adsb-home-update/home-update-state" \
  "APPLIED"       "APPLIED=$SB/opt/applied"            "APPLIED=/opt/adsb-receiver/applied"

R=$SB/src/proj; mkdir -p "$R/setup/steps" "$R/setup/foundation" "$R/config"
cp "$REAL"/config/station.*.example.yml "$R/config/"
{
cat <<EOF
ADSB_RC_OTHER_ROLE=117
ADSB_RUN_DIR=$SB/run
ADSB_REBOOT_FLAG=$SB/run/reboot-required
ADSB_RECORDING_LOCK=$SB/run/recording.lock
warn() { printf '!!  WARNING: %s\n' "\$*" >&2; }
die() { printf 'xx  FAIL: %s\n' "\$*" >&2; exit 1; }
EOF
sed -n '/^need_reboot() {/,/^}/p' "$REAL/setup/lib.sh"
} >"$R/setup/lib.sh"
grep -q ADSB_REBOOT_MARK "$R/setup/lib.sh" || { echo "need_reboot not copied"; exit 1; }
remap_update >"$R/setup/update.sh"
remap_bootstrap >"$R/setup/bootstrap.sh"
mk() { cat >"$R/setup/steps/$1.sh" <<EOF
#!/usr/bin/env bash
n=$1
echo "\$0 \$* ADSB_UPDATE_RUN=\${ADSB_UPDATE_RUN:-unset}"
# 20-other is the other role's step: require_role's skip line, as lib.sh prints it, then its code.
[[ \${1:-} == --skip-other-role && \$n == 20-other ]] && { source setup/lib.sh
  echo "==> skipped: this step is for the stationary rig; station.yml says portable"; exit "\$ADSB_RC_OTHER_ROLE"; }
# A tool failing with the role-skip code (apt-get's 100 was the old one): no skip line, so a failure.
[[ \${1:-} == --skip-other-role && -e setup/RCSKIP-\$n ]] && { source setup/lib.sh
  echo "E: Unable to locate package nothing (deliberate)"; exit "\$ADSB_RC_OTHER_ROLE"; }
[[ \${1:-} == --skip-other-role && -e setup/IFAIL-\$n ]] && { echo "deliberate install failure"; exit 1; }
[[ \${1:-} == --skip-other-role && -e setup/SLEEP-\$n ]] && { echo SLEEPING; sleep 30; echo "slept through"; }
[[ \${1:-} == --skip-other-role && -e setup/HOLD-\$n ]] && { 9<&- setsid flock -w 60 "$SB/run/recording.lock" sleep 8 </dev/null >/dev/null 2>&1 & }
[[ \${1:-} == --verify && -e setup/FAIL-\$n ]] && { echo "deliberate verify failure"; exit 1; }
if [[ \${1:-} == --skip-other-role && "\$(cat $SB/reboot-step 2>/dev/null)" == \$n ]]; then
  source setup/lib.sh
  if [[ -e $SB/fixed-reason ]]; then need_reboot "reboot reason from \$n"; else need_reboot "reboot reason from \$n \$RANDOM"; fi
fi
exit 0
EOF
}
for s in 00-a 20-other 40-c 50-updater; do mk "$s"; done
# 05-config as the real one treats station.yml: the worktree's config/station.yml, if there is
# one, replaces the installed copy (here the sandbox's etc); with none, the installed copy stays.
cat >"$R/setup/steps/05-config.sh" <<EOF
#!/usr/bin/env bash
echo "\$0 \$* ADSB_UPDATE_RUN=\${ADSB_UPDATE_RUN:-unset}"
if [[ \${1:-} == --skip-other-role ]]; then
  if [[ -f config/station.yml ]]; then
    if cmp -s config/station.yml "$SB/etc/station.yml"; then echo "05: unchanged"
    else cp config/station.yml "$SB/etc/station.yml"; echo "05: installed config/station.yml"; fi
  else echo "05: no config/station.yml; keeping the installed copy"; fi
fi
[[ -f "$SB/etc/station.yml" ]] || { echo "05: no installed station.yml"; exit 1; }
exit 0
EOF
cat >"$R/setup/foundation/rtc-overlay.sh" <<'EOF'
echo "rtc foundation marker=${ADSB_FOUNDATION:-unset}"
echo "NOTE: a test note"
[[ -e setup/SLEEP-rtc || -e "$(dirname "$0")/../SLEEP-rtc" ]] && { echo SLEEPING; sleep 30; echo "slept through"; }
exit 0
EOF
cat >"$R/setup/foundation/format-archive.sh" <<'EOF'
echo "format foundation marker=${ADSB_FOUNDATION:-unset}"
printf '{"result": "skipped", "reason": "test", "device": null, "manual": null}\n' >"$2"
EOF
gc() { git -C "$R" -c user.email=t@t -c user.name=t "$@"; }
git -C "$R" init -q -b main && git -C "$R" add -A && gc commit -qm one
git clone -q --bare "$R" "$SB/src/origin.git"
# Both rigs follow stable (PLAN §9g's 2026-10-05 update). A push also fast-forwards stable to it, as
# CI's advance-stable job does on a green push; case R then moves stable itself.
push() { git -C "$R" push -q -f "$SB/src/origin.git" "${1:-main}" "${1:-main}:stable"; }
commit() { git -C "$R" add -A; gc commit -qm "$1"; push "${2:-main}"; }

S() { python3 -c 'import json,sys; s=json.load(open(sys.argv[1])); print(eval(sys.argv[2]))' "$SB/var/status.json" "$1"; }
run() { RC=0; "$@" >"$SB/out.txt" 2>&1 || RC=$?; }
mt() { stat -c %Y "$SB/var/status.json" 2>/dev/null || echo none; }
sha() { git -C "$R" rev-parse HEAD; }
rmwt() { local t; t=$(readlink -f "$SB/opt/applied"); [[ $t == "$SB"/opt/worktrees/* ]] && rm -rf "${t:?}"; }
lacks() { ! grep -q -- "$1" "$2"; }                      # <pattern> <file>: no line matches
lacks_has() { lacks "$1" "$3" && grep -q -- "$2" "$3"; } # <absent> <present> <file>
rc_has() { [ "$RC" = "$1" ] && grep -q -- "$2" "$3"; }   # <exit status> <pattern> <file>
globbed() { compgen -G "$1" >/dev/null; }               # <glob>: something matches it
seeds() { find "$SB/opt/worktrees" -path '*/config/station.yml' | wc -l; }  # seed copies left

echo "== A. timer, no applied, no status: refuses (exit 1)"
printf 'station:\n  role: portable\n' >"$SB/etc/station.yml"
run bash "$U"
rm -f "$SB/etc/station.yml"
check "A exit 1" [ "$RC" = 1 ]
check "A says no build" grep -q "no build on this rig" "$SB/out.txt"

echo "== B. bootstrap, portable, first build, step 40 install fails: incomplete (3), no reboot (timer disabled)"
touch "$R/setup/IFAIL-40-c"; commit "two: 40 fails"
B1=$(sha)
echo disabled >"$SB/timer-state"; echo 00-a >"$SB/reboot-step"
run bash "$B" --role portable
check "B exit 3" [ "$RC" = 3 ]
check "B incomplete, candidate is stable's tip" [ "$(S 's["result"]+" "+s["candidate_rev"]')" = "incomplete $B1" ]
check "B foundation saw the bootstrap marker" grep -q "format foundation marker=bootstrap" "$SB/out.txt"
check "B step saw ADSB_UPDATE_RUN" grep -q "ADSB_UPDATE_RUN=2" "$SB/out.txt"
check "B no reboot: timer not enabled" grep -q "adsb-update.timer is not enabled" "$SB/out.txt"
check "B did not reboot" lacks "FAKE REBOOT" "$SB/out.txt"
check "B no applied" [ ! -e "$SB/opt/applied" ]

echo "== C. timer while incomplete: pinned to the bootstrap's commit, not stable's new tip"
rm -f "$R/setup/IFAIL-40-c"; echo "# three" >>"$R/setup/steps/00-a.sh"; commit "three: fixed"
rm -f "$SB/reboot-step"
run bash "$U"
check "C exit 3 (pinned B1 still fails)" [ "$RC" = 3 ]
check "C candidate is still B1" [ "$(S 's["candidate_rev"]')" = "$B1" ]
check "C log says pinned" grep -q "finishing the first build at the bootstrap's commit" "$SB/out.txt"

echo "== C2. bootstrap again at stable's tip: applied (0), reboots (first build, flag gained, timer enabled, lock free)"
echo enabled >"$SB/timer-state"; echo 40-c >"$SB/reboot-step"; rm -f "$SB/run/reboot-required"
run bash "$B" --role portable
check "C2 exit 0" [ "$RC" = 0 ]
check "C2 applied stable's tip" [ "$(S 's["result"]+" "+s["applied_rev"]')" = "applied $(sha)" ]
check "C2 rebooted" grep -q "FAKE REBOOT" "$SB/out.txt"
A1=$(sha)
check "C2 05-config installed the seed, and it is gone from the worktrees" \
  [ "$(seeds)/$([ -f "$SB/etc/station.yml" ] && echo installed)" = 0/installed ]
check "C2 20-other: install skipped (role) by its skip line and code, verify not run" \
  [ "$(S 's["steps"]["20-other"]["install"]+"|"+s["steps"]["20-other"]["verify"]')" = "skipped (role)|not run" ]

echo "== D. bootstrap re-run on the built rig, flag gains a line: never reboots"
run bash "$B" --role portable
check "D exit 0" [ "$RC" = 0 ]
check "D did not reboot" lacks "FAKE REBOOT" "$SB/out.txt"
check "D says re-run never reboots" grep -q "already had a build" "$SB/out.txt"
rm -f "$SB/reboot-step"

echo "== E. timer unchanged: exit 0, status untouched"
m=$(mt); sleep 1; run bash "$U"
check "E exit 0 and untouched" [ "$RC/$(mt)" = "0/$m" ]

echo "== SP. the security phase (PLAN §9h, 07:42 Q1–Q3): under the lock, before the fetch, never a reboot"
# Stubs on a PATH of their own, for these cases only: apt-get, unattended-upgrade and dpkg-query
# log to sec.log; unattended-upgrade swaps in dpkg-after and rebuilds the boot image on cue.
mkdir -p "$SB/secbin" "$SB/boot"
cat >"$SB/secbin/apt-get" <<EOF
#!/usr/bin/env bash
echo "apt-get \$*" >>"$SB/sec.log"; [[ -e "$SB/apt-fails" ]] && exit 100; exit 0
EOF
cat >"$SB/secbin/unattended-upgrade" <<EOF
#!/usr/bin/env bash
echo "unattended-upgrade \$* APT_CONFIG=\${APT_CONFIG:-}" >>"$SB/sec.log"
[[ -e "$SB/uu-applies" ]] && cp "$SB/dpkg-after" "$SB/dpkg-state"
[[ -e "$SB/uu-initrd" ]] && echo rebuilt >>"$SB/boot/initrd.img-test"
exit 0
EOF
printf '#!/usr/bin/env bash\ncat "%s"\n' "$SB/dpkg-state" >"$SB/secbin/dpkg-query"
chmod +x "$SB/secbin/"*
printf 'ii openssl 1\nii wpasupplicant 1\nrc gone 1\n' >"$SB/dpkg-state"
echo image >"$SB/boot/initrd.img-test"
cp -p "$SB/run/reboot-required" "$SB/flag-before" 2>/dev/null || rm -f "$SB/flag-before"
srun() { : >"$SB/sec.log"; run env PATH="$SB/secbin:$PATH" bash "$U"; }
SEC() { S "s.get('security') and s['security']$1"; }
no_reboot_since() { ! grep -q "FAKE REBOOT" "$SB/out.txt" && ! tail -n +$(($1 + 1)) "$SB/systemctl.log" 2>/dev/null | grep -qi reboot; }
quiet_phase() { lacks "security:" "$SB/out.txt" && [ ! -s "$SB/sec.log" ]; }
sl0=$(wc -l <"$SB/systemctl.log" 2>/dev/null || echo 0)

srun
check "SP0 not set up: skipped, one line, nothing run" \
  [ "$RC/$(grep -c 'security: skipped: unattended-upgrades is not set up' "$SB/out.txt")/$(wc -l <"$SB/sec.log")" = "0/1/0" ]
mkdir -p "$SB/etc/security"; : >"$SB/etc/security/apt.conf"
srun
check "SP1 nothing to apply: exit 0, the phase's start line and its nothing line" \
  rc_has 0 "^==> security: nothing to apply$" "$SB/out.txt"
check "SP1 status.json: result still applied, security.result nothing, no boot image change" \
  [ "$(S 's["result"]+"/"+s["security"]["result"]+"/"+str(s["security"]["boot_image_changed"])')" = "applied/nothing/False" ]
check "SP1 apt-get update, then unattended-upgrade with the phase's APT_CONFIG" \
  [ "$(cut -d' ' -f1-2 "$SB/sec.log" | tr '\n' '|')/$(grep -c "APT_CONFIG=$SB/etc/security/apt.conf$" "$SB/sec.log")" = "apt-get update|unattended-upgrade -v|/1" ]

printf 'ii openssl 2\nii wpasupplicant 1\nrc gone 1\n' >"$SB/dpkg-after"; touch "$SB/uu-applies"
srun
check "SP2 applied: exit 0, one package change in the journal" rc_has 0 "^==> security: applied 1 package change(s):" "$SB/out.txt"
check "SP2 status.json names the change" [ "$(SEC '["packages"]')" = "['openssl 1 -> 2']" ]
check "SP2 no boot image change, no reboot reason added" \
  [ "$(SEC '["boot_image_changed"]')/$(if [ -f "$SB/run/reboot-required" ]; then grep -c 'rebuilt the startup image' "$SB/run/reboot-required"; else echo 0; fi)" = "False/0" ]

touch "$SB/uu-initrd"
srun
check "SP3 startup image rebuilt: recorded in status.json" \
  [ "$(SEC '["boot_image_changed"]')/$(SEC '["reboot_required"]')/$(S 's["result"]')" = "True/True/applied" ]
check "SP3 the reboot flag carries the reason, once" \
  [ "$(grep -cF 'a security update rebuilt the startup image (/boot/initrd.img-*)' "$SB/run/reboot-required")" = 1 ]
RC=0; bash "$BN" >"$SB/banner.txt" 2>&1 || RC=$?
check "SP3 the login banner shows it" \
  grep -qF "    the startup image (/boot/initrd.img-*) was rebuilt by that run: reboot by hand" "$SB/banner.txt"
check "SP3 never a reboot: none printed, none asked of systemctl" \
  no_reboot_since "$sl0"
rm -f "$SB/uu-initrd" "$SB/uu-applies"

touch "$SB/apt-fails"
srun
check "SP4 apt-get update fails: exit 0, recorded failed, the run carries on" \
  [ "$RC/$(SEC '["result"]')" = "0/failed" ]
check "SP4 unattended-upgrade not run" lacks "unattended-upgrade" "$SB/sec.log"
check "SP4 the record's exit is apt-get's own (100), not 0" [ "$(SEC '["exit"]')" = 100 ]
cp -p "$SB/var/status.json" "$SB/status.sp4"
python3 - "$SB/var/status.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
d["security"]["finished_at"] = None
d["security"]["note"] = "bad\x1b[31mnote"
json.dump(d, open(sys.argv[1], "w"))
PY
RC=0; bash "$BN" >"$SB/banner.txt" 2>&1 || RC=$?
# shellcheck disable=SC2016  # the inner bash expands $1 itself
check "SP4 banner: no finished_at prints no '(None)'; the note is filtered of control characters" \
  bash -c 'grep -qE "^  security updates: failed" "$1" && ! grep -q None "$1" && grep -qF "    bad?[31mnote" "$1" && ! grep -q "$(printf "\033")" "$1"' _ "$SB/banner.txt"
mv -f "$SB/status.sp4" "$SB/var/status.json"
rm -f "$SB/apt-fails"

m=$(mt); flock "$SB/run/recording.lock" sleep 6 & sleep 0.5
srun
check "SP5 lock held: exit 0, status.json untouched" [ "$RC/$(mt)" = "0/$m" ]
check "SP5 lock held: no security line, nothing run" \
  quiet_phase
wait

echo "# sp6" >>"$R/setup/steps/00-a.sh"; commit "sp6"
srun
check "SP6 a code update in the same run: applied, and its status.json keeps the phase's record" \
  [ "$RC/$(S 's["result"]+"/"+s["applied_rev"]')/$(SEC '["result"]')" = "0/applied/$(sha)/nothing" ]
A1=$(sha)   # SP6 applied it: the later cases' "old commit" is this one now
rm -rf "${SB:?}/etc/security" "$SB/sec.log" "$SB/dpkg-after"
if [[ -f $SB/flag-before ]]; then mv -f "$SB/flag-before" "$SB/run/reboot-required"; else rm -f "$SB/run/reboot-required"; fi

echo "== E2. 40-c's install exits the role-skip code from a failing command, with no skip line: failed, rolled back (2)"
touch "$R/setup/RCSKIP-40-c"; commit "e2: a tool exits the role-skip code"
run bash "$U"
check "E2 exit 2, rolled back at 40-c" [ "$RC/$(S 's["result"]+"|"+s["failed_step"]')" = "2/rolled_back|40-c" ]
check "E2 40-c recorded failed (exit 117), not skipped; its verify not run" \
  [ "$(S 's["steps"]["40-c"]["install"]+"|"+s["steps"]["40-c"]["verify"]')" = "failed (exit 117)|not run" ]
check "E2 20-other in the same run still skipped (role)" [ "$(S 's["steps"]["20-other"]["install"]')" = "skipped (role)" ]
check "E2 the rollback ran the applied tree's 20-other as a skip, and passed" [ "$(S 's["rollback"]["result"]')" = ok ]
check "E2 said the code came without the skip line" grep -q "40-c exited 117, the role-skip code, without require_role's skip line" "$SB/out.txt"
rm -f "$R/setup/RCSKIP-40-c"   # committed with F's change

echo "== F. new commit with a new step 45-new and a 40-c verify failure: rolled back (2)"
mk 45-new; touch "$R/setup/FAIL-40-c"; commit "four: bad"
F1=$(sha)
run bash "$U"
check "F exit 2" [ "$RC" = 2 ]
check "F rolled back, rollback ok" [ "$(S 's["result"]+" "+s["rollback"]["result"]')" = "rolled_back ok" ]
check "F rollback.complete false, leftovers 45-new" [ "$(S 'str(s["rollback"]["complete"])+" "+",".join(s["rollback"]["leftovers_possible"])')" = "False 45-new" ]
check "F applied and applied-rev are the old commit" [ "$(git -C "$SB/opt/applied" rev-parse HEAD) $(cat "$SB/var/applied-rev")" = "$A1 $A1" ]
check "F rollback steps ran" ls "$SB/log"/*/rollback-40-c.log

echo "== G. timer right after: the failed candidate is skipped (24 h backoff), exit 0, nothing written"
m=$(mt); sleep 1; run bash "$U"
check "G exit 0, untouched" [ "$RC/$(mt)" = "0/$m" ]
check "G says skipped" grep -q "skipped: ${F1:0:12} was rolled_back" "$SB/out.txt"

echo "== H. --retry overrides: runs and rolls back again (2)"
run bash "$U" --retry
check "H exit 2" [ "$RC" = 2 ]

echo "== I. 25 h later the timer retries on its own"
python3 - "$SB/var/status.json" <<'EOF'
import json, sys, time
p = sys.argv[1]; s = json.load(open(p))
s["finished_at"] = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(time.time() - 25 * 3600))
json.dump(s, open(p, "w"))
EOF
run bash "$U"
check "I exit 2 (retried)" [ "$RC" = 2 ]

echo "== J. applied dangling, applied-rev good: worktree recreated, normal run"
rm -f "$R/setup/FAIL-40-c"; commit "five: good"
rmwt
run bash "$U"
check "J exit 0" [ "$RC" = 0 ]
check "J recovered and applied five" [ "$(S 's["result"]+" "+s["applied_rev"]')" = "applied $(sha)" ]
check "J said recreated" grep -q "recreating its worktree" "$SB/out.txt"

echo "== K. applied dangling, applied-rev garbage: failed (1), no step runs"
rmwt; echo nonsense >"$SB/var/applied-rev"
run bash "$U"
check "K exit 1" [ "$RC" = 1 ]
check "K failed_step" [ "$(S 's["result"]+"|"+s["failed_step"]')" = "failed|applied is dangling and applied-rev is unusable" ]
check "K no step ran" lacks "steps/00-a.sh" "$SB/out.txt"
rm -f "$SB/opt/applied"; run bash "$B" --role portable --no-reboot
check "K repaired by removing applied and bootstrapping" [ "$RC" = 0 ]

echo "== L. SIGTERM, SIGINT, SIGHUP to the process group mid-step: rolled back (2)"
for sig in TERM INT HUP; do
  touch "$R/setup/SLEEP-40-c"; echo "# $sig" >>"$R/setup/steps/00-a.sh"; commit "sleep $sig"
  python3 - "$U" "$sig" "$SB/out.txt" <<'EOF'
import os, signal, subprocess, sys, time
u, sig, out = sys.argv[1:4]
with open(out, "w") as fh:
    p = subprocess.Popen(["bash", u, "--retry"], stdout=fh, stderr=subprocess.STDOUT, start_new_session=True)
    for _ in range(300):
        time.sleep(0.1)
        if "SLEEPING" in open(out).read():
            break
    os.killpg(p.pid, getattr(signal, "SIG" + sig))
    p.wait(timeout=60)
EOF
  grep -q "result: rolled_back; exit 2" "$SB/out.txt" || tail -25 "$SB/out.txt"
  check "L $sig exit 2" grep -q "result: rolled_back; exit 2" "$SB/out.txt"
  check "L $sig rollback ok" [ "$(S 's["rollback"]["result"]')" = ok ]
  check "L $sig step did not finish" lacks "slept through" "$SB/out.txt"
  rm -f "$R/setup/SLEEP-40-c"; commit "unsleep $sig"
  run bash "$U" --retry
done

echo "== M. lock held by another process: exit 0, marker line, nothing written"
echo "# m" >>"$R/setup/steps/00-a.sh"; commit "m"
m=$(mt); flock "$SB/run/recording.lock" sleep 8 & sleep 0.5
run bash "$U"
check "M exit 0, untouched" [ "$RC/$(mt)" = "0/$m" ]
check "M marker" grep -q "^ADSB-UPDATE-SKIPPED lock-held" "$SB/out.txt"
# Under systemd the marker carries a journal priority: 5 (notice), as the stub's window is inactive.
run env INVOCATION_ID=smoke bash "$U"
check "M marker under systemd has the <5> prefix" grep -q "^<5>ADSB-UPDATE-SKIPPED lock-held" "$SB/out.txt"
wait

echo "== N. offline portable: exit 0, nothing written"
mv "$SB/src/origin.git" "$SB/src/gone.git"; m=$(mt); run bash "$U"; mv "$SB/src/gone.git" "$SB/src/origin.git"
check "N exit 0, untouched" [ "$RC/$(mt)" = "0/$m" ] || tail -5 "$SB/out.txt"

echo "== O. usage"
run bash "$U" --bootstrap --role portable --rev abc; check "O1 --bootstrap --rev: 64" [ "$RC" = 64 ]
run bash "$U" --role portable; check "O2 --role without --bootstrap: 64" [ "$RC" = 64 ]
run bash "$B"; check "O3 bootstrap without --role: 64" [ "$RC" = 64 ]

echo "== P. bootstrap from a checkout at a commit not on stable: builds that commit, warns"
git -C "$R" checkout -q -b side; echo "# side" >>"$R/setup/steps/00-a.sh"; gc commit -qam side
run bash "$R/setup/bootstrap.sh" --role portable --no-reboot
check "P exit 0" [ "$RC" = 0 ]
check "P built the checkout's HEAD" [ "$(S 's["applied_rev"]')" = "$(sha)" ]
check "P warned not on stable, and that CI may still be running" grep -q "is not on origin/stable, the rigs' channel (CI may still be running)" "$SB/out.txt"
git -C "$R" checkout -q main

echo "== Q. --set typing: 00000001 stays a string where the template holds a string"
WT=$(readlink -f "$SB/opt/applied")
run bash "$WT/setup/update.sh" --bootstrap --role portable --set dongles.adsb=00000001 --config "$R/config/station.portable.example.yml"
python3 -c 'import yaml,sys; d=yaml.safe_load(open(sys.argv[1])); print(repr(d["dongles"]["adsb"]))' "$SB/etc/station.yml" >"$SB/q.txt" 2>&1
check "Q 00000001 is a string" grep -qx "'00000001'" "$SB/q.txt"

echo "== R. stationary soak: stable's tip applies only once this rig has seen it soak_days (its first sight, not its commit date)"
rm -rf "${SB:?}/opt" "${SB:?}/var" "${SB:?}/log" "${SB:?}/run" "${SB:?}/etc/station.yml"; mkdir -p "$SB/opt" "$SB/var" "$SB/log" "$SB/run"
SEEN=$SB/var/stable-tip-seen
echo "# r built" >>"$R/setup/steps/00-a.sh"; commit "r: built"
R1=$(sha)
run bash "$B" --role stationary --no-reboot --set position.latitude=1.5 --set position.longitude=2.5 --set position.altitude_m=3
check "R first build at stable's tip, no gate" [ "$RC/$(S 's["applied_rev"]')" = "0/$R1" ]
check "R stationary foundation: the archive format ran, with the bootstrap marker" grep -q "format foundation marker=bootstrap" "$SB/out.txt"
check "R stationary foundation: no RTC overlay (A3 of #33)" lacks "rtc foundation marker" "$SB/out.txt"
check "R stationary foundation: recorded as not run" [ "$(S 's["foundation"]["rtc_overlay"]')" = "not run (stationary)" ]
check "R the stationary template's soak is 0 (#47)" grep -qx '  soak_days: 0' "$SB/etc/station.yml"
# The soak itself, tested at 7 days set in the file: both roles default to 0 since #47.
sed -i '/^update:/,$d' "$SB/etc/station.yml"; printf 'update:\n  soak_days: 7\n' >>"$SB/etc/station.yml"
# A tip whose commit date is 10 days old: by its commit date it would apply at once; by its first
# sight here it waits the whole soak.
old=$(date -u -d '-10 days' +%Y-%m-%dT%H:%M:%SZ)
echo "# old-dated" >>"$R/setup/steps/00-a.sh"; git -C "$R" add -A
GIT_COMMITTER_DATE=$old GIT_AUTHOR_DATE=$old gc commit -qm "r: dated 10 days ago"; push main
run bash "$U" --check
check "R --check: a tip no timer run has seen is under the soak (10), and says the timer records it" \
  rc_has 10 "^not pending: stable's tip $(sha | cut -c1-12) has not been seen by a timer run yet" "$SB/out.txt"
check "R --check recorded nothing" [ ! -e "$SEEN" ]
run bash "$U"
check "R the 10-day-old commit, first seen now: unchanged, exit 0" [ "$RC" = 0 ]
check "R says under soak" grep -q "under update.soak_days" "$SB/out.txt"
check "R the timer recorded its first sight of the tip, now" \
  python3 -c 'import sys,time; s,e=open(sys.argv[1]).read().split(); sys.exit(not (s==sys.argv[2] and abs(int(e)-time.time())<300))' "$SEEN" "$(sha)"
check "R old non-tip commit not applied" [ "$(cat "$SB/var/applied-rev")" = "$R1" ]
# Seen 8 days ago: past the file's 7.
printf '%s %s\n' "$(sha)" "$(( $(date +%s) - 8 * 86400 ))" >"$SEEN"
run bash "$U"
check "R a tip seen 8 days ago is the candidate; the gate holds (no clock-preflight): exit 4" [ "$RC" = 4 ]
check "R candidate named" grep -q "candidate: $(sha | cut -c1-12)" "$SB/out.txt"

sig_run() { # <signal> <cmd...>: run it in its own session, send the signal to the group at SLEEPING
  local sig=$1; shift
  python3 - "$sig" "$SB/out.txt" "$@" <<'PYX'
import os, signal, subprocess, sys, time
sig, out, *cmd = sys.argv[1:]
with open(out, "w") as fh:
    p = subprocess.Popen(cmd, stdout=fh, stderr=subprocess.STDOUT, start_new_session=True)
    for _ in range(300):
        time.sleep(0.1)
        if "SLEEPING" in open(out).read():
            break
    else:
        print("never saw SLEEPING", file=sys.stderr)
    os.killpg(p.pid, getattr(signal, "SIG" + sig))
    sys.exit(p.wait(timeout=90))
PYX
}
fresh_rig() {
  rm -rf "${SB:?}/opt" "${SB:?}/var" "${SB:?}/log" "${SB:?}/run" "${SB:?}/etc/station.yml"
  mkdir -p "$SB/opt" "$SB/var" "$SB/log" "$SB/run"
  rm -f "$SB/reboot-step" "$SB/fixed-reason" "$SB/cgroup" "$SB/window-load" "$SB/update-states" \
        "$SB/update-jobs" "$SB/window-active" "$SB/window-start-fails" "$SB/window-applies" \
        "$SB/update-active" "$SB/window-runs-update" "$SB/window-update.out" "$SB/nmcli.out" \
        "$SB/nmcli.log" "$SB/updater.log" "$SB/window-async-update" "$SB/upd-inv" "$SB/upd-state" \
        "$SB/upd-exit" "$SB/opener-active" "$SB/home-timer-load" "$SB/slow-fetch" "$SB/clock-rc" \
        "$SB/clock-preflight.log"
  rm -f "$R"/setup/IFAIL-* "$R"/setup/FAIL-* "$R"/setup/SLEEP-* "$R"/setup/HOLD-*
}

echo "== S1. SIGINT and SIGTERM during the foundation (rtc-overlay): the formatter never runs"
for sig in INT TERM; do
  fresh_rig; touch "$R/setup/SLEEP-rtc"; echo "# s1 $sig" >>"$R/setup/steps/00-a.sh"; commit "s1 $sig"
  echo enabled >"$SB/timer-state"; echo 00-a >"$SB/reboot-step"
  RC=0; sig_run "$sig" bash "$B" --role portable || RC=$?
  # SIGTERM to the group ends bootstrap.sh at once (bash's default); update.sh finishes on its own.
  for _ in $(seq 1 60); do pgrep -f "$SB/opt/worktrees/.*/setup/update.sh" >/dev/null || break; sleep 0.5; done
  want=130; [[ $sig == TERM ]] && want=143
  check "S1 $sig: the formatter did not run" lacks "format foundation marker" "$SB/out.txt"
  check "S1 $sig: format.json says not_run" [ "$(S 's["foundation"]["format_archive"]["result"]')" = not_run ]
  check "S1 $sig: recorded incomplete" [ "$(S 's["result"]')" = incomplete ]
  check "S1 $sig: update.sh exited 128+N ($want)" grep -q "result: incomplete; exit $want" "$SB/out.txt"
  check "S1 $sig: no reboot countdown" lacks "Rebooting in\|FAKE REBOOT" "$SB/out.txt"
  check "S1 $sig: no step ran after the signal" lacks "40-c.sh --skip-other-role" "$SB/out.txt"
done
rm -f "$R/setup/SLEEP-rtc"; commit "s1 done"

echo "== S2. a pinned first build that fails unexpectedly (set -e) stays retryable"
fresh_rig; touch "$R/setup/IFAIL-40-c"; commit "s2: 40 fails"; S2=$(sha)
echo disabled >"$SB/timer-state"
run bash "$B" --role portable
check "S2 bootstrap: incomplete (3)" [ "$RC/$(S 's["result"]')" = 3/incomplete ]
# The run-log directory cannot be made (a file is in its way): install -d fails under set -e.
mv "$SB/log" "$SB/log.d"; : >"$SB/log"
run bash "$U"
rm -f "$SB/log"; mv "$SB/log.d" "$SB/log"
echo "   (S2 timer run: exit $RC)"; tail -5 "$SB/out.txt" | sed 's/^/   | /'
check "S2 the timer run died unexpectedly (exit 1)" [ "$RC" = 1 ]
check "S2 status is still incomplete, not failed" [ "$(S 's["result"]+" "+s["candidate_rev"]')" = "incomplete $S2" ]
check "S2 failed_step names update.sh itself" grep -q "update.sh itself" "$SB/var/status.json"
check "S2 foundation record carried forward, with its note" [ "$(S 's["foundation"]["rtc_overlay"]+"|"+",".join(s["foundation"]["notes"])')" = "ok|a test note" ]
run bash "$U"
check "S2 the next timer run retries, pinned (exit 3)" [ "$RC" = 3 ]
check "S2 said it is finishing the first build" grep -q "finishing the first build at the bootstrap's commit ${S2:0:12}" "$SB/out.txt"
check "S2 foundation still carried" [ "$(S 's["foundation"]["format_archive"]["result"]')" = skipped ]
rm -f "$R/setup/IFAIL-40-c"; commit "s2 done"

echo "== S3. a bootstrap re-run in the same boot: the reason it set again counts (reboots)"
fresh_rig; touch "$R/setup/IFAIL-40-c" "$SB/fixed-reason"; commit "s3"
echo enabled >"$SB/timer-state"; echo 00-a >"$SB/reboot-step"
run bash "$B" --role portable --no-reboot
check "S3 run 1: incomplete, not rebooted (--no-reboot)" [ "$RC" = 3 ] && check "S3 run 1 no reboot" lacks "FAKE REBOOT" "$SB/out.txt"
lines1=$(wc -l <"$SB/run/reboot-required")
run bash "$B" --role portable
check "S3 run 2: the flag gained no line" [ "$(wc -l <"$SB/run/reboot-required")" = "$lines1" ]
check "S3 run 2: rebooted, since this run asked for it" grep -q "FAKE REBOOT" "$SB/out.txt"
echo 40-c >"$SB/reboot-step"; rm -f "$SB/run/reboot-required"; touch "$SB/run/reboot-required"
echo "stale reason from an earlier run" >"$SB/run/reboot-required"; rm -f "$SB/reboot-step"
run bash "$B" --role portable
check "S3 run 3: a stale reason alone does not reboot" lacks_has "FAKE REBOOT" "this run asked for no reboot" "$SB/out.txt"
rm -f "$R/setup/IFAIL-40-c" "$SB/fixed-reason"; commit "s3 done"

echo "== S4. Ctrl-C during the build: no reboot countdown"
fresh_rig; touch "$R/setup/SLEEP-40-c"; commit "s4"
echo enabled >"$SB/timer-state"; echo 00-a >"$SB/reboot-step"
RC=0; sig_run INT bash "$B" --role portable || RC=$?
check "S4 bootstrap exit 130" [ "$RC" = 130 ]
check "S4 no countdown, no reboot" lacks "Rebooting in\|FAKE REBOOT" "$SB/out.txt"
check "S4 says the build stopped (exit 130)" grep -q "the build stopped (exit 130)" "$SB/out.txt"
check "S4 recorded incomplete" [ "$(S 's["result"]')" = incomplete ]
rm -f "$R/setup/SLEEP-40-c"; commit "s4 done"

echo "== S5. the lock held at the end by something this build did not start as its writer: no reboot"
fresh_rig; touch "$R/setup/HOLD-40-c"; commit "s5"
echo enabled >"$SB/timer-state"; echo 00-a >"$SB/reboot-step"
run bash "$B" --role portable
check "S5 applied (0)" [ "$RC" = 0 ]
check "S5 no reboot: the lock holder is named" lacks_has "FAKE REBOOT" "not by a writer this build started" "$SB/out.txt"
sleep 8; rm -f "$R/setup/HOLD-40-c"; commit "s5 done"

echo "== S6. an incomplete status with a null candidate is not misread (one field per line)"
fresh_rig; mkdir -p "$SB/var"
printf '{"result": "incomplete", "candidate_rev": null, "finished_at": "2026-10-04T00:00:00Z"}\n' >"$SB/var/status.json"
printf 'station:\n  role: portable\n' >"$SB/etc/station.yml"
run bash "$U"
check "S6 refuses: no build on this rig (not a cat-file error on a timestamp)" grep -q "no build on this rig" "$SB/out.txt"

echo "== T. the /etc copy is the one edited: no pinned timer run, rollback or bootstrap re-run reinstalls the seed"
etc_get() { python3 -c 'import yaml,sys; d=yaml.safe_load(open(sys.argv[1])); print(d["station"]["id"], d["archive"]["min_free_gb"])' "$SB/etc/station.yml" 2>&1; }
edit_etc() { sed -i "s/^  id: .*/  id: $1/" "$SB/etc/station.yml"; }

echo "-- T1. a first build left incomplete, the /etc copy edited, the timer finishes it pinned"
fresh_rig; touch "$R/setup/IFAIL-40-c"; commit "t1: 40 fails"
echo disabled >"$SB/timer-state"
run bash "$B" --role portable --no-reboot
check "T1 bootstrap: incomplete (3)" [ "$RC" = 3 ]
check "T1 05-config installed the seed" grep -q "05: installed config/station.yml" "$SB/out.txt"
check "T1 no seed left in any worktree" [ "$(seeds)" = 0 ]
edit_etc edited-t1
run bash "$U"
check "T1 the timer ran the pinned first build (exit 3)" rc_has 3 "finishing the first build" "$SB/out.txt"
check "T1 /etc kept the edit" [ "$(etc_get)" = "edited-t1 4" ]

echo "-- T2. a built rig, the /etc copy edited, a candidate rolls back to the bootstrap's tree"
fresh_rig; echo "# t2" >>"$R/setup/steps/00-a.sh"; commit "t2: good"; T2=$(sha)
run bash "$B" --role portable --no-reboot
check "T2 bootstrap applied (0)" [ "$RC" = 0 ]
check "T2 no seed left in any worktree" [ "$(seeds)" = 0 ]
edit_etc edited-t2
touch "$R/setup/FAIL-40-c"; commit "t2: bad"
run bash "$U"
check "T2 rolled back (2), rollback ok" [ "$RC/$(S 's["rollback"]["result"]')" = "2/ok" ]
check "T2 the rollback re-ran 05-config from the applied tree" globbed "$SB/log/*/rollback-05-config.log"
check "T2 /etc kept the edit through the rollback" [ "$(etc_get)" = "edited-t2 4" ]
rm -f "$R/setup/FAIL-40-c"; commit "t2: fixed"

echo "-- T3. a bootstrap re-run at the applied commit, no --set and no --config"
edit_etc edited-t3
AW=$(readlink -f "$SB/opt/applied")
run bash "$AW/setup/bootstrap.sh" --role portable --no-reboot
check "T3 re-run applied (0) at the same commit, in the same worktree" \
  [ "$RC $(S 's["applied_rev"]') $(readlink -f "$SB/opt/applied")" = "0 $T2 $AW" ]
check "T3 05-config kept the installed copy" grep -q "05: no config/station.yml; keeping the installed copy" "$SB/out.txt"
check "T3 /etc kept the edit" [ "$(etc_get)" = "edited-t3 4" ]

echo "-- T4. the control: a bootstrap re-run WITH --set does write /etc, from the edited copy"
run bash "$AW/setup/bootstrap.sh" --role portable --no-reboot --set archive.min_free_gb=9
check "T4 applied (0)" [ "$RC" = 0 ]
check "T4 --set reached /etc, and the earlier edit is kept" [ "$(etc_get)" = "edited-t3 9" ]
check "T4 no seed left in any worktree" [ "$(seeds)" = 0 ]

echo "-- T5. the timer applies a new candidate: /etc is untouched"
run bash "$U"
check "T5 timer applied stable's tip (0)" [ "$RC $(S 's["applied_rev"]')" = "0 $(sha)" ]
check "T5 /etc kept the edits" [ "$(etc_get)" = "edited-t3 9" ]

echo "-- X1. bootstrap re-run at the applied commit with --set, 00-a fails before 05: warned, /etc untouched"
AW=$(readlink -f "$SB/opt/applied"); touch "$AW/setup/IFAIL-00-a"
run bash "$AW/setup/bootstrap.sh" --role portable --no-reboot --set archive.min_free_gb=11
check "X1 rolled back (2)" [ "$RC" = 2 ]
check "X1 warned the input was discarded" grep -q "input was discarded" "$SB/out.txt"
check "X1 /etc untouched" [ "$(etc_get)" = "edited-t3 9" ]
check "X1 no seed left" [ "$(seeds)" = 0 ]
rm -f "$AW/setup/IFAIL-00-a"
echo "-- X2. set -e failure at stage steps before any step, re-run with --set: on_exit drops the seed before rollback"
# shellcheck disable=SC2016  # $CAND_WT is update.sh's text, matched and written literally
sed 's#^    run_steps "\$CAND_WT" "" || ok=0$#    [[ ! -e $CAND_WT/setup/BOOM ]]\n&#' "$REAL/setup/update.sh" >"$SB/patched.sh"
grep -q 'setup/BOOM' "$SB/patched.sh" || bad "X2 the patch point in update.sh was not found"
UPD_SRC=$SB/patched.sh remap_update >"$R/setup/update.sh"; commit "x2: boom-able"
run bash "$U"; check "X2 timer applied the boom-able commit" [ "$RC" = 0 ]
AW=$(readlink -f "$SB/opt/applied"); touch "$AW/setup/BOOM"
run bash "$AW/setup/bootstrap.sh" --role portable --no-reboot --set archive.min_free_gb=12
check "X2 stopped unexpectedly at stage steps" grep -q "stopped unexpectedly .* at stage steps" "$SB/out.txt"
check "X2 warned the input was discarded" grep -q "input was discarded" "$SB/out.txt"
check "X2 the rollback ran" grep -q "ROLLING BACK" "$SB/out.txt"
check "X2 /etc untouched by the rollback's 05" [ "$(etc_get)" = "edited-t3 9" ]
check "X2 no seed left" [ "$(seeds)" = 0 ]

echo "== Z. a portable with no update.soak_days (soak 0) takes stable's tip with the clock BEHIND its commit date"
fresh_rig; echo "# z" >>"$R/setup/steps/00-a.sh"; commit "z: built"
run bash "$B" --role portable --no-reboot
check "Z bootstrap applied (0), and the portable's station.yml carries no update.soak_days" \
  [ "$RC/$(grep -c soak_days "$SB/etc/station.yml")" = 0/0 ]
# A commit dated two days ahead: its age is negative, so only the short-circuit applies it (an
# "aged at least 0 days" test would wait two days).
future=$(date -u -d '+2 days' +%Y-%m-%dT%H:%M:%SZ)
echo "# z future" >>"$R/setup/steps/00-a.sh"; git -C "$R" add -A
GIT_COMMITTER_DATE=$future GIT_AUTHOR_DATE=$future gc commit -qm "z: future"; push main
run bash "$U"
check "Z the timer applied stable's future-dated tip (0)" [ "$RC $(S 's["applied_rev"]')" = "0 $(sha)" ]
check "Z said soak 0, from the portable's default" \
  grep -q "soak 0: the channel's tip is the candidate (the portable's default)" "$SB/out.txt"
check "Z status.json's channel is stable" [ "$(S 's["channel"]')" = stable ]

echo "== Y. update.soak_days in station.yml overrides the role default, both ways"
set_soak() { sed -i '/^update:/,$d' "$SB/etc/station.yml"; printf 'update:\n  soak_days: %s\n' "$1" >>"$SB/etc/station.yml"; }
dated() { # <days ago> <message>: a commit pushed to main and stable, which this rig first saw that
  # long ago: the soak counts from stable-tip-seen, not the commit date (ruled 2026-10-15)
  echo "# $2" >>"$R/setup/steps/00-a.sh"; git -C "$R" add -A
  gc commit -qm "$2"; push main
  printf '%s %s\n' "$(sha)" "$(( $(date +%s) - $1 * 86400 ))" >"$SB/var/stable-tip-seen"
}
echo "-- Y1. a stationary with update.soak_days: 0 takes a young tip; the label names the file"
fresh_rig; commit "y1: built"
run bash "$B" --role stationary --no-reboot --set position.latitude=1.5 --set position.longitude=2.5 --set position.altitude_m=3
check "Y1 stationary first build applied (0)" [ "$RC" = 0 ]
set_soak 0; dated 0 "y1: young"
run bash "$U"
check "Y1 soak 0 from the file: the young tip is the candidate (the gate then holds: 4)" \
  rc_has 4 "soak 0: the channel's tip is the candidate (update.soak_days in $SB/etc/station.yml)" "$SB/out.txt"
echo "-- Y2. an invalid update.soak_days (7d) is rejected; the stationary's default (0 since #47), so labeled"
set_soak 7d; dated 0 "y2: young"
run bash "$U"
check "Y2 warned: rejected, using 0, the stationary's default" \
  grep -q "update.soak_days '7d' in $SB/etc/station.yml is not a whole number of days; rejected, using 0, the stationary's default" "$SB/out.txt"
check "Y2 the young tip is the candidate under the default, labeled as the fallback (the gate then holds: 4)" \
  rc_has 4 "soak 0: the channel's tip is the candidate (the stationary's default; update.soak_days in $SB/etc/station.yml was rejected)" "$SB/out.txt"
echo "-- Y3. update.soak_days: 08 is 8 days (base 10, not a bad octal)"
set_soak 08; dated 7 "y3: 7 days old"
run bash "$U"
check "Y3 a 7-day-old tip waits under 8 days (exit 0)" rc_has 0 "under update.soak_days (8, update.soak_days in" "$SB/out.txt"
dated 9 "y3: 9 days old"
run bash "$U"
check "Y3 a 9-day-old tip is the candidate (the gate then holds: 4)" rc_has 4 "candidate: $(sha | cut -c1-12)" "$SB/out.txt"
echo "-- Y4. a portable with update.soak_days: 2 waits for a young tip"
fresh_rig; commit "y4: built"
run bash "$B" --role portable --no-reboot
Y4=$(sha)
set_soak 2; dated 0 "y4: young"
run bash "$U"
check "Y4 the portable's young tip waits (exit 0), applied unchanged" [ "$RC $(S 's["applied_rev"]')" = "0 $Y4" ]
check "Y4 the NOTE names the file's 2 days" grep -q "under update.soak_days (2, update.soak_days in" "$SB/out.txt"

echo "== RW. a rewound or a diverged stable: the timer refuses it (exit 0, status.json unchanged); --rev applies it"
fresh_rig; echo "# rw a" >>"$R/setup/steps/00-a.sh"; commit "rw: a"; RWA=$(sha)
run bash "$B" --role portable --no-reboot
check "RW bootstrap applied a (0)" [ "$RC $(S 's["applied_rev"]')" = "0 $RWA" ]
echo "# rw b" >>"$R/setup/steps/00-a.sh"; commit "rw: b"; RWB=$(sha)
run bash "$U"
check "RW the timer applied b, which descends from a (0)" [ "$RC $(S 's["applied_rev"]')" = "0 $RWB" ]
git -C "$R" push -q -f "$SB/src/origin.git" "$RWA:refs/heads/stable"
h=$(md5sum <"$SB/var/status.json"); m=$(mt); sleep 1
run env INVOCATION_ID=smoke bash "$U"
check "RW a rewound stable: refused, exit 0, status.json unchanged" [ "$RC/$(md5sum <"$SB/var/status.json")/$(mt)" = "0/$h/$m" ]
check "RW its line, at priority warning (<4>), names the --rev that applies it" \
  grep -q "^<4>ADSB-UPDATE-SKIPPED rewind: stable's tip ${RWA:0:12} does not descend from the applied ${RWB:0:12} .*sudo adsb-update --rev ${RWA:0:12}. Nothing was written" "$SB/out.txt"
check "RW applied-rev is still b" [ "$(cat "$SB/var/applied-rev")" = "$RWB" ]
run bash "$U" --check
check "RW --check: not pending (14), a timer run would refuse it" rc_has 14 "^not pending: a timer run would refuse it: " "$SB/out.txt"
run bash "$U" --retry
check "RW --retry refuses it too (0), applied still b" [ "$RC $(cat "$SB/var/applied-rev")" = "0 $RWB" ]
run bash "$U" --rev "$RWA"
check "RW --rev a applies the rewind on purpose (0)" [ "$RC $(S 's["applied_rev"]')" = "0 $RWA" ]
# Diverged: d on a, beside b, while b is applied (a squash or a rebase of what b was).
run bash "$U" --rev "$RWB"
git -C "$R" checkout -q -b rw-side "$RWA"; echo "# rw d" >>"$R/setup/steps/00-a.sh"; gc commit -qam "rw: d"; RWD=$(sha)
git -C "$R" checkout -q main
git -C "$R" push -q -f "$SB/src/origin.git" rw-side "$RWD:refs/heads/stable"
h=$(md5sum <"$SB/var/status.json"); m=$(mt); sleep 1
run bash "$U"
check "RW a diverged stable: refused, exit 0, status.json unchanged, b still applied" \
  [ "$RC/$(md5sum <"$SB/var/status.json")/$(mt)/$(cat "$SB/var/applied-rev")" = "0/$h/$m/$RWB" ]
check "RW its line says d does not descend from b" \
  grep -q "^ADSB-UPDATE-SKIPPED rewind: stable's tip ${RWD:0:12} does not descend from the applied ${RWB:0:12}" "$SB/out.txt"
run bash "$U" --rev "$RWD"
check "RW --rev d applies it (0)" [ "$RC $(S 's["applied_rev"]')" = "0 $RWD" ]
check "RW the portable (soak 0) never wrote stable-tip-seen" [ ! -e "$SB/var/stable-tip-seen" ]
echo "-- RW2. git cannot tell the ancestry (merge-base exits 128): a loud failure (1), nothing applied or written"
# A git on PATH that fails `merge-base` as a missing commit does (fatal, 128) and is the real git
# otherwise.
mkdir -p "$SB/gitfail"
# shellcheck disable=SC2016  # $@ and $a belong to the stub, expanded when it runs
printf '#!/usr/bin/env bash\nfor a in "$@"; do [[ $a == merge-base ]] && { echo "fatal: Not a valid commit name (stub)" >&2; exit 128; }; done\nexec %q "$@"\n' "$(command -v git)" >"$SB/gitfail/git"
chmod +x "$SB/gitfail/git"
echo "# rw e" >>"$R/setup/steps/00-a.sh"; commit "rw: e"
h=$(md5sum <"$SB/var/status.json"); m=$(mt); sleep 1
run env PATH="$SB/gitfail:$PATH" INVOCATION_ID=smoke bash "$U"
check "RW2 exit 1, status.json unchanged, applied-rev still d" \
  [ "$RC/$(md5sum <"$SB/var/status.json")/$(mt)/$(cat "$SB/var/applied-rev")" = "1/$h/$m/$RWD" ]
check "RW2 its line is at priority err (<3>) and says git could not tell" \
  grep -q "^<3>xx  FAIL: git could not tell whether stable's tip $(sha | cut -c1-12) descends from the applied ${RWD:0:12} (merge-base exit 128" "$SB/out.txt"
check "RW2 no refusal line: it is not taken for a rewind" lacks "ADSB-UPDATE-SKIPPED rewind" "$SB/out.txt"
run env PATH="$SB/gitfail:$PATH" bash "$U" --check
check "RW2 --check: 13, a timer run would fail too" rc_has 13 "^not pending: a timer run here would fail too, before any step: git could not tell" "$SB/out.txt"

echo "== W. the bootstrap on a recording rig: the maintenance window ends the session on a first build (PLAN §9e's (b))"
# hold_lock <cgroup path>: a flock process holds the recording lock (lslocks names its PID, which
# must stay alive), in a session of its own whose ID is writer.pid, so killing that group frees
# the lock; $SB/cgroup names its unit.
hold_lock() {
  mkdir -p "$SB/run"; : >>"$SB/run/recording.lock"; rm -f "$SB/writer.pid"
  printf '0::/%s\n' "$1" >"$SB/cgroup"
  # shellcheck disable=SC2016  # expanded by the child bash
  setsid bash -c 'echo $$ >"$1"; exec flock "$2" sleep 60' _ "$SB/writer.pid" "$SB/run/recording.lock" </dev/null >/dev/null 2>&1 &
  for _ in $(seq 1 50); do [[ -s $SB/writer.pid ]] && ! flock -n "$SB/run/recording.lock" true && break; sleep 0.1; done
}
drop_lock() { # ends hold_lock's process group, if the window's start did not
  if [[ -f $SB/writer.pid ]]; then kill -- "-$(cat "$SB/writer.pid")" 2>/dev/null; rm -f "$SB/writer.pid"; fi
  wait 2>/dev/null
}
at() { grep -nxF -- "$1" "$SB/systemctl.log" | sed -n "${2:-1}p" | cut -d: -f1; } # <call> [nth]: its line
last() { grep -nxF -- "$1" "$SB/systemctl.log" | tail -n1 | cut -d: -f1; }       # <call>: its last line
ascending() { local p=0 n; for n in "$@"; do [[ -n $n ]] && ((n > p)) || return 1; p=$n; done; }

echo "-- W1. first build, the writer holds the lock, the window is loaded: window, wait, build, close, reboot"
fresh_rig; echo "# w1" >>"$R/setup/steps/00-a.sh"; commit "w1"
echo enabled >"$SB/timer-state"; echo 00-a >"$SB/reboot-step"; echo loaded >"$SB/window-load"
printf 'activating\ninactive\n' >"$SB/update-states"
hold_lock system.slice/adsb-writer.service; : >"$SB/systemctl.log"
run bash "$B" --role portable
drop_lock
check "W1 applied (0) with the lock free, and rebooted" \
  [ "$RC/$(S 's["result"]')/$(grep -c 'FAKE REBOOT' "$SB/out.txt")" = 0/applied/1 ]
check "W1 said it ends the session through the window" grep -q "ending the session through the maintenance window, as ruled (PLAN §9e)" "$SB/out.txt"
check "W1 the wait saw the update activating, then finished" \
  grep -q "adsb-update.service is activating; waited" "$SB/out.txt"
check "W1 order: window started, update waited out, update.sh ran, window stopped, reboot" \
  ascending "$(at 'start adsb-pull-window.service')" "$(last 'show -p ActiveState --value adsb-update.service')" \
            "$(at 'is-enabled adsb-writer.service')" "$(at 'stop adsb-pull-window.service')" "$(at reboot)"
check "W1 the window was stopped once" [ "$(grep -cxF 'stop adsb-pull-window.service' "$SB/systemctl.log")" = 1 ]

echo "-- W2. first build, the writer holds the lock, no window unit: update.sh's refusal, nothing started"
fresh_rig; echo "# w2" >>"$R/setup/steps/00-a.sh"; commit "w2"
hold_lock system.slice/adsb-writer.service; : >"$SB/systemctl.log"
run bash "$B" --role portable
drop_lock
check "W2 refused (1), naming the writer" rc_has 1 "the recording lock is held by adsb-writer.service" "$SB/out.txt"
check "W2 says to stop the writer by hand where no window unit is loaded, and names no window to start" \
  lacks_has "sudo systemctl start adsb-" "no window unit is loaded on this rig, so stop the writer (sudo systemctl stop adsb-writer.service) and run the bootstrap again" "$SB/out.txt"
check "W2 says why the bootstrap did not end it, and never that it would" \
  lacks_has "which ends it itself" "the bootstrap did not end it: neither adsb-maintenance-window.service nor adsb-pull-window.service is loaded" "$SB/out.txt"
check "W2 no window was started" lacks "^start adsb-pull-window.service$" "$SB/systemctl.log"

echo "-- W3. first build, a session scope holds the lock, the window is loaded: refusal naming it"
fresh_rig; echo "# w3" >>"$R/setup/steps/00-a.sh"; commit "w3"
echo loaded >"$SB/window-load"
hold_lock user.slice/user-1000.slice/session-4.scope; : >"$SB/systemctl.log"
run bash "$B" --role portable
drop_lock
check "W3 refused (1), naming session-4.scope" rc_has 1 "the recording lock is held by session-4.scope" "$SB/out.txt"
check "W3 the advice is to wait for that holder, not about the writer" \
  lacks_has "recording session is on" "session-4.scope (PID [0-9]*) holds the lock; wait for it to finish, then run the bootstrap again" "$SB/out.txt"
check "W3 no window was started" lacks "^start adsb-pull-window.service$" "$SB/systemctl.log"

echo "-- W4. a built rig, the writer holds the lock, the window is loaded: refusal as before"
fresh_rig; echo "# w4" >>"$R/setup/steps/00-a.sh"; commit "w4"
run bash "$B" --role portable --no-reboot
check "W4 the first build applied (0)" [ "$RC" = 0 ]
echo loaded >"$SB/window-load"
hold_lock system.slice/adsb-writer.service; : >"$SB/systemctl.log"
run bash "$B" --role portable
drop_lock
check "W4 refused (1), naming the writer" rc_has 1 "the recording lock is held by adsb-writer.service" "$SB/out.txt"
check "W4 says the bootstrap ends a session only on a first build" \
  grep -q "the bootstrap did not end it: this rig already has a build" "$SB/out.txt"
check "W4 no window was started" lacks "^start adsb-pull-window.service$" "$SB/systemctl.log"
check "W4 the hand route names the window unit that is loaded (the old name here)" \
  lacks_has "systemctl start adsb-maintenance-window.service" "start the maintenance window (sudo systemctl start adsb-pull-window.service), run the bootstrap again" "$SB/out.txt"

echo "-- W4s. a built stationary, the writer holds the lock, a run by hand (--rev): PLAN §9i's hand route, no window"
fresh_rig; echo "# w4s" >>"$R/setup/steps/00-a.sh"; commit "w4s"
run bash "$B" --role stationary --no-reboot --set position.latitude=1.5 --set position.longitude=2.5 --set position.altitude_m=3
check "W4s the first build applied (0)" [ "$RC" = 0 ]
echo loaded >"$SB/window-load"
hold_lock system.slice/adsb-writer.service; : >"$SB/systemctl.log"
run bash "$U" --rev "$(sha)"
drop_lock
check "W4s refused (1), naming the writer" rc_has 1 "the recording lock is held by adsb-writer.service" "$SB/out.txt"
check "W4s the hand route is PLAN §9i's: stop the writer, then start the update" \
  grep -qF "writer (sudo systemctl stop adsb-writer.service), then run the update (sudo systemctl start adsb-update.service)." "$SB/out.txt"
check "W4s it never tells a stationary's login to start a window" lacks "sudo systemctl start adsb-[a-z-]*window" "$SB/out.txt"

echo "-- W5. the window cannot be started: the writer is started again, exit 1, update.sh never runs"
fresh_rig; echo "# w5" >>"$R/setup/steps/00-a.sh"; commit "w5"
echo loaded >"$SB/window-load"; touch "$SB/window-start-fails"
hold_lock system.slice/adsb-writer.service; : >"$SB/systemctl.log"
run bash "$B" --role portable
drop_lock
check "W5 exit 1" [ "$RC" = 1 ]
check "W5 the writer was started again, --no-block" grep -qxF "start --no-block adsb-writer.service" "$SB/systemctl.log"
check "W5 update.sh did not run" lacks "running .*/update.sh --bootstrap" "$SB/out.txt"
check "W5 the window that failed to start was not stopped" lacks "^stop adsb-pull-window.service$" "$SB/systemctl.log"

echo "-- W6. the window's update is only queued at first (inactive, with a start job): the wait goes on"
fresh_rig; echo "# w6" >>"$R/setup/steps/00-a.sh"; commit "w6"
echo loaded >"$SB/window-load"; printf 'inactive\ninactive\n' >"$SB/update-states"
echo "7 adsb-update.service start waiting" >"$SB/update-jobs"
hold_lock system.slice/adsb-writer.service; : >"$SB/systemctl.log"
run bash "$B" --role portable
drop_lock
check "W6 applied (0)" [ "$RC/$(S 's["result"]')" = 0/applied ]
check "W6 the wait reported the queued start job" \
  grep -q "adsb-update.service is inactive (a start job queued); waited" "$SB/out.txt"
check "W6 a second poll, with no job, came before update.sh ran" \
  ascending "$(at 'list-jobs --no-legend adsb-update.service' 2)" "$(at 'is-enabled adsb-writer.service')"

echo "-- W7. the window's pinned run completes the build: an ordinary update follows, and no reboot"
fresh_rig; touch "$R/setup/IFAIL-40-c"; commit "w7: pin fails"; W7A=$(sha)
run bash "$B" --role portable --no-reboot
check "W7 the first build is incomplete at the pin (3)" [ "$RC/$(S 's["result"]')" = 3/incomplete ]
rm -f "$R/setup/IFAIL-40-c"; commit "w7: fixed"; W7B=$(sha)
echo enabled >"$SB/timer-state"; echo 00-a >"$SB/reboot-step"; echo loaded >"$SB/window-load"
echo "$W7A" >"$SB/window-applies"
hold_lock system.slice/adsb-writer.service; : >"$SB/systemctl.log"
run bash "$B" --role portable
drop_lock
check "W7 the log line names both commits" \
  grep -qF "the window's pinned run completed the build at ${W7A:0:12}; this bootstrap now applies ${W7B:0:12} as an ordinary update" "$SB/out.txt"
check "W7 no reboot, and the reason names the window's build" \
  lacks_has "FAKE REBOOT" "the maintenance window's pinned run completed the build at ${W7A:0:12} during this bootstrap, and a bootstrap never reboots once applied exists" "$SB/out.txt"
check "W7 update.sh applied the bootstrap's commit as an ordinary update (no foundation)" \
  [ "$(S 's["result"]+" "+s["applied_rev"]')/$(grep -c 'foundation marker' "$SB/out.txt")" = "applied $W7B/0" ]

echo "-- W8. first build, the writer holds the lock, the window is loaded, the clock would refuse the writer's restart: nothing opened (ruled 2026-11-11 19:01)"
fresh_rig; echo "# w8" >>"$R/setup/steps/00-a.sh"; commit "w8"
echo loaded >"$SB/window-load"; echo 2 >"$SB/clock-rc"
hold_lock system.slice/adsb-writer.service; : >"$SB/systemctl.log"
run bash "$B" --role portable
drop_lock
check "W8 exit 1, carrying the preflight's NOT READY line" \
  rc_has 1 "clock-preflight would refuse the writer's restart after the maintenance window (exit 2: NOT READY: the clock is not disciplined" "$SB/out.txt"
check "W8 the check ran, and no window was started or stopped" \
  [ "$(wc -l <"$SB/clock-preflight.log")/$(grep -cE '^(start|stop) adsb-pull-window.service$' "$SB/systemctl.log")" = 1/0 ]
check "W8 update.sh did not run, and nothing was built" \
  [ "$(grep -c 'running .*/update.sh --bootstrap' "$SB/out.txt")/$([ -e "$SB/opt/applied" ] && echo applied)" = 0/ ]
rm -f "$SB/clock-rc"

echo "== CK. adsb-update --check: no lock, nothing written, one line on stdout (PLAN §9f, §9e's (a))"
# snap: what a run that writes would change: the state, log and run directories, and the worktrees.
snap() { find "$SB/var" "$SB/log" "$SB/run" "$SB/opt/worktrees" -maxdepth 2 -printf '%p %s %T@\n' 2>/dev/null | sort | md5sum; }
ck() { RC=0; bash "$U" --check >"$SB/ck.out" 2>"$SB/ck.err" || RC=$?; }
rc_line() { [ "$RC" = "$1" ] && [ "$(wc -l <"$SB/ck.out")" = 1 ] && grep -qxF -- "$2" "$SB/ck.out"; } # <rc> <the one line>

echo "-- CK1. a built rig, the channel unchanged: not pending (10)"
fresh_rig; echo "# ck" >>"$R/setup/steps/00-a.sh"; commit "ck: built"; CK=$(sha)
run bash "$B" --role portable --no-reboot
s0=$(snap); ck
check "CK1 exit 10, one line: unchanged" rc_line 10 "not pending: stable is still ${CK:0:12}, which is applied"
check "CK1 wrote nothing" [ "$(snap)" = "$s0" ]

echo "-- CK2. a new commit on stable, with the writer holding the recording lock: pending (0); the lock is not taken"
echo "# ck2" >>"$R/setup/steps/00-a.sh"; commit "ck2"; CK2=$(sha)
hold_lock system.slice/adsb-writer.service
s0=$(snap); ck
drop_lock
check "CK2 exit 0, one line: pending" rc_line 0 "pending: stable's tip ${CK2:0:12} is the candidate; applied is ${CK:0:12}"
check "CK2 wrote nothing" [ "$(snap)" = "$s0" ]
check "CK2 the portable ran no gate" lacks "the stationary's gate" "$SB/ck.err"

echo "-- CK2s. the same pending commit on a stationary whose §9h gate holds (no preflights, nothing on readsb's 30005 here): 15"
sed -i 's/^  role: portable$/  role: stationary/' "$SB/etc/station.yml"
s0=$(snap); ck
sed -i 's/^  role: stationary$/  role: portable/' "$SB/etc/station.yml"
check "CK2s exit 15, one line naming the held checks and the candidate" \
  rc_has 15 "^gate holds: PLAN §9h's gate would hold it back (.*readsb-30005 no answer.*); [a-z]*'s tip ${CK2:0:12} is the candidate, applied is ${CK:0:12}, and a window would change nothing$" "$SB/ck.out"
check "CK2s one line on stdout, the gate named on stderr, the rig's state untouched" \
  [ "$(wc -l <"$SB/ck.out")/$(grep -c "the stationary's gate" "$SB/ck.err")/$([ "$(snap)" = "$s0" ] && echo same)" = "1/1/same" ]

echo "-- CK3. a commit that rolls back: inside its 24 h backoff, not pending (11)"
touch "$R/setup/FAIL-40-c"; commit "ck3: bad"; CK3=$(sha)
run bash "$U"
check "CK3 the timer rolled it back (2)" [ "$RC" = 2 ]
s0=$(snap); ck
check "CK3 exit 11, the backoff named" rc_has 11 "^not pending: ${CK3:0:12} was rolled_back at " "$SB/ck.out"
check "CK3 wrote nothing" [ "$(snap)" = "$s0" ]
rm -f "$R/setup/FAIL-40-c"; commit "ck3: fixed"

echo "-- CK4. offline: not pending (12)"
mv "$SB/src/origin.git" "$SB/src/gone.git"; ck; mv "$SB/src/gone.git" "$SB/src/origin.git"
check "CK4 exit 12, the fetch named" rc_has 12 "^not pending: the fetch failed" "$SB/ck.out"

echo "-- CK8. SIGTERM during --check's fetch (one that hangs): it ends at once, 143, nothing on stdout"
touch "$SB/slow-fetch"
t0=$SECONDS
bash "$U" --check >"$SB/ck.out" 2>"$SB/ck.err" &
ckpid=$!
sleep 1.5; kill -TERM "$ckpid"; RC=0; wait "$ckpid" || RC=$?
ck_el=$((SECONDS - t0))
rm -f "$SB/slow-fetch"
check "CK8 exit 143 within 5 s, not after the 30 s fetch (took ${ck_el} s)" [ "$RC/$((ck_el < 5))" = 143/1 ]
check "CK8 nothing on stdout" [ ! -s "$SB/ck.out" ]

echo "-- CK5. usage; and no build on the rig: a timer run would fail there too (13)"
run bash "$U" --check --retry; check "CK5 --check --retry: 64" [ "$RC" = 64 ]
fresh_rig; printf 'station:\n  role: portable\n' >"$SB/etc/station.yml"
ck
check "CK5 no build: exit 13, saying a timer run would fail too" \
  rc_has 13 "^not pending: a timer run here would fail too, before any step: no build on this rig" "$SB/ck.out"

echo "-- CK6. an incomplete first build: pending (0) with the ruled reason line, offline too"
fresh_rig; touch "$R/setup/IFAIL-40-c"; commit "ck6: 40 fails"; CK6=$(sha)
run bash "$B" --role portable --no-reboot
check "CK6 the bootstrap left it incomplete (3)" [ "$RC" = 3 ]
fin=$(S 's["finished_at"]')
mv "$SB/src/origin.git" "$SB/src/gone.git"; s0=$(snap); ck; mv "$SB/src/gone.git" "$SB/src/origin.git"
check "CK6 exit 0, the reason line exactly" rc_line 0 \
  "pending: the first build is incomplete at ${CK6:0:12}; the last run failed 40-c at $fin; the window retries this same commit, and a fix on main does not reach it"
check "CK6 wrote nothing" [ "$(snap)" = "$s0" ]

echo "-- CK7. the same incomplete build with a dangling applied: --check and the timer agree that it fails"
ln -sfn worktrees/nowhere "$SB/opt/applied"
ck
check "CK7 --check: 13, naming the dangling applied" \
  rc_has 13 "^not pending: a timer run here would fail too, before any step: applied is dangling and applied-rev is unusable" "$SB/ck.out"
run bash "$U"
check "CK7 the timer run: failed (1), the same reason recorded" \
  [ "$RC/$(S 's["result"]+"|"+s["failed_step"]')" = "1/failed|applied is dangling and applied-rev is unusable" ]
rm -f "$SB/opt/applied" "$R/setup/IFAIL-40-c"; commit "ck7: done"

echo "== HU. the home-gated opener (bin/adsb-home-update) behind its predicate (bin/adsb-at-home)"
# The SSID carries a colon and a backslash. bin/adsb-at-home reads nmcli's ssid-hex field, so the
# stub prints each SSID as the hex of its bytes.
SSID='Sec:ret\Home'
hexof() { printf '%s' "$1" | od -An -tx1 | tr -d ' \n' | tr a-f A-F; }
SSID_HEX=$(hexof "$SSID")
set_home() { sed -i '/^update:/,$d' "$SB/etc/station.yml"; printf 'update:\n  home_ssid: "Sec:ret\\\\Home"\n' >>"$SB/etc/station.yml"; }
at_home() { printf 'no:%s\nyes:%s\nno:%s\n' "$(hexof Neighbor)" "$SSID_HEX" "$(hexof Neighbor)" >"$SB/nmcli.out"; }
# unit_run: as adsb-home-update.service runs them: the ExecCondition=, then, only if it passed,
# the opener, with the unit's Environment= paths, and its unit reading activating meanwhile. Every
# output is kept for the SSID checks.
unit_run() {
  RC=0
  touch "$SB/writer-returns"
  {
    ADSB_HOME_STATE=$SB/home/home-update-state bash "$AH" \
      && { touch "$SB/opener-active"
           ADSB_WINDOW_MARK=$SB/home/window-opened-by ADSB_RECORDING_LOCK=$SB/run/recording.lock \
             ADSB_HOME_STATE=$SB/home/home-update-state bash "$OP"; }
  } >"$SB/out.txt" 2>&1 || RC=$?
  rm -f "$SB/opener-active" "$SB/writer-returns"
  drop_lock
  cat "$SB/out.txt" >>"$SB/hu-all.txt"
}
# op_run [no-writer]: the opener alone, as the stationary's unit runs it (no ExecCondition=); the
# writer takes the lock again after the close unless no-writer.
op_run() {
  RC=0
  touch "$SB/opener-active"; [[ ${1:-} == no-writer ]] || touch "$SB/writer-returns"
  ADSB_WINDOW_MARK=$SB/home/window-opened-by ADSB_RECORDING_LOCK=$SB/run/recording.lock bash "$OP" >"$SB/out.txt" 2>&1 || RC=$?
  rm -f "$SB/opener-active" "$SB/writer-returns"
  drop_lock
}
none_fired() { [ ! -s "$SB/updater.log" ] && lacks "^start adsb-maintenance-window.service$" "$SB/systemctl.log"; }
# hu_line: the run's one ADSB-HOME-UPDATE line matches, and there is exactly one.
hu_line() { [ "$(grep -c '^ADSB-HOME-UPDATE ' "$SB/out.txt")" = 1 ] && grep -q -- "$1" "$SB/out.txt"; }
state_is() { [ "$(cut -d' ' -f1 "$SB/home/home-update-state" 2>/dev/null)" = "$1" ]; }
: >"$SB/hu-all.txt"

fresh_rig; echo "# hu" >>"$R/setup/steps/00-a.sh"; commit "hu: built"; HU=$(sha)
run bash "$B" --role portable --no-reboot
echo "# hu2" >>"$R/setup/steps/00-a.sh"; commit "hu2: pending"; HU2=$(sha)
at_home; : >"$SB/systemctl.log"

echo "-- HU1. update.home_ssid as the template has it (empty): off, and nothing fires"
unit_run
check "HU1 exit 1, one tagged line: off" hu_line "^ADSB-HOME-UPDATE off: update.home_ssid is "
check "HU1 the opener never ran" [ "$RC/$(wc -l <"$SB/out.txt")" = 1/1 ]
check "HU1 nothing fired: no --check, no window" none_fired
check "HU1 nmcli was not even asked" [ ! -s "$SB/nmcli.log" ]
check "HU1 the banner's state file says off" state_is off

echo "-- HU2. at home, a window already open: the ruled guard, nothing opened"
set_home; touch "$SB/window-active"
unit_run
rm -f "$SB/window-active"
check "HU2 at home, then window-active (0)" [ "$RC/$(head -n1 "$SB/out.txt")" = "0/at home" ]
check "HU2 one line: nothing to open" hu_line "^ADSB-HOME-UPDATE window-active: a maintenance window (adsb-maintenance-window.service) is already active, so there is nothing to open$"
check "HU2 no --check ran, no window was started" none_fired
check "HU2 no marker" [ ! -e "$SB/home/window-opened-by" ]
check "HU2 the state file says at-home" state_is at-home

echo "-- HU3. at home, adsb-update.service already running: nothing opened"
touch "$SB/update-active"
unit_run
rm -f "$SB/update-active"
check "HU3 update-running (0)" hu_line "^ADSB-HOME-UPDATE update-running: adsb-update.service is already running, so there is nothing to open$"
check "HU3 nothing fired" none_fired

echo "-- HU3b. at home, the recording lock held by a login's scope, not the writer: lock-held, nothing opened"
hold_lock user.slice/user-1000.slice/session-4.scope
unit_run
drop_lock; rm -f "$SB/cgroup"
check "HU3b lock-held (0), naming the holder" hu_line "^ADSB-HOME-UPDATE lock-held: the recording lock is held by session-4.scope, not the writer"
check "HU3b nothing fired" none_fired

echo "-- HU4. at home, an update pending: the marker, the window, the dispatch, the end, the close"
touch "$SB/window-runs-update"; : >"$SB/systemctl.log"
unit_run
rm -f "$SB/window-runs-update"
check "HU4 exit 0, one line: opened-applied, carrying --check's line and the outcome" \
  hu_line "^ADSB-HOME-UPDATE opened-applied: pending: stable's tip ${HU2:0:12} is the candidate; applied is ${HU:0:12}; adsb-update.service ran ([0-9]* s), exit 0, status.json: applied; the window is closed"
check "HU4 --check ran once" [ "$(cat "$SB/updater.log")" = "--check" ]
check "HU4 order: InvocationID read, the window started, the dispatch seen, the window stopped" \
  ascending "$(at 'show -p InvocationID --value adsb-update.service')" "$(at 'start adsb-maintenance-window.service')" \
            "$(last 'show -p InvocationID --value adsb-update.service')" "$(at 'stop adsb-maintenance-window.service')"
check "HU4 the marker is gone" [ ! -e "$SB/home/window-opened-by" ]
check "HU4 the line ends with the gap: the writer back on the lock" grep -q "; the window is closed, and its end starts the writer; writer off [0-9]* s, recording again$" "$SB/out.txt"
check "HU4 the window's update applied it, trigger window, opened_by adsb-home-update" \
  [ "$(S 's["result"]+" "+s["applied_rev"]+" "+s["trigger"]+" "+s["opened_by"]')" = "applied $HU2 window adsb-home-update" ]

echo "-- HU5. at home, nothing pending: not-pending, nothing opened"
: >"$SB/updater.log"; : >"$SB/systemctl.log"
unit_run
check "HU5 not-pending (0), carrying --check's line" \
  hu_line "^ADSB-HOME-UPDATE not-pending: not pending: stable is still ${HU2:0:12}, which is applied$"
check "HU5 no window was started" lacks "^start adsb-maintenance-window.service$" "$SB/systemctl.log"

echo "-- HU6. not at home (a hotspot): one tagged line, nothing fires"
printf 'yes:%s\nno:%s\n' "$(hexof Hotspot)" "$SSID_HEX" >"$SB/nmcli.out"; : >"$SB/updater.log"; : >"$SB/systemctl.log"
unit_run
check "HU6 not-at-home (1), one tagged line" hu_line "^ADSB-HOME-UPDATE not-at-home: "
check "HU6 exit 1, the opener never ran" [ "$RC/$(wc -l <"$SB/out.txt")" = 1/1 ]
check "HU6 nothing fired" none_fired
at_home

echo "-- HU7. status.json's trigger and opened_by: a window by hand, a stale marker, no window"
echo "# hu7" >>"$R/setup/steps/00-a.sh"; commit "hu7"
touch "$SB/window-active"; run bash "$U"; rm -f "$SB/window-active"
check "HU7 inside a window with no marker: trigger window, opened_by hand" \
  [ "$RC/$(S 's["trigger"]+" "+s["opened_by"]')" = "0/window hand" ]
echo "# hu7s" >>"$R/setup/steps/00-a.sh"; commit "hu7s"
echo adsb-home-update >"$SB/home/window-opened-by"; touch "$SB/window-active"
run bash "$U"; rm -f "$SB/window-active" "$SB/home/window-opened-by"
check "HU7 a stale marker with no opener running: opened_by hand" \
  [ "$RC/$(S 's["trigger"]+" "+s["opened_by"]')" = "0/window hand" ]
echo "# hu7b" >>"$R/setup/steps/00-a.sh"; commit "hu7b"
run bash "$U"
check "HU7 outside any window: both null" [ "$RC/$(S 'str(s["trigger"])+" "+str(s["opened_by"])')" = "0/None None" ]

echo "-- HU10. the window's start returns BEFORE its update is dispatched (asynchronous), the writer recording"
echo "# hu10" >>"$R/setup/steps/00-a.sh"; commit "hu10"; HU10=$(sha)
hold_lock system.slice/adsb-writer.service
touch "$SB/window-async-update"; : >"$SB/systemctl.log"; : >"$SB/updater.log"
unit_run
rm -f "$SB/window-async-update"; drop_lock; rm -f "$SB/cgroup"
check "HU10 opened-applied (0): it waited for the dispatch, then the end" \
  hu_line "^ADSB-HOME-UPDATE opened-applied: pending: stable's tip ${HU10:0:12} is the candidate; .*exit 0, status.json: applied; the window is closed"
check "HU10 InvocationID was polled more than once before the dispatch" \
  [ "$(grep -cxF 'show -p InvocationID --value adsb-update.service' "$SB/systemctl.log")" -gt 2 ]
check "HU10 the update's record names the opener" [ "$(S 's["applied_rev"]+" "+s["opened_by"]')" = "$HU10 adsb-home-update" ]

echo "-- HU11. the window starts, but no update is ever dispatched: error, not-dispatched, the window closed"
echo "# hu11" >>"$R/setup/steps/00-a.sh"; commit "hu11"
: >"$SB/systemctl.log"
unit_run
check "HU11 error (1): not dispatched, so no update ran" \
  hu_line "^ADSB-HOME-UPDATE error: opened the maintenance window (pending: .*), but adsb-update.service was not dispatched within 4 s, so no update ran; the window is closed"
check "HU11 exit 1, the window stopped, the marker gone" \
  [ "$RC/$(grep -cxF 'stop adsb-maintenance-window.service' "$SB/systemctl.log")/$([ -e "$SB/home/window-opened-by" ] && echo marker)" = "1/1/" ]

# hu_clean: no output, log, state or run file holds the SSID, as text, escaped or in hex (the
# fixtures aside).
hu_clean() {
  local f files=()
  for f in "$SB/hu-all.txt" "$SB/systemctl.log" "$SB/updater.log" "$SB/window-update.out" "$SB/var" "$SB/log" "$SB/run" "$SB/home"; do
    [[ -e $f ]] && files+=("$f")
  done
  ! grep -rqiF -e "$SSID" -e 'Sec\:ret' -e "$SSID_HEX" "${files[@]}" && [ "$(sort -u "$SB/nmcli.log")" = "-t -f active,ssid-hex dev wifi list --rescan no" ]
}
check "HU8 the SSID is in no output, log, status or run file, and never on nmcli's command line" hu_clean

echo "-- HU9. an incomplete first build: the opener's line carries --check's reason line"
fresh_rig; touch "$R/setup/IFAIL-40-c"; commit "hu9: 40 fails"; HU9=$(sha)
run bash "$B" --role portable --no-reboot
fin=$(S 's["finished_at"]')
set_home; at_home; touch "$SB/window-runs-update"
unit_run
rm -f "$SB/window-runs-update"
check "HU9 opened-incomplete, carrying the reason line" \
  hu_line "^ADSB-HOME-UPDATE opened-incomplete: pending: the first build is incomplete at ${HU9:0:12}; the last run failed 40-c at $fin; the window retries this same commit, and a fix on main does not reach it; adsb-update.service ran ([0-9]* s), exit 3, status.json: incomplete"
check "HU9 exit 1: the update is not done" [ "$RC" = 1 ]
check "HU9 the window's pinned run recorded itself, opened by the opener" \
  [ "$(S 's["result"]+" "+s["candidate_rev"]+" "+s["opened_by"]')" = "incomplete $HU9 adsb-home-update" ]
check "HU9 the SSID went nowhere" hu_clean

echo "-- BN. the login banner, with station.yml unreadable to its user: role from status.json, home update from the state file"
chmod 000 "$SB/etc/station.yml"; echo loaded >"$SB/home-timer-load"
RC=0; bash "$BN" >"$SB/banner.txt" 2>&1 || RC=$?
chmod 600 "$SB/etc/station.yml"
check "BN exit 0, and the trap line names --role portable, from status.json" \
  rc_has 0 "run the bootstrap again, one command (BUILD.md §8): curl -fsSL .* | sudo bash -s -- --role portable$" "$SB/banner.txt"
check "BN the first trap line names the pin" grep -q "^  first build: incomplete at ${HU9:0:12}; every home window retries this same commit (the pin)" "$SB/banner.txt"
check "BN home update: on, at home, with its time" grep -q '^  home update: on; last check: at home (as of 20' "$SB/banner.txt"
check "BN the window's opener named in the last update line" grep -q "in a maintenance window opened by adsb-home-update)$" "$SB/banner.txt"
check "BN no SSID" lacks "Sec" "$SB/banner.txt"
check "BN the preflights' lines sit under the update run's time, not read as now" \
  grep -q "^  preflights as of the last update run ($(S 's["finished_at"]')), not now:$" "$SB/banner.txt"

echo "-- HU12. a dangling applied: the opener's line says plainly that a timer run would fail"
ln -sfn worktrees/nowhere "$SB/opt/applied"; : >"$SB/systemctl.log"
unit_run
rm -f "$SB/opt/applied" "$R/setup/IFAIL-40-c"
check "HU12 run-would-fail (1), the reason named" \
  hu_line "^ADSB-HOME-UPDATE run-would-fail: not pending: a timer run here would fail too, before any step: applied is dangling and applied-rev is unusable"
check "HU12 exit 1, nothing opened" [ "$RC/$(grep -c '^start adsb-maintenance-window.service$' "$SB/systemctl.log")" = 1/0 ]

echo "-- HU13. at home, an update pending, but the clock would refuse the writer's restart: clock-not-ready, nothing opened"
fresh_rig; echo "# hu13" >>"$R/setup/steps/00-a.sh"; commit "hu13: built"
run bash "$B" --role portable --no-reboot
set_home; at_home
echo "# hu13b" >>"$R/setup/steps/00-a.sh"; commit "hu13b: pending"
echo 2 >"$SB/clock-rc"; : >"$SB/systemctl.log"; : >"$SB/updater.log"; : >"$SB/clock-preflight.log"
unit_run
check "HU13 clock-not-ready (1), carrying --check's line and the preflight's reason" \
  hu_line "^ADSB-HOME-UPDATE clock-not-ready: an update is pending (pending: stable's tip .*), but clock-preflight would refuse the writer's restart after the window (exit 2: NOT READY: the clock is not disciplined: chrony has no reference (Reference ID 00000000)); nothing opened, and the writer keeps recording$"
check "HU13 exit 1; --check and the clock check ran, no window was started, no marker" \
  [ "$RC/$(cat "$SB/updater.log")/$(wc -l <"$SB/clock-preflight.log")/$(grep -c '^start adsb-maintenance-window.service$' "$SB/systemctl.log")/$([ -e "$SB/home/window-opened-by" ] && echo marker)" = "1/--check/1/0/" ]
rm -f "$SB/clock-rc"
echo "-- HU14. the same, the clock passing: the window opens as before"
touch "$SB/window-runs-update"; : >"$SB/systemctl.log"
unit_run
rm -f "$SB/window-runs-update"
check "HU14 opened-applied (0)" hu_line "^ADSB-HOME-UPDATE opened-applied: "

echo "-- BN2. the login banner: the writer's clock in HOLDOVER gets a line of its own, claiming recording only while the writer is active"
printf '%s\n' '{"state": "recording", "current_file": "2026-11-11/x.beast.pcap.part", "frames_in_file": 7,' \
  ' "updated_at": "2026-11-11T20:00:00Z", "clock": {"state": "HOLDOVER", "ref_age_s": "19800",' \
  ' "bound_ms": "60.000", "reason": null, "checked_at": "2026-11-11T20:00:00Z"}}' >"$SB/var/writer.json"
touch "$SB/writer-active"
RC=0; bash "$BN" >"$SB/banner.txt" 2>&1 || RC=$?
check "BN2 the writer active: exit 0, still recording, and the absent field reads unknown, not None" \
  rc_has 0 "^  CLOCK HOLDOVER: chrony's reference was last updated 19800 s ago, unknown source(s) selected; error bound 60.000 ms (as of 2026-11-11T20:00:00Z); the writer is still recording, and the archive marks it$" "$SB/banner.txt"
rm -f "$SB/writer-active"
RC=0; bash "$BN" >"$SB/banner.txt" 2>&1 || RC=$?
check "BN2 the writer stopped (a crash, a window): the same line says it is not recording" \
  rc_has 0 "^  CLOCK HOLDOVER: .*; the writer is inactive now, not recording$" "$SB/banner.txt"
check "BN2 no None in the clock line" lacks "CLOCK HOLDOVER.*None" "$SB/banner.txt"
rm -f "$SB/var/writer.json"

echo "-- HU15. the stationary's run (no ExecCondition=), its §9h gate holding: gate-held (1), nothing opened"
echo "# hu15" >>"$R/setup/steps/00-a.sh"; commit "hu15"; HU15=$(sha)
sed -i 's/^  role: portable$/  role: stationary/' "$SB/etc/station.yml"; : >"$SB/systemctl.log"
op_run
sed -i 's/^  role: stationary$/  role: portable/' "$SB/etc/station.yml"
check "HU15 gate-held (1), carrying --check's line" \
  rc_has 1 "^ADSB-HOME-UPDATE gate-held: gate holds: PLAN §9h's gate would hold it back (.*); [a-z]*'s tip ${HU15:0:12} is the candidate" "$SB/out.txt"
check "HU15 no window was started, no marker" \
  [ "$(grep -c '^start adsb-maintenance-window.service$' "$SB/systemctl.log")/$([ -e "$SB/home/window-opened-by" ] && echo marker)" = "0/" ]

echo "-- HU16. the window's update exits 4 (the gate flipped after --check): opened-not-ready (1), the writer back"
echo 4 >"$SB/upd-force"; touch "$SB/window-runs-update"; : >"$SB/systemctl.log"
op_run
rm -f "$SB/upd-force" "$SB/window-runs-update"
check "HU16 opened-not-ready (1), exit 4 read, the gap reported" \
  rc_has 1 "^ADSB-HOME-UPDATE opened-not-ready: pending: .*adsb-update.service ran ([0-9]* s), exit 4.*; the window is closed, and its end starts the writer; writer off [0-9]* s, recording again$" "$SB/out.txt"

echo "-- HU17. the writer does not take the lock again after the close: NOT recording, at warning priority, exit the update's (0)"
echo "# hu17" >>"$R/setup/steps/00-a.sh"; commit "hu17"
touch "$SB/window-runs-update"; : >"$SB/systemctl.log"
INVOCATION_ID=smoke op_run no-writer
rm -f "$SB/window-runs-update"
check "HU17 exit 0 (the update applied): opened-applied at <4>, the writer NOT recording after the close" \
  rc_has 0 "^<4>ADSB-HOME-UPDATE opened-applied: .*; the window is closed, and its end starts the writer; writer NOT recording [0-9]* s after the close (the recording lock is free)$" "$SB/out.txt"
check "HU17 the writer's wait ran its whole bound (3 s here), not one look" \
  grep -q "writer NOT recording [3-9] s after the close" "$SB/out.txt"

echo "-- HU18. --check exits 11 (a backoff), 14 (a refused rewind) and 12 (the fetch failed): their own words, exit 0, nothing opened"
# bin/adsb-health counts the first two as held nights, alerts on rewind-refused, and lets fetch-failed
# change nothing (ruled 2026-11-30 22:10): the words are its input.
echo "11 skipped: smoke backoff" >"$SB/check-force"; : >"$SB/systemctl.log"
INVOCATION_ID=smoke op_run
check "HU18 backoff (0) at <5>, carrying --check's line" \
  rc_has 0 "^<5>ADSB-HOME-UPDATE backoff: skipped: smoke backoff$" "$SB/out.txt"
check "HU18 backoff: no window was started" lacks "^start adsb-maintenance-window.service$" "$SB/systemctl.log"
echo "14 rewind: smoke rewind" >"$SB/check-force"; : >"$SB/systemctl.log"
INVOCATION_ID=smoke op_run
rm -f "$SB/check-force"
check "HU18 rewind-refused (0) at <4>, carrying --check's line" \
  rc_has 0 "^<4>ADSB-HOME-UPDATE rewind-refused: rewind: smoke rewind$" "$SB/out.txt"
check "HU18 rewind-refused: no window was started" lacks "^start adsb-maintenance-window.service$" "$SB/systemctl.log"
echo "12 not pending: the fetch failed (smoke)" >"$SB/check-force"; : >"$SB/systemctl.log"
INVOCATION_ID=smoke op_run
rm -f "$SB/check-force"
check "HU18 fetch-failed (0) at <4>, not not-pending, carrying --check's line" \
  rc_has 0 "^<4>ADSB-HOME-UPDATE fetch-failed: not pending: the fetch failed (smoke)$" "$SB/out.txt"
check "HU18 fetch-failed: no window was started" lacks "^start adsb-maintenance-window.service$" "$SB/systemctl.log"

echo "== SEC. root writes only into the opener's own directory, never through a planted link"
# A victim file stands for /etc/passwd. On a rig the directory is root:root 0755; here it is the
# test user's, which both writers' remapped OWNER_UID accepts.
victim=$SB/victim; printf 'untouched\n' >"$victim"
fresh_rig; echo "# sec" >>"$R/setup/steps/00-a.sh"; commit "sec: built"
run bash "$B" --role portable --no-reboot
set_home; at_home
echo "# sec2" >>"$R/setup/steps/00-a.sh"; commit "sec2: pending"; SEC2=$(sha)

echo "-- SEC1. links planted at the state file and the marker: replaced, not followed"
rm -f "$SB/home/home-update-state" "$SB/home/window-opened-by"
ln -s "$victim" "$SB/home/home-update-state"; ln -s "$victim" "$SB/home/window-opened-by"
touch "$SB/window-runs-update"; : >"$SB/systemctl.log"
unit_run
rm -f "$SB/window-runs-update"
check "SEC1 the opener still applied the update (0), opened by the opener" \
  [ "$RC/$(S 's["applied_rev"]+" "+s["opened_by"]')" = "0/$SEC2 adsb-home-update" ]
check "SEC1 the victim is untouched" [ "$(cat "$victim")" = untouched ]
check "SEC1 the state file is now a plain file saying at-home, and the marker is gone" \
  [ "$([ -L "$SB/home/home-update-state" ] && echo link)/$(cut -d' ' -f1 "$SB/home/home-update-state")/$([ -e "$SB/home/window-opened-by" ] || [ -L "$SB/home/window-opened-by" ] && echo marker)" = "/at-home/" ]

echo "-- SEC2. the directory writable by others: the predicate refuses (cannot-tell), writes nothing"
echo "# sec3" >>"$R/setup/steps/00-a.sh"; commit "sec3: pending"
rm -f "$SB/home/home-update-state"; chmod 0777 "$SB/home"; : >"$SB/systemctl.log"; : >"$SB/updater.log"
unit_run
check "SEC2 cannot-tell (2), naming the directory" hu_line "^ADSB-HOME-UPDATE cannot-tell: $SB/home is not a directory owned by root and writable by root alone"
check "SEC2 exit 2, nothing written" [ "$RC/$(find "$SB/home" -mindepth 1 | wc -l)" = 2/0 ]
check "SEC2 nothing fired" none_fired
echo "-- SEC3. the same directory, the opener run directly: error, the marker not written"
RC=0
ADSB_WINDOW_MARK=$SB/home/window-opened-by ADSB_RECORDING_LOCK=$SB/run/recording.lock bash "$OP" >"$SB/out.txt" 2>&1 || RC=$?
chmod 0755 "$SB/home"
check "SEC3 error (1): it refuses the directory, and opens nothing" \
  hu_line "^ADSB-HOME-UPDATE error: $SB/home is not a directory owned by root and writable by root alone, so the marker is not written there and nothing is opened"
check "SEC3 exit 1, no marker" [ "$RC/$(find "$SB/home" -mindepth 1 | wc -l)" = 1/0 ]
check "SEC3 no --check, no window" none_fired
echo "-- SEC4. the directory replaced by a symlink: both refuse, nothing written where it points"
mv "$SB/home" "$SB/home.real"; mkdir -p "$SB/elsewhere"; ln -s "$SB/elsewhere" "$SB/home"
unit_run
check "SEC4 the predicate: cannot-tell (2)" [ "$RC/$(grep -c '^ADSB-HOME-UPDATE cannot-tell: ' "$SB/out.txt")" = 2/1 ]
RC=0
ADSB_WINDOW_MARK=$SB/home/window-opened-by ADSB_RECORDING_LOCK=$SB/run/recording.lock bash "$OP" >"$SB/out.txt" 2>&1 || RC=$?
check "SEC4 the opener: error (1)" hu_line "^ADSB-HOME-UPDATE error: $SB/home is not a directory owned by root"
check "SEC4 nothing was written where the link points" [ "$RC/$(find "$SB/elsewhere" -mindepth 1 | wc -l)" = 1/0 ]
rm -f "$SB/home"; mv "$SB/home.real" "$SB/home"
echo
echo "== TS. step 70's verify of the opener timer (ruled 2026-10-09): one snapshot, decided on SubState, no wait on its run"
# The real step's DAILY_AT and four functions, with lib.sh's four output helpers; each extraction
# is checked, so a renamed or reshaped function stops the suite here. The harness runs its
# arguments, so every override (reads, the pause command, the systemd-analyze command) is an
# argument: nothing depends on the order of assignments.
TSH=$SB/timer-check.sh
STEP70=$REAL/setup/steps/70-window-opener.sh
{
  echo 'set -euo pipefail'
  grep -E '^(log|warn|die|pass)\(\) ' "$REAL/setup/lib.sh"
  grep -E "^DAILY_AT='" "$STEP70"
  echo 'TIMER=adsb-home-update.timer SERVICE=adsb-home-update.service'
  for fn in calendar_check timer_snapshot next_set timer_check; do sed -n "/^$fn() {/,/^}/p" "$STEP70"; done
  echo '"$@"'
} >"$TSH"
for fn in calendar_check timer_snapshot timer_check next_set; do
  grep -q "^$fn() {" "$TSH" || { echo "step 70's $fn was not extracted"; exit 1; }
done
[ "$(grep -cE '^(log|warn|die|pass)\(\) ' "$TSH")/$(grep -c "^DAILY_AT='" "$TSH")" = 4/1 ] \
  || { echo "lib.sh's helpers or step 70's DAILY_AT not extracted"; exit 1; }
ts() { RC=0; : >"$SB/systemctl.log"; : >"$SB/ts-pauses"; bash "$TSH" "$@" >"$SB/out.txt" 2>&1 || RC=$?; }
shows() { grep -c '^show -p SubState -p ActiveState' "$SB/systemctl.log"; }
# snap <SubState> <NextElapseUSecRealtime> <LastTriggerUSec>: one snapshot for ts-snaps.
snap() { printf 'ActiveState=active\nSubState=%s\nLastTriggerUSec=%s\nNextElapseUSecRealtime=%s\nNextElapseUSecMonotonic=0\n---\n' "$1" "$3" "$2"; }
printf '#!/usr/bin/env bash\necho pause >>"%s"\n' "$SB/ts-pauses" >"$SB/ts-pause"; chmod +x "$SB/ts-pause"
NEXT_AT="Sat 2026-10-10 04:30:00 MST" LAST_AT="Fri 2026-10-09 19:16:55 MST"
snap waiting "$NEXT_AT" "$LAST_AT" | sed '/^---$/d' >"$SB/ts-snap-default"

echo "-- TS1. running: pass at once, one snapshot, no pause"
snap running "" "$LAST_AT" >"$SB/ts-snaps"
ts timer_check 5 "$SB/ts-pause"
check "TS1 passes (0): the timer has fired the opener and that run has not ended" \
  rc_has 0 "PASS: adsb-home-update.timer has fired adsb-home-update.service (LastTriggerUSec=$LAST_AT) and that run has not ended" "$SB/out.txt"
check "TS1 one snapshot, no pause" [ "$(shows)/$(wc -l <"$SB/ts-pauses")" = 1/0 ]
check "TS1 the PASS line carries its belief" grep -q "A timer enters running only on its own elapse: belief, not seen for a by-hand service start$" "$SB/out.txt"
snap running "" "n/a" >"$SB/ts-snaps"
ts timer_check 5 "$SB/ts-pause"
check "TS1 no last trigger (n/a) reads as none, not the sentinel" rc_has 0 "has fired adsb-home-update.service (LastTriggerUSec=none)" "$SB/out.txt"

echo "-- TS2. waiting with a next elapse, never triggered: pass, naming both"
snap waiting "$NEXT_AT" "" >"$SB/ts-snaps"
ts timer_check 5 "$SB/ts-pause"
check "TS2 passes (0): next elapse, and none since start" \
  rc_has 0 "PASS: adsb-home-update.timer is waiting: next elapse $NEXT_AT (monotonic: 0, 0 for none); last trigger none since start" "$SB/out.txt"

echo "-- TS3. waiting, empty for 2 reads, then set: pass after 3 reads and 2 pauses"
{ snap waiting "" "$LAST_AT"; snap waiting "" "$LAST_AT"; snap waiting "$NEXT_AT" "$LAST_AT"; } >"$SB/ts-snaps"
ts timer_check 5 "$SB/ts-pause"
check "TS3 passes (0), naming the last trigger" rc_has 0 "PASS: adsb-home-update.timer is waiting: next elapse $NEXT_AT .*last trigger $LAST_AT" "$SB/out.txt"
check "TS3 three snapshots, two pauses" [ "$(shows)/$(wc -l <"$SB/ts-pauses")" = 3/2 ]

echo "-- TS4. waiting, empty past 5 reads: fails, printing the snapshot"
for _ in 1 2 3 4 5 6; do snap waiting "" "$LAST_AT"; done >"$SB/ts-snaps"
ts timer_check 5 "$SB/ts-pause"
check "TS4 fails (1): no realtime next elapse after 5 reads, the snapshot in the message" \
  rc_has 1 "FAIL: adsb-home-update.timer is active but has no realtime next elapse after 5 reads (the last snapshot above): ActiveState=active SubState=waiting" "$SB/out.txt"
check "TS4 five snapshots, four pauses" [ "$(shows)/$(wc -l <"$SB/ts-pauses")" = 5/4 ]

echo "-- TS5. elapsed: fails, with the snapshot"
snap elapsed "" "$LAST_AT" >"$SB/ts-snaps"
ts timer_check 5 "$SB/ts-pause"
check "TS5 fails (1), naming SubState elapsed" \
  rc_has 1 "FAIL: adsb-home-update.timer is active, SubState 'elapsed', neither waiting nor running (the snapshot above): ActiveState=active" "$SB/out.txt"

echo "-- TS6. systemctl show itself fails: a systemctl failure, not a missing next elapse"
touch "$SB/ts-show-fails"
ts timer_check 5 "$SB/ts-pause"
rm -f "$SB/ts-show-fails"
check "TS6 fails (1), as a systemctl failure" \
  rc_has 1 "FAIL: systemctl show adsb-home-update.timer failed (a systemctl failure, not a missing next elapse): Failed to connect to bus (stub)" "$SB/out.txt"
check "TS6 says nothing of a next elapse" lacks "no realtime next elapse" "$SB/out.txt"

echo "-- TS8. waiting with no next elapse, then running at the next read: every read is decided afresh, so it passes"
{ snap waiting "" "$LAST_AT"; snap running "" "$LAST_AT"; } >"$SB/ts-snaps"
ts timer_check 5 "$SB/ts-pause"
check "TS8 passes (0) as running, after 2 reads and 1 pause" \
  [ "$RC/$(grep -c 'PASS: adsb-home-update.timer has fired' "$SB/out.txt")/$(shows)/$(wc -l <"$SB/ts-pauses")" = 0/1/2/1 ]

echo "-- TS9. waiting with no next elapse, then failed: fails naming SubState failed, not the next elapse"
{ snap waiting "" "$LAST_AT"; snap failed "" "$LAST_AT"; } >"$SB/ts-snaps"
ts timer_check 5 "$SB/ts-pause"
check "TS9 fails (1), naming SubState 'failed'" rc_has 1 "FAIL: adsb-home-update.timer is active, SubState 'failed', neither waiting nor running" "$SB/out.txt"
check "TS9 says nothing of a missing next elapse" lacks "no realtime next elapse" "$SB/out.txt"

echo "-- TS10. a next elapse that is not a time (never): not set, so 5 reads, then fails"
for _ in 1 2 3 4 5 6; do snap waiting never "$LAST_AT"; done >"$SB/ts-snaps"
ts timer_check 5 "$SB/ts-pause"
check "TS10 fails (1): never is not a next elapse" \
  rc_has 1 "FAIL: adsb-home-update.timer is active but has no realtime next elapse after 5 reads .*NextElapseUSecRealtime=never" "$SB/out.txt"

echo "-- TS7. the daily expression's calendar check: next elapse, never, a failing exit, systemd-analyze absent"
# Fake systemd-analyze commands; the first prints what the Pi printed on 2026-10-09.
# shellcheck disable=SC2016  # $2 is the fake command's own argument, expanded when it runs
printf '#!/usr/bin/env bash\nprintf "  Original form: %%s\\nNormalized form: *-*-* 04:30:00\\n    Next elapse: Sat 2026-10-10 04:30:00 MST\\n       (in UTC): Sat 2026-10-10 11:30:00 UTC\\n       From now: 8h left\\n" "$2"\n' >"$SB/an-ok"
printf '#!/usr/bin/env bash\nprintf "Normalized form: 2001-01-01 00:00:00\\n    Next elapse: never\\n"\n' >"$SB/an-never"
printf '#!/usr/bin/env bash\necho "Failed to parse calendar specification (stub)" >&2; exit 1\n' >"$SB/an-bad"
chmod +x "$SB/an-ok" "$SB/an-never" "$SB/an-bad"
ts calendar_check "$SB/an-ok"
check "TS7 a next elapse: pass, and the expression checked is the timer's" \
  rc_has 0 "PASS: OnCalendar=\*-\*-\* 04:30:00 gives systemd a next elapse: Sat 2026-10-10 04:30:00 MST" "$SB/out.txt"
check "TS7 the raw output was printed" grep -q "Original form: \*-\*-\* 04:30:00" "$SB/out.txt"
ts calendar_check "$SB/an-never"
check "TS7 never: fails" rc_has 1 "FAIL: the daily expression OnCalendar=\*-\*-\* 04:30:00 gives systemd no next elapse (exit 0" "$SB/out.txt"
ts calendar_check "$SB/an-bad"
check "TS7 a failing exit: fails" rc_has 1 "FAIL: the daily expression .* gives systemd no next elapse (exit 1" "$SB/out.txt"
ts calendar_check "$SB/no-such-systemd-analyze"
check "TS7 systemd-analyze absent: a warning, unverified, not a failure" \
  rc_has 0 "WARNING: .*no-such-systemd-analyze is not installed, so whether OnCalendar=\*-\*-\* 04:30:00 gives a next elapse is UNVERIFIED" "$SB/out.txt"
rm -f "$SB/ts-snaps" "$SB/ts-snap-default"
echo
echo "== VU. lib.sh's verify_units: --recursive-errors=no always, raw output printed, any output fails"
# lib.sh's verify_units and its output helpers, extracted and checked as in TS, against a fake
# systemd-analyze first on PATH that logs its arguments and prints and exits on cue.
VUH=$SB/verify-units.sh
{
  echo 'set -euo pipefail'
  grep -E '^(log|warn|die|pass)\(\) ' "$REAL/setup/lib.sh"
  sed -n '/^verify_units() {/,/^}/p' "$REAL/setup/lib.sh"
  echo '"$@"'
} >"$VUH"
grep -q '^verify_units() {' "$VUH" || { echo "lib.sh's verify_units was not extracted"; exit 1; }
mkdir -p "$SB/vu-bin"
# shellcheck disable=SC2016  # expanded when the fake runs
printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >"%s"\n[[ -e %s ]] && echo "u.service:3: Unknown key (stub)"\nexit "$(cat %s 2>/dev/null || echo 0)"\n' \
  "$SB/vu-args" "$SB/vu-warn" "$SB/vu-rc" >"$SB/vu-bin/systemd-analyze"
chmod +x "$SB/vu-bin/systemd-analyze"
vu() { RC=0; rm -f "$SB/vu-args"; PATH="$SB/vu-bin:$PATH" bash "$VUH" verify_units "the units" "$@" >"$SB/out.txt" 2>&1 || RC=$?; }
vu /x/u.service /x/u.timer
check "VU clean: passes (0)" [ "$RC" = 0 ]
check "VU --recursive-errors=no comes first, then the arguments as given" \
  grep -qx -- "verify --recursive-errors=no /x/u.service /x/u.timer" "$SB/vu-args"
touch "$SB/vu-warn"
vu /x/u.service
check "VU a warning at exit 0: fails (1)" rc_has 1 "FAIL: systemd-analyze verify printed the lines above about the units (exit 0)" "$SB/out.txt"
check "VU the warning line is printed in the run log" grep -q "^u.service:3: Unknown key (stub)$" "$SB/out.txt"
echo 1 >"$SB/vu-rc"
vu /x/u.service
check "VU a nonzero exit: fails (1), its output printed" \
  [ "$RC/$(grep -c 'FAIL: systemd-analyze verify rejected the units (exit 1)' "$SB/out.txt")/$(grep -c '^u.service:3: Unknown key (stub)$' "$SB/out.txt")" = 1/1/1 ]
rm -f "$SB/vu-warn" "$SB/vu-rc" "$SB/vu-args"

echo "-- ST. step 70's render by role: the stationary's timer is OnCalendar=*-*-* 04:30:00 only, its service has no ExecCondition="
STH=$SB/step70-render.sh
{
  echo 'set -euo pipefail'
  grep -E "^DAILY_AT='" "$STEP70"
  echo 'AT_HOME=/usr/local/bin/adsb-at-home OPENER=/usr/local/bin/adsb-home-update WRITER=adsb-writer.service'
  # shellcheck disable=SC2016  # expanded by the harness
  echo 'ADSB_WINDOW_MARK=/m ADSB_RECORDING_LOCK=/l ADSB_HOME_STATE=/s WORK=$1 ROLE=$2'
  for fn in render_service render_timer; do sed -n "/^$fn() {/,/^}/p" "$STEP70"; done
  echo 'render_service; render_timer'
} >"$STH"
for r in stationary portable; do mkdir -p "$SB/st-$r"; bash "$STH" "$SB/st-$r" "$r" || echo "ST render $r failed"; done
check "ST the stationary timer: OnCalendar=*-*-* 04:30:00, no OnBootSec= or Persistent=" \
  [ "$(grep -E '^(OnBootSec|OnCalendar|Persistent)=' "$SB/st-stationary/timer")" = "OnCalendar=*-*-* 04:30:00" ]
check "ST the stationary service: no ExecCondition=, no ADSB_HOME_STATE, the opener its ExecStart=" \
  [ "$(grep -cE '^(ExecCondition|Environment=ADSB_HOME_STATE)' "$SB/st-stationary/service")/$(grep -c '^ExecStart=/usr/local/bin/adsb-home-update$' "$SB/st-stationary/service")" = 0/1 ]
check "ST the portable keeps OnBootSec=4min beside the daily run, and its ExecCondition=" \
  [ "$(grep -cxE 'OnBootSec=4min|OnCalendar=\*-\*-\* 04:30:00' "$SB/st-portable/timer")/$(grep -c '^ExecCondition=/usr/local/bin/adsb-at-home$' "$SB/st-portable/service")" = 2/1 ]

echo "smoke: $NPASS passed, $NFAIL failed"
if ((NPASS + NFAIL != EXPECTED_CHECKS)); then
  echo "smoke: $((NPASS + NFAIL)) checks ran, EXPECTED_CHECKS is $EXPECTED_CHECKS"; exit 1
fi
((NFAIL == 0))
