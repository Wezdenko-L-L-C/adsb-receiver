#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
#
# 14-feed-adsblol: feed adsb.lol from this rig. A second readsb, with no radio,
# reads the rig's own readsb's BEAST output on 127.0.0.1:30005 and sends it on,
# reduced, to feed.adsb.lol:30004 under this rig's own UUID. Where station.yml
# has a usable 978 stick (dongles.uat), it reads dump978-fa's messages on
# 127.0.0.1:30978 too, and sends those aircraft as well. BUILD.md §9
# ("Feed anyway"); station.yml's feeders.adsblol: block.
#
# ⭐ Off by default on both roles (ruled 2026-12-25): the feed runs only when
# feeders.adsblol.enabled is true in /etc/adsb-receiver/station.yml. Absent,
# null and false are all off, with no warning. So the step reads no station.role
# and asserts none.
#   - off, never on before: nothing is installed: no unit, no UUID.
#   - off, after being on: the unit is stopped, disabled and removed. The UUID
#     file stays, so the rig is the same station to adsb.lol if it is turned on
#     again.
#   - any other value, or a feeders: or adsblol: that is not a block (feeders:
#     true): a warning that names it and the fix, then as off, as 12-uat-decoder
#     does with an unusable serial. So a feed that was on is stopped and removed.
#
# ⭐ 978 follows dongles.uat (ruled 2026-12-25), with no key of its own here.
# Whether there is a 978 stick is lib.sh's choose_uat, the decision steps 12 and
# 42 act on, asked only when the feed is on:
#   - no usable serial: the unit is the 1090-only one, to the byte.
#   - usable, its stick in or out: the unit has the 978 connector. A stick that
#     is out for a while changes no unit: readsb redials.
#   - that answer changed since (dongles.uat set or cleared, a second stick with
#     the 978 serial, readsb holding that stick): the unit renders differently,
#     so the next run installs it and restarts the feed.
#
# ⭐ A feed that does not work is a warning, and the step passes (ruled
# 2026-12-25), so an update still goes through: the unit not enabled, not
# started, not active, not connected to 127.0.0.1:30005, stopped or restarted
# while it was checked, or running an older readsb, unit or UUID than is
# installed. What still fails the step: a station.yml that cannot be read, no
# readsb, a wrong UUID file or unit file, a unit systemd-analyze rejects or
# systemd has not loaded, an ss that fails, and a feed that is off and cannot be
# stopped or removed.
#
#   setup/steps/14-feed-adsblol.sh            install, then verify
#   setup/steps/14-feed-adsblol.sh --verify   verify only
#
# Why a second readsb, and not one more --net-connector in step 10's
# NET_OPTIONS:
#   - Step 10's NET_OPTIONS are the same on every rig; this feed is optional per
#     rig, so its switch lives here.
#   - It is a process of its own: a bad option or a crash ends the feed, not the
#     readsb that drives the stick, which the writer records. ⚠️ They still share
#     the rig's CPU and memory, and only Nice=5 and OOMScoreAdjust=500 bound the
#     feed there. Those set who goes first and who is killed first; neither is a
#     limit. There is no MemoryMax= or CPUQuota=: nothing has been measured to
#     set one by.
#   - It is the shape adsb.lol's own feed client uses (github.com/adsblol/feed,
#     scripts/adsblol-feed.sh, read 2026-11-25: readsb --net-only fed from
#     127.0.0.1:30005).
# It runs step 10's own binary, /usr/bin/readsb at step 10's pin; nothing is
# downloaded or built here.
#
# What the step installs, when the feed is on:
#   - /etc/adsb-receiver/adsblol-uuid, root:root 0644: this rig's feeder UUID,
#     made once from /proc/sys/kernel/random/uuid and never rewritten while it
#     holds a valid UUID, so adsb.lol sees one station across updates and
#     reboots. Not a credential: adsb.lol uses it to tell feeds apart. Upper or
#     lower case is kept as found.
#   - adsb-feed-adsblol.service, enabled and running. Its ExecStart, every
#     option read in readsb's help.h and readsb.c at step 10's pin:
#       --device-type none     no radio: the stick stays step 10's readsb's
#                              alone (readsb is built with RTLSDR=yes).
#       --net                  networking on (--net-only is its legacy name).
#       --net-bind-address     127.0.0.1: every listen port is 0 by default,
#                              so it listens on nothing; this keeps it so.
#       --net-connector 127.0.0.1,30005,beast_in
#                              the rig's readsb's BEAST out (step 10).
#       --net-connector 127.0.0.1,30978,uat_in
#                              only with 978 on: dump978-fa's raw port (step
#                              12). readsb turns each aircraft line into Mode S
#                              messages marked as from 978, which go out with
#                              the rest, and drops ground-station lines
#                              (net_io.c, decodeUatMessage; uat2esnt.c,
#                              frame_to_esnt). Seen on the build machine,
#                              2026-12-25, at step 10's pin, fed from a
#                              recording; ⚠️ not yet on a rig.
#       --net-connector feed.adsb.lol,30004,beast_reduce_plus_out
#                              adsb.lol's feed, as its client writes it
#                              (configure.sh, TARGET, read 2026-11-25; its
#                              failover host is left out). beast_reduce_plus_out
#                              is beast_reduce_out plus the UUID ping
#                              (net_io.c, around line 1095): aircraft
#                              messages and the UUID. ⛔ No receiver position
#                              is sent: no --lat/--lon, no gpsd connector.
#                              ⚠️ It may still be estimated: the messages
#                              carry reception times and signal levels beside
#                              aircraft positions, and go out unencrypted.
#       --net-beast-reduce-interval 0.5
#                              adsb.lol's client's REDUCE_INTERVAL
#                              (configure.sh, read 2026-11-25).
#       --uuid-file            the file above.
#       --quiet                nothing per message in the journal.
#     DynamicUser=yes and PrivateDevices=yes: it can open no device. It writes
#     nothing. AF_UNIX stays allowed for name lookups (glibc's NSS modules);
#     readsb's getaddrinfo sets no AI_ADDRCONFIG, so no netlink (net_io.c).
#     The rest of the sandbox is 12-uat-decoder's common_sandbox, less its
#     localhost-only address filter. Run on a home stationary since
#     2026-12-25, 1090 only; ⚠️ not yet with the 978 connector.
#     Restart=always, 30 s apart; readsb itself redials a dropped connection, at
#     most --net-connector-delay (15 s) apart, so a rig with no network, or a restart
#     of step 10's readsb, only pauses the feed. The 978 connection is redialed
#     the same way and apart from the 1090 one, so the unit names dump978-fa in
#     no After=, Wants= or Requires=: with it down, the feed sends 1090.
#   ⛔ No MLAT. adsb.lol's MLAT client needs the receiver's exact position
#      (mlat-client --lat --lon --alt) and a receiver that stays put; it is
#      not built here (ruled 2026-12-25: none).
#
# ⛔ The verify never judges the network (PLAN §9c): whether the feed is
#    connected to adsb.lol is printed, not judged, since a rig with no network
#    is not a broken install. Its 978 connection is printed, not judged, too:
#    whether 978 flows is step 12's to say.
#
# ⚠️ A rollback to a tree without this step leaves the unit installed and
#    feeding (update.sh, rollback.leftovers_possible), whatever station.yml says.
#    To remove it by hand: systemctl disable --now adsb-feed-adsblol.service,
#    then delete the unit file.
#    A rollback to a tree whose 12-uat-decoder does not know this feed stops at
#    that step's verify while the feed reads 30978. So that change to step 12 was
#    released first, on its own (ruled 2026-12-25).
#
# What has run on hardware is recorded in PLAN, not here (PLAN §9c: no script
# carries a "tested on" header).

set -euo pipefail
# shellcheck source=setup/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/../lib.sh"

parse_args "$@"
require_root "$@"

for t in python3 systemctl systemd-analyze ss cmp; do
  command -v "$t" >/dev/null || die "$t is not installed"
done

READSB_BIN=/usr/bin/readsb
UUID_FILE=$ADSB_ETC/adsblol-uuid
UNIT_DIR=/etc/systemd/system
SERVICE=adsb-feed-adsblol.service
FEED_HOST=feed.adsb.lol
FEED_PORT=30004
LOCAL_BEAST=127.0.0.1,30005
UAT_PORT=30978    # dump978-fa's raw port, as step 12 sets it
UUID_RE='^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$'

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

# install_if_changed <src> <dst> <mode> <owner:group>: render, diff, install (PLAN §9f), by a
# temporary file beside the destination and a rename (lib.sh's stage_beside). Installs only when
# the content, mode or owner differs. Sets CHANGED to 0 or 1.
CHANGED=0
install_if_changed() {
  local src=$1 dst=$2 mode=$3 owner=$4 tmp
  guard_path "$dst"
  CHANGED=0
  if [[ -f $dst ]] && cmp -s "$src" "$dst" \
     && [[ $(stat -c '%U:%G %a' "$dst") == "$owner ${mode#0}" ]]; then
    log "$dst is unchanged"
    return 0
  fi
  stage_beside "$dst"
  tmp=$STAGED
  { run cp -- "$src" "$tmp" && run chown -- "$owner" "$tmp" && run chmod -- "$mode" "$tmp"; } \
    || { rm -f -- "$tmp"; die "could not write $tmp; $dst was not changed"; }
  run mv -fT -- "$tmp" "$dst" || { rm -f -- "$tmp"; die "could not install $dst"; }
  CHANGED=1
  log "$dst changed; installed by rename"
}

# time_of <file>: the time the feed's process is judged by: the unit file's mtime, the UUID file's
# ctime (ensure_uuid).
time_of() {
  local fmt=%Y
  if [[ $1 == "$UUID_FILE" ]]; then fmt=%Z; fi
  stat -c "$fmt" -- "$1"
}

# past_time <file>: a file whose time_of is ahead of the clock (the clock was ahead when it was
# written) gets the time it is now, and CHANGED=1 and REDATED=1. No restart would make a process
# newer than the old time; one started after this is not older than the new one. Only times change,
# never the content, owner or mode: touch sets the mtime, and the kernel sets the ctime with it.
# systemd compares a unit file's time with the one it loaded, so a daemon-reload must follow for
# the unit.
past_time() {
  local f=$1 at now
  at=$(time_of "$f") || die "could not read the time of $f"
  now=$(date +%s)
  if ((at <= now)); then return 0; fi
  guard_path "$f"
  log "$f is dated $(date -u -d "@$at" +%Y-%m-%dT%H:%M:%SZ), ahead of the clock; dating it now"
  run touch -m -h -d "@$now" -- "$f" || die "could not set the time of $f"
  CHANGED=1
  REDATED=1
}

# read_switch: print feeders.adsblol.enabled, "true" or "false" (quoted or not, as station_get
# reads them). Exits 3 if it, or a block above it, is absent or null; 4 if it is anything else,
# printing it; 5 if feeders or adsblol is not a block, printing which and what it is. Not
# station_get, which exits 3 for that last case too. ⛔ Text or a list found in a block's place is
# not printed: feeders: is where credentials go.
read_switch() {
  local f
  f=$(station_file) || die "no station.yml: copy a config/station.*.example.yml to config/station.yml"
  python3 - "$f" <<'PY'
import sys, yaml
sys.stdout.reconfigure(encoding="utf-8", errors="replace")
with open(sys.argv[1], "rb") as fh:
    node = yaml.safe_load(fh)
if not isinstance(node, dict):
    sys.exit(3)
path = ""
for key in ("feeders", "adsblol"):
    path += ("." if path else "") + key
    node = node.get(key)
    if node is None:
        sys.exit(3)
    if not isinstance(node, dict):
        if isinstance(node, (bool, int, float)):
            what = str(node).lower()
        else:
            what = "a list" if isinstance(node, list) else "text"
        print(f"{path} is {what}, not a block")
        sys.exit(5)
value = node.get("enabled")
if value is None:
    sys.exit(3)
text = str(value).lower() if isinstance(value, bool) else str(value)
print(text)
sys.exit(0 if text in ("true", "false") else 4)
PY
}

# read_enabled: sets ENABLED to true or false, and OFF_WHY to why it is false. Only a true turns
# the feed on; a setting that cannot be used is a warning and off (the header).
ENABLED=false
OFF_WHY=
read_enabled() {
  local v rc=0
  ENABLED=false
  v=$(read_switch) || rc=$?
  case $rc in
    0)
      ENABLED=$v
      OFF_WHY="feeders.adsblol.enabled is false"
      log "feeders.adsblol.enabled: $ENABLED"
      return 0 ;;
    3)
      OFF_WHY="feeders.adsblol.enabled is absent or null"
      log "$OFF_WHY: the feed is off"
      return 0 ;;
    4) OFF_WHY="feeders.adsblol.enabled is '$(printable "$v")' (unusual characters shown as ?), not true or false" ;;
    5) OFF_WHY=$v ;;
    *) die "could not read feeders.adsblol.enabled from station.yml (exit $rc): see above" ;;
  esac
  warn "THE ADSB.LOL FEED'S SETTING IN station.yml CANNOT BE USED: $OFF_WHY. It counts as off: nothing is sent, and a feed that was on is stopped and removed. Fix: under feeders:, then adsblol:, set enabled: true or enabled: false, without quotes, then run this step again"
}

# uuid_valid <file>: a regular file that holds one UUID, in either case, and
# nothing else but the newline after it.
uuid_valid() {
  [[ -f $1 && ! -L $1 ]] || return 1
  [[ $(<"$1") =~ $UUID_RE ]]
}

# ensure_uuid: made once, then kept (the header). A repair of its owner or mode moves only its
# ctime, which time_of reads: a feed that started while it could not read the file is restarted.
# Sets CHANGED to 1 when it made or repaired the file, or 0.
ensure_uuid() {
  local u
  guard_path "$UUID_FILE"
  if ! uuid_valid "$UUID_FILE"; then
    [[ ! -e $UUID_FILE ]] || warn "$UUID_FILE does not hold a valid UUID; a new one is made, and adsb.lol will see this rig as a new station"
    u=$(</proc/sys/kernel/random/uuid)
    [[ $u =~ $UUID_RE ]] || die "the kernel gave '$u', not a UUID"
    printf '%s\n' "$u" >"$WORK/uuid"
    install_if_changed "$WORK/uuid" "$UUID_FILE" 0644 root:root
    return 0
  fi
  CHANGED=0
  log "$UUID_FILE holds a valid UUID; kept"
  if [[ $(stat -c '%U:%G %a' "$UUID_FILE") != "root:root 644" ]]; then
    run chown root:root "$UUID_FILE"
    run chmod 0644 "$UUID_FILE"
    CHANGED=1
  fi
}

# render_service: the feed's unit. 978 adds one connector to it and changes nothing else (the header).
render_service() {
  local uat=''
  if [[ -n $UAT_SERIAL ]]; then uat=" --net-connector 127.0.0.1,$UAT_PORT,uat_in"; fi
  cat >"$WORK/$SERVICE" <<EOF
# Rendered by setup/steps/14-feed-adsblol.sh. Do not edit; re-run the step.
# A radio-less readsb that sends this rig's BEAST, reduced, to adsb.lol under
# the rig's UUID. The rig's position is not sent, though it may be estimated
# from what is. Why each option, in the step's header.
[Unit]
Description=adsb-receiver feed to adsb.lol: the rig's BEAST, reduced, from the local readsb
Wants=network-online.target
After=network-online.target readsb.service

[Service]
ExecStart=$READSB_BIN --device-type none --net --net-bind-address 127.0.0.1 --net-connector $LOCAL_BEAST,beast_in$uat --net-connector $FEED_HOST,$FEED_PORT,beast_reduce_plus_out --net-beast-reduce-interval 0.5 --uuid-file $UUID_FILE --quiet
Restart=always
RestartSec=30
DynamicUser=yes
Nice=5
# When the box runs out of memory, the kernel takes the feed before readsb.
OOMScoreAdjust=500
# With no network readsb logs its failed redials, into the journal the 1090
# chain shares. journald multiplies the burst by 1 to 2.75.
LogRateLimitIntervalSec=5min
LogRateLimitBurst=20
NoNewPrivileges=yes
CapabilityBoundingSet=
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes
PrivateDevices=yes
ProtectKernelTunables=yes
ProtectKernelModules=yes
ProtectKernelLogs=yes
ProtectControlGroups=yes
ProtectClock=yes
RestrictNamespaces=yes
RestrictRealtime=yes
RestrictSUIDSGID=yes
LockPersonality=yes
MemoryDenyWriteExecute=yes
SystemCallArchitectures=native
SystemCallFilter=@system-service
RestrictAddressFamilies=AF_UNIX AF_INET AF_INET6

[Install]
WantedBy=multi-user.target
EOF
}

# feed_pid: print the feed's MainPID, or 0.
feed_pid() {
  local p
  p=$(systemctl show -p MainPID --value "$SERVICE" 2>/dev/null) || p=0
  echo "${p:-0}"
}

# restart_reason <PID>: print why that process of the feed is stale, or cannot be
# judged; or nothing. Read from the process, so a run killed between an install
# and its restart is caught by the next one, and so is a readsb that step 10 has
# replaced since the feed started.
# readsb is judged by its path, never by a file time: once step 10 has replaced
# it, the link in /proc no longer names it. The unit and UUID files are judged by
# time_of.
# ⚠️ A file dated ahead of the clock is skipped: it cannot be compared with the
# start. The install has none by here, by past_time, unless the clock stepped back
# since. The verify changes no file, so it skips one while it is ahead: that is
# --verify alone, or a clock that stepped back after the install. If the time is
# still ahead at the next install, that dates the file and restarts the feed once.
restart_reason() {
  local pid=$1 exe etimes now started f changed
  [[ $pid =~ ^[1-9][0-9]*$ ]] || return 0
  exe=$(readlink "/proc/$pid/exe" 2>/dev/null) || exe=
  if [[ -z $exe ]]; then
    echo "cannot read which program $SERVICE (PID $pid) runs; it may have just stopped"
    return 0
  fi
  if [[ $exe != "$READSB_BIN" ]]; then
    echo "the running $SERVICE (PID $pid) is '$exe', not the installed $READSB_BIN"
    return 0
  fi
  etimes=$(ps -o etimes= -p "$pid" 2>/dev/null | tr -d ' ') || etimes=
  if [[ ! $etimes =~ ^[0-9]+$ ]]; then
    echo "cannot read how long $SERVICE (PID $pid) has run"
    return 0
  fi
  now=$(date +%s)
  started=$((now - etimes))
  for f in "$UNIT_DIR/$SERVICE" "$UUID_FILE"; do
    changed=$(time_of "$f") || continue
    if ((changed > started && changed <= now)); then
      echo "$f changed after $SERVICE (PID $pid) started"
      return 0
    fi
  done
}

# remove_feed: the feed is off. On a rig that never had it on, every line finds
# nothing to do. The UUID file stays (the header).
remove_feed() {
  local f=$UNIT_DIR/$SERVICE
  stop_if_running "$SERVICE"
  if [[ -n $(enable_links "$SERVICE") ]]; then unit disable "$SERVICE"; fi
  if [[ -e $f || -L $f ]]; then
    guard_path "$f"
    run rm -f -- "$f"
    run systemctl daemon-reload
  fi
}

# feed_fault <text>: one more thing wrong with the feed, for the verify's one warning.
FEED_PROBLEM=
feed_fault() {
  FEED_PROBLEM+="${FEED_PROBLEM:+; }$1"
}

# try_unit reenable|start|restart <unit>: a failure is a warning (the header).
try_unit() {
  if ! unit "$1" "$2"; then
    warn "systemctl $1 $2 failed; the step goes on"
    feed_fault "systemctl $1 $2 failed"
  fi
}

# install_step: a running feed is restarted when restart_reason has a reason, and whenever this run
# installed, repaired or re-dated its unit or UUID file, whatever the times say, since the clock may
# have stepped in between.
install_step() {
  local state reason files_changed
  if [[ $ENABLED != true ]]; then
    remove_feed
    return 0
  fi
  [[ -x $READSB_BIN ]] || die "$READSB_BIN is missing: run setup/steps/10-decoder.sh first"
  REDATED=0
  ensure_uuid
  past_time "$UUID_FILE"
  files_changed=$CHANGED
  render_service
  install_if_changed "$WORK/$SERVICE" "$UNIT_DIR/$SERVICE" 0644 root:root
  past_time "$UNIT_DIR/$SERVICE"
  if ((CHANGED)); then files_changed=1; fi
  # File times and ps count whole seconds: a restart in the second of the new time could read as a
  # start before it.
  if ((REDATED)); then sleep 1; fi
  # A re-dated unit is not left to NeedDaemonReload: moving its time back can turn a yes into a no.
  if ((CHANGED)) || [[ $(systemctl show -p NeedDaemonReload --value "$SERVICE" 2>/dev/null) == yes ]]; then
    run systemctl daemon-reload
  fi
  enabled_at_etc "$UNIT_DIR/$SERVICE" || try_unit reenable "$SERVICE"
  state=$(systemctl show -p ActiveState --value "$SERVICE" 2>/dev/null) || state=
  case $state in
    ''|inactive|failed) try_unit start "$SERVICE" ;;
    active)
      reason=$(restart_reason "$(feed_pid)")
      if [[ -z $reason ]] && ((files_changed)); then
        reason="this run installed, repaired or re-dated its unit or UUID file"
      fi
      if [[ -n $reason ]]; then
        log "restarting $SERVICE: $reason"
        try_unit restart "$SERVICE"
      else
        log "$SERVICE is active, and nothing shows it on an older readsb, unit or UUID; not restarted"
      fi ;;
    *)
      log "$SERVICE is $state; starting it now"
      try_unit restart "$SERVICE" ;;
  esac
}

# --- verify --------------------------------------------------------------------

# verify_off: nothing of the feed is installed, runs or will start.
verify_off() {
  local s
  s=$(systemctl show -p ActiveState --value "$SERVICE" 2>/dev/null) || s=
  [[ -z $s || $s == inactive || $s == failed ]] \
    || die "the feed is off ($OFF_WHY), and $SERVICE is $s; run this step without --verify"
  [[ -z $(enable_links "$SERVICE") ]] \
    || die "the feed is off ($OFF_WHY), and $SERVICE is still enabled; run this step without --verify"
  [[ ! -e $UNIT_DIR/$SERVICE && ! -L $UNIT_DIR/$SERVICE ]] \
    || die "the feed is off ($OFF_WHY), and $UNIT_DIR/$SERVICE still exists; run this step without --verify"
  if [[ -e $UUID_FILE ]]; then
    log "$UUID_FILE is kept from when the feed was on"
  fi
  pass "the adsb.lol feed is off ($OFF_WHY): $SERVICE is not installed, enabled or running, and nothing is sent"
}

# feed_connections <ss output> <PID>: that process's lines of it, or nothing.
feed_connections() {
  grep -F "pid=$2," <<<"$1" || true
}

verify() {
  local frag state pid=0 now_pid out conns='' reason i wait=20 local_up=0
  if [[ $ENABLED != true ]]; then
    verify_off
    return 0
  fi

  # 1. The UUID file.
  uuid_valid "$UUID_FILE" || die "$UUID_FILE is missing or holds no valid UUID; run this step without --verify"
  [[ $(stat -c '%U:%G %a' "$UUID_FILE") == "root:root 644" ]] \
    || die "$UUID_FILE is not root:root 0644; run this step without --verify"
  pass "$UUID_FILE holds this rig's feeder UUID"

  # 2. The unit matches its render, passes systemd-analyze, and is what systemd loads.
  render_service
  cmp -s "$WORK/$SERVICE" "$UNIT_DIR/$SERVICE" \
    || die "$UNIT_DIR/$SERVICE is missing or differs from its render; run this step without --verify"
  verify_units "the adsb.lol feed's unit" "$UNIT_DIR/$SERVICE"
  frag=$(systemctl show -p FragmentPath --value "$SERVICE" 2>&1) || true
  [[ $frag == "$UNIT_DIR/$SERVICE" ]] \
    || die "systemd loads $SERVICE from '$frag', not $UNIT_DIR/$SERVICE; run this step without --verify"
  [[ $(systemctl show -p NeedDaemonReload --value "$SERVICE" 2>/dev/null) != yes ]] \
    || die "systemd has not read the current $SERVICE; run this step without --verify"
  pass "$SERVICE matches its render, passes systemd-analyze, and is what systemd loads"

  # From here a fault is a warning, given once at the end (the header).
  enabled_at_etc "$UNIT_DIR/$SERVICE" || feed_fault "$SERVICE is not enabled, so it will not start at boot"
  state=$(systemctl show -p ActiveState --value "$SERVICE" 2>/dev/null) || state=
  if [[ $state != active ]]; then
    feed_fault "$SERVICE is '${state:-unknown}', not active"
    wait=1    # one look is enough
  fi
  if [[ -z $FEED_PROBLEM ]]; then pass "$SERVICE is enabled and active"; fi

  # 3. The local leg: the feed's readsb holds an established
  #    connection to step 10's BEAST out on 127.0.0.1:30005, which step 10's
  #    verify proves is listening. "active" alone starts at fork (a simple
  #    unit), so a readsb that dies just after starting would pass it. Up to
  #    20 s, for readsb's first dial after a start.
  for ((i = 0; i < wait; i++)); do
    pid=$(feed_pid)
    if [[ $pid =~ ^[1-9][0-9]*$ ]]; then
      out=$(ss -Htnp state established 2>&1) || die "ss -Htnp state established failed: $out"
      conns=$(feed_connections "$out" "$pid")
      if grep -Eq "[[:space:]]127\.0\.0\.1:30005([[:space:]]|$)" <<<"$conns"; then
        local_up=1
        break
      fi
    fi
    sleep 1
  done
  log "$SERVICE (MainPID ${pid:-?}) established TCP connections (raw):"
  printf '%s\n' "${conns:-(none)}"
  echo "----"
  if ((local_up)); then
    pass "the feed is connected to this rig's readsb on 127.0.0.1:30005"
  else
    feed_fault "$SERVICE has no connection to readsb's BEAST out on 127.0.0.1:30005 (looked for $wait s)"
  fi

  # 4. What runs is what is installed, judged on the process looked at above. Then the unit is read
  #    again: a feed that crashed since is not a running one, and its process is not called stale.
  reason=$(restart_reason "$pid")
  if ((local_up)); then
    state=$(systemctl show -p ActiveState --value "$SERVICE" 2>/dev/null) || state=
    now_pid=$(feed_pid)
    if [[ $state != active || $now_pid != "$pid" ]]; then
      feed_fault "$SERVICE stopped or restarted while it was being checked (it is '${state:-unknown}', MainPID $now_pid, and was PID $pid)"
      reason=
    elif [[ -z $reason ]]; then
      pass "nothing shows the feed on an older readsb, unit or UUID than is installed"
    fi
  fi
  if [[ -n $reason ]]; then feed_fault "$reason"; fi

  # 5. The 978 leg and the leg to adsb.lol, printed, never judged (the header).
  if [[ -z $UAT_SERIAL ]]; then
    log "no 978 in the feed: $UAT_WHY"
  elif grep -Eq "[[:space:]]127\.0\.0\.1:$UAT_PORT([[:space:]]|$)" <<<"$conns"; then
    log "connected to dump978-fa on 127.0.0.1:$UAT_PORT: 978 is in the feed"
  elif [[ -n $FEED_PROBLEM ]]; then
    log "not connected to dump978-fa on 127.0.0.1:$UAT_PORT"
  else
    log "not connected to dump978-fa on 127.0.0.1:$UAT_PORT, so no 978 is sent for now; readsb redials at most 15 s apart, and the 1090 feed does not wait for it. See setup/steps/12-uat-decoder.sh --verify"
  fi
  if grep -Eq ":$FEED_PORT([[:space:]]|$)" <<<"$conns"; then
    log "connected to adsb.lol's feed port $FEED_PORT"
  elif [[ -n $FEED_PROBLEM ]]; then
    log "not connected to adsb.lol's feed port $FEED_PORT"
  else
    log "not connected to adsb.lol's feed port $FEED_PORT yet: the network, or readsb's 15 s redial; see journalctl -u $SERVICE -n 50"
  fi

  if [[ -n $FEED_PROBLEM ]]; then
    warn "THE ADSB.LOL FEED IS SET UP BUT HAS A PROBLEM: $FEED_PROBLEM. The step passes all the same, and the recording does not use the feed. See journalctl -u $SERVICE -n 50, and setup/steps/10-decoder.sh --verify for the readsb it reads; then run this step again"
    return 0
  fi
  pass "the adsb.lol feed is installed and running; its connection to adsb.lol is printed above, not judged"
}

read_enabled
if [[ $ENABLED == true ]]; then choose_uat; fi
if ((VERIFY_ONLY == 0)); then
  install_step
fi
verify
