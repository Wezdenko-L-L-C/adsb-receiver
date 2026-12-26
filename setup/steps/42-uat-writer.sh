#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
#
# 42-uat-writer: record 978. Two instances of one unit, adsb-uat-writer@air and @ground, each
# bin/adsb-writer on one of dump978-fa's two streams, into uat-air/ and uat-ground/ beside beast/.
# PLAN, "978 UAT", "The archive".
#
# Gated by station.yml's dongles.uat alone, on either role, so it asserts none. Which stick is
# 978's, or why there is none, is lib.sh's choose_uat, the decision step 12 acts on:
#   - no 978 (null, absent, unusable, clashing, or a stick readsb has open): nothing is installed
#     and no network is touched; the two instances, if they exist, are stopped and disabled. On a
#     rig that has recorded 978 before (a state directory below is there), the expiry timer takes
#     over the one thing they did for 1090: deleting 978's files first (ruled 2026-12-25).
#   - a usable serial: installed, enabled and recording, whether or not the stick is in or works.
#     The files show the gap, and the step warns and passes (ruled 2026-12-23 and 2026-12-25).
#     Wrong settings or access fail it.
#
#   setup/steps/42-uat-writer.sh            install, then verify
#   setup/steps/42-uat-writer.sh --verify   verify only
#
# What it installs:
#   - the account adsb-uat: system, locked, no home, no shell, in its own group alone.
#   - /var/lib/adsb-receiver/uat-air-writer and uat-ground-writer, adsb-uat:adsb-operator 2750: each
#     instance's writer.json and lock. The group reads the status and writes nothing.
#   - adsb-uat-writer@.service, and for each instance a drop-in with its free-space threshold:
#     archive.min_free_gb + 4 for ground, + 2 for air, so 978 deletes its own files, or refuses to
#     record, before free space reaches the 1090 writer's threshold.
#   - only with 978 off, on a rig that has recorded it: adsb-uat-expire@.service and its timer, an
#     instance of each for ground and for air. With the same two thresholds, each deletes its own
#     stream's leftover files, oldest first; ground runs before air, and neither needs the other to
#     work. With 978 back on, the timers are disabled and the services stopped before a writer starts.
# The programs are other steps': adsb-writer is 40's, archive-preflight 30's, clock-preflight 20's.
#
# 🔑 The 1090 recording is not this step's to touch: it starts, stops and restarts no unit but its
#    own, and takes no recording.lock, so 978 records on through a maintenance window.
#
# ⚠️ A rollback by update.sh does not undo what this step made (PLAN §9f): the instances stay, with
#    the older tree's adsb-writer and archive-preflight under them, and status.json's
#    leftovers_possible names the step. The unit's first ExecStartPre= is for that (render_unit), and
#    the expiry's two ExecCondition= (render_expire).
#
# Network: none. What has run on hardware is recorded in PLAN, not here (PLAN §9c).

set -euo pipefail
# shellcheck source=setup/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/../lib.sh"

parse_args "$@"
require_root "$@"

UAT_USER=adsb-uat
GROUP_NAME=adsb-operator
INSTANCES=(air ground)
UNIT_DIR=/etc/systemd/system
TEMPLATE=adsb-uat-writer@.service
EXPIRE_SERVICE=adsb-uat-expire@.service
EXPIRE_TIMER=adsb-uat-expire@.timer
EXPIRE_ORDER=(ground air)    # the higher threshold first
WRITER_1090=adsb-writer.service
WRITER=/usr/local/bin/adsb-writer
CLOCK_PREFLIGHT=/usr/local/bin/clock-preflight
ARCHIVE_PREFLIGHT=/usr/local/bin/archive-preflight
MP=$ADSB_STATE_DIR/archive
UAT_PORT=30978
LINKTYPE_HEX="94 00 00 00"   # 148, DLT_USER1, as a pcap header on these rigs holds it
# The verify's waits, in seconds: for a writer to open its file, past one RestartSec= and both
# preflights; for its connection, which it retries every 1.5 s; and how long the port may be open
# with the writer not connected before that is a fault. dump978-fa opens the port before it looks
# for its stick, so with a dead one it is open for a moment at each of its restarts.
START_WAIT_S=60
CONNECT_WAIT_S=30
REFUSED_S=10
# How old a writer's "refused" status may be and still say why it is not recording now: a refusing
# writer is started again every RestartSec=, 30 s, and writes its status anew each time.
REFUSAL_FRESH_S=180
# How long the install waits for each stream's first expiry. A long one goes on without it.
EXPIRE_WAIT_S=60
# How long a 1090 writer that failed may take to be tried again and its preflight to refuse: its
# RestartSec=, 30 s, and the checks before the refusal.
RETRY_WAIT_S=45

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

# past_mtime <file>: a file dated ahead of the clock (the clock was ahead when it was written) gets
# the time it is now, and CHANGED=1. No restart would make a process newer than the old time; one
# started after this is not older than the new one. systemd compares a unit file's or
# drop-in's time with the one it loaded, so a daemon-reload must follow for those.
past_mtime() {
  local f=$1 at now
  at=$(stat -c %Y -- "$f") || die "could not read the time of $f"
  now=$(date +%s)
  if ((at <= now)); then return 0; fi
  guard_path "$f"
  log "$f is dated $(date -u -d "@$at" +%Y-%m-%dT%H:%M:%SZ), ahead of the clock; dating it now"
  # -h, as stat reads it: a link's own time.
  run touch -m -h -d "@$now" -- "$f" || die "could not set the time of $f"
  CHANGED=1
}

# --- names ------------------------------------------------------------------------------

instance()    { printf 'adsb-uat-writer@%s.service\n' "$1"; }
dropin()      { printf '%s/%s.d/10-min-free.conf\n' "$UNIT_DIR" "$(instance "$1")"; }
state_dir()   { printf '%s/uat-%s-writer\n' "$ADSB_STATE_DIR" "$1"; }
archive_dir() { printf '%s/uat-%s\n' "$MP" "$1"; }
expire_unit() { printf 'adsb-uat-expire@%s.%s\n' "$1" "$2"; }    # <instance> <service|timer>
expire_dropin() { printf '%s/%s.d/10-instance.conf\n' "$UNIT_DIR" "$(expire_unit "$1" service)"; }

# threshold <instance>: its --min-free-gb, over the 1090 writer's archive.min_free_gb.
threshold() {
  local over
  case $1 in
    ground) over=4 ;;
    air) over=2 ;;
    *) die "no threshold for the instance '$1'" ;;
  esac
  awk -v m="$MIN_FREE_GB" -v o="$over" 'BEGIN { printf "%.10g\n", m + o }'
}

# prop <property> <unit>: one property, or "" when it cannot be read.
prop() {
  systemctl show -p "$1" --value "$2" 2>/dev/null || true
}

# --- what must be there first ---------------------------------------------------------------

# need: the tools, the settings and the other steps' programs. Asked for with 978 to record, or for
# the expiry on a rig that has recorded it, so a rig that never had it cannot fail here. ⛔ With 978
# off, only once the writers are stopped and disabled: what is missing here must not leave them running.
# Sets MIN_FREE_GB and MOUNT_UNIT.
MIN_FREE_GB=
MOUNT_UNIT=
need() {
  local t
  for t in python3 systemctl systemd-analyze systemd-escape journalctl getent useradd usermod passwd \
           id find ps od ss setpriv nsenter cmp blkid findmnt; do
    command -v "$t" >/dev/null || die "$t is not installed"
  done
  MIN_FREE_GB=$(station_get archive.min_free_gb) \
    || die "station.yml has no archive.min_free_gb: add the archive: block from config/station.<role>.example.yml"
  [[ $MIN_FREE_GB =~ ^[0-9]+([.][0-9]+)?$ ]] \
    || die "archive.min_free_gb '$(printable "$MIN_FREE_GB")' must be a number of GiB"
  MOUNT_UNIT=$(systemd-escape --path --suffix=mount "$MP")
  getent group "$GROUP_NAME" >/dev/null || die "no group $GROUP_NAME: run setup/steps/05-config.sh first"
  # Compared, not only present: one from before 978 has no --stream.
  cmp -s "$ADSB_REPO/bin/adsb-writer" "$WRITER" \
    || die "$WRITER is missing or not this checkout's: run setup/steps/40-archive-writer.sh first"
  cmp -s "$ADSB_REPO/bin/archive-preflight" "$ARCHIVE_PREFLIGHT" \
    || die "$ARCHIVE_PREFLIGHT is missing or not this checkout's: run setup/steps/30-archive-drive.sh first"
  [[ -x $CLOCK_PREFLIGHT ]] \
    || die "$CLOCK_PREFLIGHT is not installed: run setup/steps/20-portable-clock.sh or 20-stationary-clock.sh (by role) first"
}

# --- the account ------------------------------------------------------------------------------

password_locked() {
  [[ $(passwd -S "$UAT_USER" 2>/dev/null | awk '{ print $2 }') == L ]]
}

# account_problem: step 45's rules, for adsb-uat. Prints what is wrong with the account, or nothing
# when it is the one this step makes. The lock is checked last, so a problem printed after "not
# locked" is the only one. ⛔ In no other group: adsb-operator carries a sudoers rule (step 60), so
# the unit grants it per run, with NoNewPrivileges=yes.
account_problem() {
  local pw uid gid home shell ggid groups max
  pw=$(getent passwd "$UAT_USER") || { echo "there is no user $UAT_USER"; return 0; }
  IFS=: read -r _ _ uid gid _ home shell <<<"$pw"
  max=$(awk '$1 == "SYS_UID_MAX" { print $2 }' /etc/login.defs 2>/dev/null) || max=
  [[ $max =~ ^[0-9]+$ ]] || max=999
  if [[ ! $uid =~ ^[0-9]+$ ]] || ! ((uid > 0 && uid <= max)); then
    echo "$UAT_USER has UID $uid, not a system UID (1-$max)"; return 0
  fi
  ggid=$(getent group "$UAT_USER" | cut -d: -f3) || ggid=
  [[ -n $ggid && $gid == "$ggid" ]] \
    || { echo "$UAT_USER's primary group is GID $gid, not its own group $UAT_USER"; return 0; }
  [[ $home == /nonexistent ]] || { echo "$UAT_USER's home is $home, not /nonexistent"; return 0; }
  [[ $shell == /usr/sbin/nologin ]] || { echo "$UAT_USER's shell is $shell, not /usr/sbin/nologin"; return 0; }
  groups=$(id -Gn "$UAT_USER" 2>/dev/null) || groups=
  [[ $groups == "$UAT_USER" ]] || { echo "$UAT_USER is in the groups '$groups', not its own group alone"; return 0; }
  password_locked || echo "$UAT_USER's password is not locked"
}

# ensure_account: made if absent; one whose only fault is an unlocked password is locked and kept;
# a name that exists with any other property is never adopted.
ensure_account() {
  local problem
  if getent passwd "$UAT_USER" >/dev/null; then
    log "user $UAT_USER exists"
  else
    getent group "$UAT_USER" >/dev/null \
      && die "a group $UAT_USER exists with no user of that name, so this step did not make it. Check what it owns (find / -xdev -group $UAT_USER), then remove it by hand (groupdel $UAT_USER) and run this step again"
    run useradd --system --user-group --no-create-home --home-dir /nonexistent \
      --shell /usr/sbin/nologin "$UAT_USER"
  fi
  problem=$(account_problem)
  if [[ $problem == "$UAT_USER's password is not locked" ]]; then
    run usermod -L "$UAT_USER"
    problem=$(account_problem)
  fi
  [[ -z $problem ]] \
    || die "$problem, so it is not the account this step makes and was not adopted. Check what it owns (find / -xdev -user $UAT_USER), then remove it by hand (userdel $UAT_USER) and run this step again"
}

# --- the directories ----------------------------------------------------------------------------

# install_state_dir <instance>: its status and lock directory. Its parent is root's, so no other
# account can swap it under these commands.
install_state_dir() {
  local d f
  d=$(state_dir "$1")
  guard_path "$d"
  ensure_state_dir
  [[ ! -L $d ]] || die "$d is a symbolic link; look at what it points to, remove the link by hand (rm $d), then run this step again"
  [[ -d $d ]] || run mkdir -- "$d"
  if [[ $(stat -c '%U:%G' -- "$d") != "$UAT_USER:$GROUP_NAME" ]]; then
    run chown -h -- "$UAT_USER:$GROUP_NAME" "$d"
  fi
  # The leading 0 clears bits a plain 2750 would leave on a directory (step 40's note).
  if [[ $(stat -c '%a' -- "$d") != 2750 ]]; then run chmod 02750 -- "$d"; fi
  # A status or a lock another account made, as root running the writer by hand would, is one the
  # writer may not open. Both are made again at its next start.
  while IFS= read -r -d '' f; do
    run rm -f -- "$f"
  done < <(find "$d" -mindepth 1 -maxdepth 1 ! -type d ! -user "$UAT_USER" -print0)
}

# own_archive_dir <instance>: archive-preflight makes a missing one, and does not change the owner of
# one that is there. A drive from another rig, or from before a rebuild, can carry another UID. The
# writer and the preflight's probe get in by the group all the same; this makes the owner right too.
own_archive_dir() {
  local d
  d=$(archive_dir "$1")
  if [[ -L $d || ! -d $d || $(stat -c '%U' -- "$d") == "$UAT_USER" ]]; then return 0; fi
  run chown -h -- "$UAT_USER:$GROUP_NAME" "$d"
}

# --- the unit --------------------------------------------------------------------------------------

# sandbox <ReadWritePaths>: what the writers' unit and the expiry's share, but for the network.
sandbox() {
  cat <<EOF
NoNewPrivileges=yes
CapabilityBoundingSet=
ProtectSystem=strict
# "-": with no drive the directory is not there, and the preflight is to say so, not the namespace.
# ⚠️ The limit of it: beast/ is 2770 to $GROUP_NAME, a group this process has, so only the read-only
# view ProtectSystem=strict gives it keeps it out. That view is set up at the start. A drive mounted
# again while the process lives could appear in it writable (reasoned, not tried).
# archive-preflight's 978 probe runs as the same account and group, and so has a sandbox of its own
# with these settings: any process of the account could take it over. Change both together.
ReadWritePaths=$1
ProtectHome=yes
PrivateTmp=yes
# ⛔ No PrivateDevices=, ProtectClock= or DevicePolicy=. Each closes the unit's whole cgroup to
# block devices, the '+' preflight included, whose blkid would then find no archive drive (read in
# systemd's documentation, not tried). The account may open no disk or USB node anyway.
ProtectKernelTunables=yes
ProtectKernelModules=yes
ProtectKernelLogs=yes
ProtectControlGroups=yes
RestrictNamespaces=yes
RestrictRealtime=yes
RestrictSUIDSGID=yes
RemoveIPC=yes
LockPersonality=yes
MemoryDenyWriteExecute=yes
SystemCallArchitectures=native
SystemCallFilter=@system-service
EOF
}

render_unit() {
  cat >"$WORK/unit" <<EOF
# Rendered by setup/steps/42-uat-writer.sh. Do not edit; re-run the step.
[Unit]
Description=adsb-receiver 978 UAT archive writer (%i)
# Wanted, not required, for step 40's reason: a failed mount still lets the start run, the
# preflight refuse it, and Restart= try again.
Wants=$MOUNT_UNIT
After=$MOUNT_UNIT
# Ordering only; nothing here pulls these in. After the 1090 writer, so at boot its preflight is not
# kept waiting for archive-preflight's lock by this one's. The writer waits for the port itself.
After=network.target chrony.service gpsd.socket $WRITER_1090 dump978-fa.service
StartLimitIntervalSec=0

[Service]
User=$UAT_USER
Group=$UAT_USER
# Per run: the account is not in the group in /etc/group, since the group carries a sudoers rule.
SupplementaryGroups=$GROUP_NAME
# Files 0660, directories 2770 by inheritance, as the 1090 writer's.
UMask=0007
# ⛔ First. An archive-preflight from before 978, which a rollback puts back, ignores its arguments:
# it would do the 1090 run's repairs on beast/, with no lock, at every retry of this unit.
ExecStartPre=/usr/bin/grep -qF -e --stream $ARCHIVE_PREFLIGHT
# '+' runs them as root, outside the sandbox, as the 1090 unit does. archive-preflight needs it: it
# reads the root-only station.yml, probes the drive and creates the directory. clock-preflight does not.
ExecStartPre=+$CLOCK_PREFLIGHT
ExecStartPre=+$ARCHIVE_PREFLIGHT --stream uat-%i
# MIN_FREE_GB is the instance's own, from its drop-in. Without one it is empty, which the writer
# refuses. The lock is the writer's own, so no flock. ⛔ Never recording.lock.
ExecStart=$WRITER --stream uat-%i --min-free-gb \${MIN_FREE_GB}
Restart=on-failure
RestartSec=30s
# With the drive out, each retry prints both preflights' output. The journal is shared with 1090.
LogRateLimitIntervalSec=5min
LogRateLimitBurst=100
# When the box runs out of memory, the kernel takes this before readsb or the 1090 writer.
OOMScoreAdjust=500
$(sandbox "-$MP/uat-%i $ADSB_STATE_DIR/uat-%i-writer")
RestrictAddressFamilies=AF_INET AF_UNIX
IPAddressDeny=any
IPAddressAllow=localhost

[Install]
WantedBy=multi-user.target
EOF
}

render_dropin() {
  cat >"$WORK/dropin.$1" <<EOF
# Rendered by setup/steps/42-uat-writer.sh from station.yml's archive.min_free_gb. Do not edit;
# re-run the step.
[Service]
Environment=MIN_FREE_GB=$(threshold "$1")
EOF
}

# render_expire: the expiry's service and timer, and each instance's drop-in.
render_expire() {
  local i
  cat >"$WORK/expire.service" <<EOF
# Rendered by setup/steps/42-uat-writer.sh. Do not edit; re-run the step.
[Unit]
Description=adsb-receiver expiry of leftover 978 UAT recordings (%i)
# Ordering only, and no Wants= of the mount: a drive that is out stays the 1090 writer's to ask for.
# After the 1090 writer, for archive-preflight's lock at boot, as adsb-uat-writer@.service is.
After=$MOUNT_UNIT $WRITER_1090
# No drive, or nothing in this stream's directory: skipped, which is no failure. An empty date
# directory counts as something; the run then finds no file and ends well.
ConditionPathIsMountPoint=$MP
ConditionDirectoryNotEmpty=$MP/uat-%i

[Service]
Type=oneshot
# A oneshot has no limit of its own. This one is for the preflight and again for the expiry, so a run
# that hangs on a bad drive ends before the next is due, and the other stream's waiting run gets its
# turn. A long expiry cut short here goes on from there at the next run.
TimeoutStartSec=4min
User=$UAT_USER
Group=$UAT_USER
# As adsb-uat-writer@.service, for its reasons: the group per run, and the file modes.
SupplementaryGroups=$GROUP_NAME
UMask=0007
# ⛔ First. A rollback leaves this unit with an older tree's programs. An archive-preflight from
# before 978 ignores its arguments and would repair beast/; an adsb-writer from before
# --expire-only refuses it. grep's exit 1 here skips the run, which is no failure.
# '+': outside the sandbox. systemd takes any exit from 1 to 254 here for a skip, its own setup
# failures included, so a sandbox that cannot be set up (a missing state directory) would skip every
# run in silence. With '+' it is met first by ExecStart=, and fails the run (reasoned, not tried).
ExecCondition=+/usr/bin/grep -qF -e --stream $ARCHIVE_PREFLIGHT
ExecCondition=+/usr/bin/grep -qF -e --expire-only $WRITER
# '+': as root, outside the sandbox, as in adsb-uat-writer@.service. The drive may have gone since
# the conditions: this looks for it and its mount again, and exits 2, before anything is made or
# deleted. It also renames a stopped writer's .part to .torn, which the expiry may then delete.
ExecStartPre=+$ARCHIVE_PREFLIGHT --stream uat-%i
# MIN_FREE_GB is the instance's own, from its drop-in. Without one it is empty, which adsb-writer
# refuses. ⛔ Never beast.
ExecStart=$WRITER --stream uat-%i --expire-only --min-free-gb \${MIN_FREE_GB}
# The preflight prints its evidence at every run. The journal is shared with 1090.
LogRateLimitIntervalSec=5min
LogRateLimitBurst=100
OOMScoreAdjust=500
$(sandbox "-$MP/uat-%i $ADSB_STATE_DIR/uat-%i-writer")
RestrictAddressFamilies=AF_UNIX
IPAddressDeny=any
EOF
  for i in "${INSTANCES[@]}"; do
    {
      echo "# Rendered by setup/steps/42-uat-writer.sh from station.yml's archive.min_free_gb. Do not edit;"
      echo "# re-run the step."
      if [[ $i == air ]]; then
        echo "[Unit]"
        echo "# Ground's threshold is the higher one, so it goes first when both are due. Order alone: a"
        echo "# ground run that fails or is skipped does not stop this one."
        echo "After=$(expire_unit ground service)"
      fi
      echo "[Service]"
      echo "Environment=MIN_FREE_GB=$(threshold "$i")"
    } >"$WORK/expire.$i"
  done
  cat >"$WORK/expire.timer" <<EOF
# Rendered by setup/steps/42-uat-writer.sh. Do not edit; re-run the step.
# As often as the 1090 writer looks at free space, which is at its rotations, on the 10 minutes; 3
# minutes after them, and off the health sender's 5. The uploader's timer counts from boot, so it can
# fall on any minute. By the wall clock, so the next run depends on no earlier one, skipped or not.
# Both instances have the same times: due together, they are queued together, and After= orders them
# (seen with user units on the author's machine, systemd 259; the rigs have 257).
[Unit]
Description=adsb-receiver expiry of leftover 978 UAT recordings (%i), every 10 minutes

[Timer]
OnCalendar=*:3/10
AccuracySec=1s

[Install]
WantedBy=timers.target
EOF
}

# enabled_by <unit> <file>: it is enabled, by links to this step's file alone.
enabled_by() {
  local links
  links=$(enable_links "$1")
  [[ -n $links ]] || return 1
  ! grep -qvF -- "-> $UNIT_DIR/$2" <<<"$links"
}

instance_enabled() { enabled_by "$(instance "$1")" "$TEMPLATE"; }

# runs_as_set <instance> <PID>: the process has this stream and this threshold on its command line.
runs_as_set() {
  local cmd
  cmd=$(tr '\0' ' ' 2>/dev/null <"/proc/$2/cmdline") || cmd=
  [[ $cmd == *" --stream uat-$1 --min-free-gb $(threshold "$1") " ]]
}

# restart_reason <instance>: print why the running process is stale, or nothing. Read from the
# process, so step 40 having replaced the program, or a run killed before its restart, is seen.
# ⚠️ A file dated ahead of the clock is skipped: it cannot be compared with the start. The install
# has none by here, by past_mtime, unless the clock stepped back since. The verify changes no file,
# so it skips one while it is ahead: that is --verify alone, or a clock that stepped back after the
# install. If the time is still ahead at the next install, that dates the file and restarts the
# writers that run on it once.
restart_reason() {
  local pid etimes now changed f
  pid=$(prop MainPID "$(instance "$1")")
  [[ $pid =~ ^[1-9][0-9]*$ ]] || return 0
  if ! runs_as_set "$1" "$pid"; then
    echo "PID $pid does not have --stream uat-$1 --min-free-gb $(threshold "$1")"
    return 0
  fi
  etimes=$(ps -o etimes= -p "$pid" 2>/dev/null | tr -d ' ') || etimes=
  [[ $etimes =~ ^[0-9]+$ ]] || return 0
  for f in "$WRITER" "$UNIT_DIR/$TEMPLATE" "$(dropin "$1")"; do
    changed=$(stat -c %Y -- "$f") || continue
    now=$(date +%s)
    if ((changed > now - etimes && changed <= now)); then
      echo "$f changed after PID $pid started"
      return 0
    fi
  done
}

# start_or_restart <instance> <changed>: <changed> is 1 when this run installed or re-dated a file it
# runs on: then it is restarted whatever the times say. --no-block, since the preflights can wait on
# the drive; what came of it is the verify's.
start_or_restart() {
  local u state sub reason
  u=$(instance "$1")
  guard_unit "$u"
  state=$(prop ActiveState "$u")
  sub=$(prop SubState "$u")
  case $state in
    ''|inactive|failed) run systemctl --no-block start "$u"; return 0 ;;
  esac
  reason=$(restart_reason "$1")
  if [[ -z $reason && $2 == 1 ]]; then reason="this run installed or re-dated a file it runs on"; fi
  if [[ -z $reason && $sub == auto-restart ]]; then reason="it is waiting between retries"; fi
  if [[ -n $reason ]]; then
    log "restarting $u: $reason"
    run systemctl --no-block restart "$u"
  else
    log "$u is $state ($sub), and nothing shows it on an older version; not restarted"
  fi
}

# --- install ----------------------------------------------------------------------------------------

remove_uat_writers() {
  local i u
  for i in "${INSTANCES[@]}"; do
    u=$(instance "$i")
    stop_if_running "$u"
    if [[ -n $(enable_links "$u") ]]; then unit disable "$u"; fi
  done
}

# had_978: this rig has recorded 978, or was set up to. Not asked of the archive, whose drive may be
# out, or another rig's. So a rebuilt rig with 978 off, whose only trace of 978 is uat-air/ and
# uat-ground/ on its drive, gets no expiry: those files stay until they are pulled or deleted by hand.
had_978() {
  [[ -d $(state_dir air) || -d $(state_dir ground) ]]
}

# stop_expiry: the timers first, so that they cannot start a service again. The files stay.
stop_expiry() {
  local i t
  for i in "${INSTANCES[@]}"; do
    t=$(expire_unit "$i" timer)
    stop_if_running "$t"
    if [[ -n $(enable_links "$t") ]]; then unit disable "$t"; fi
  done
  for i in "${INSTANCES[@]}"; do stop_if_running "$(expire_unit "$i" service)"; done
}

# install_expiry: with 978 off, on a rig that had it. The writers are stopped by now.
install_expiry() {
  local i t reload=0 timer_changed
  ensure_account
  for i in "${INSTANCES[@]}"; do
    install_state_dir "$i"
    own_archive_dir "$i"
  done
  render_expire
  install_if_changed "$WORK/expire.service" "$UNIT_DIR/$EXPIRE_SERVICE" 0644 root:root
  if ((CHANGED)); then reload=1; fi
  for i in "${INSTANCES[@]}"; do
    install_if_changed "$WORK/expire.$i" "$(expire_dropin "$i")" 0644 root:root
    if ((CHANGED)); then reload=1; fi
  done
  install_if_changed "$WORK/expire.timer" "$UNIT_DIR/$EXPIRE_TIMER" 0644 root:root
  timer_changed=$CHANGED
  if ((timer_changed)); then reload=1; fi
  for i in "${INSTANCES[@]}"; do
    if [[ $(prop NeedDaemonReload "$(expire_unit "$i" service)") == yes \
       || $(prop NeedDaemonReload "$(expire_unit "$i" timer)") == yes ]]; then reload=1; fi
  done
  if ((reload)); then run systemctl daemon-reload; fi
  for i in "${EXPIRE_ORDER[@]}"; do
    t=$(expire_unit "$i" timer)
    enabled_by "$t" "$EXPIRE_TIMER" || unit reenable "$t"
    if [[ $(prop ActiveState "$t") != active ]]; then
      unit start "$t"
    elif ((timer_changed)); then
      unit restart "$t"
    fi
  done
  run_expiry
}

# run_expiry: each stream's service once, now, so that the verify has a run on what is installed to
# read. It deletes nothing the timer would not: adsb-writer --expire-only returns at once unless free
# space is under the threshold. No outcome of it fails the step; the verify says what came of it.
run_expiry() {
  local i u rc
  for i in "${EXPIRE_ORDER[@]}"; do
    u=$(expire_unit "$i" service)
    guard_unit "$u"
    rc=0
    # A start of a oneshot returns when it has ended. timeout ends the waiting, not the run.
    run timeout "$EXPIRE_WAIT_S" systemctl start "$u" || rc=$?
    case $rc in
      0) ;;
      124) warn "$u had not ended after $EXPIRE_WAIT_S s, and goes on without this step: a first expiry can be long. See: journalctl -u $u" ;;
      *) warn "$u did not run to a good end (systemctl exit $rc); the verify says more" ;;
    esac
  done
}

install_step() {
  local i u writer_changed template_changed reload=0
  local -A changed=()
  if [[ -z $UAT_SERIAL ]]; then
    log "no 978 on this rig: $UAT_WHY"
    remove_uat_writers
    if had_978; then need; install_expiry; else stop_expiry; fi
    return 0
  fi
  ensure_account
  for i in "${INSTANCES[@]}"; do
    install_state_dir "$i"
    own_archive_dir "$i"
  done
  # Step 40 judges the program by its content, owner and mode, never its time, so dating it here
  # restarts no 1090 writer.
  CHANGED=0
  past_mtime "$WRITER"
  writer_changed=$CHANGED
  render_unit
  install_if_changed "$WORK/unit" "$UNIT_DIR/$TEMPLATE" 0644 root:root
  past_mtime "$UNIT_DIR/$TEMPLATE"
  template_changed=$CHANGED
  for i in "${INSTANCES[@]}"; do
    render_dropin "$i"
    install_if_changed "$WORK/dropin.$i" "$(dropin "$i")" 0644 root:root
    past_mtime "$(dropin "$i")"
    changed[$i]=$((writer_changed || template_changed || CHANGED))
    if ((template_changed || CHANGED)) || [[ $(prop NeedDaemonReload "$(instance "$i")") == yes ]]; then reload=1; fi
  done
  if ((reload)); then run systemctl daemon-reload; fi
  stop_expiry    # before a writer starts: each run holds its stream's writer's lock
  for i in "${INSTANCES[@]}"; do
    u=$(instance "$i")
    instance_enabled "$i" || unit reenable "$u"
    start_or_restart "$i" "${changed[$i]}"
  done
}

# --- verify -----------------------------------------------------------------------------------------

# verify_state_dir <instance>: there, and as install_state_dir makes it.
verify_state_dir() {
  local d st
  d=$(state_dir "$1")
  st=$(stat -c '%U:%G %a' -- "$d" 2>/dev/null) || st=missing
  [[ $st == "$UAT_USER:$GROUP_NAME 2750" ]] || die "$d is $st, not $UAT_USER:$GROUP_NAME 2750; run this step without --verify"
}

# verify_expiry_off <why>: neither timer is running or enabled.
verify_expiry_off() {
  local i t s
  for i in "${INSTANCES[@]}"; do
    t=$(expire_unit "$i" timer)
    s=$(prop ActiveState "$t")
    [[ -z $s || $s == inactive || $s == failed ]] || die "$t is $s, and $1; run this step without --verify"
    [[ -z $(enable_links "$t") ]] || die "$t is still enabled, and $1; run this step without --verify"
  done
}

# verify_next_elapse <timer>: it is armed. systemd gives no next elapse while the service the timer
# started runs, and arms it again when that ends, so an empty one is asked for again.
verify_next_elapse() {
  local i next
  for ((i = 0; i < 5; i++)); do
    if ((i > 0)); then sleep 1; fi
    next=$(prop NextElapseUSecRealtime "$1")
    if [[ -n $next && $next != n/a && $next != infinity && $next != 0 ]]; then
      log "$1 next fires $next"
      return 0
    fi
    if [[ $(prop SubState "$1") == running ]]; then
      log "$1 has started its service, which has not ended; it is armed again when that ends"
      return 0
    fi
  done
  die "$1 has no next elapse, so it will not run again; run this step without --verify"
}

# skip_reason <instance>: which of the unit's two conditions does not hold now, for the log.
skip_reason() {
  local d
  d=$(archive_dir "$1")
  if [[ -z $(findmnt -nr -o SOURCE --mountpoint "$MP" 2>/dev/null) ]]; then
    echo "no drive is mounted at $MP"
  elif [[ -z $(find "$d" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null) ]]; then
    echo "$d is not there, or is empty"
  else
    echo "no drive was mounted, or $d was empty, at the time"
  fi
}

# report_expiry_run <instance>: what its last run came to. Never a failure of the step: a drive can be
# out, or go in the middle of a run, and the next is 10 minutes away. A skip by the unit's conditions
# is no fault. A skip by an ExecCondition= is told apart by Result=, which keeps it until the next run
# that gets past the conditions. systemd forgets all of it at a reboot.
report_expiry_run() {
  local u state result cond at see
  u=$(expire_unit "$1" service)
  see="See: journalctl -u $u -n 50"
  state=$(prop ActiveState "$u")
  result=$(prop Result "$u")
  cond=$(prop ConditionResult "$u")
  at=$(prop ConditionTimestampMonotonic "$u")
  log "$u: ActiveState=$state Result=$result ConditionResult=$cond"
  if [[ $state == activating ]]; then
    log "$u is running now, so what it comes to is not known yet"
  elif [[ ! $at =~ ^[1-9] ]]; then
    log "$u has not been started since the rig booted"
  elif [[ $result == exec-condition ]]; then
    warn "$u SKIPPED A RUN because one of its two checks of the installed programs did not pass, so leftover 978 files are not deleted. $see"
  elif [[ $cond != yes ]]; then
    log "$u skipped its last run: $(skip_reason "$1"). That is no fault"
  elif [[ $state == failed || $result != success ]]; then
    warn "$u FAILED at its last run (Result=$result), so leftover 978 files may not be deleted when the drive fills. $see"
  else
    pass "$u ended well at its last run"
  fi
}

# verify_expiry: with 978 off, on a rig that had it.
verify_expiry() {
  local i u s
  s=$(account_problem)
  [[ -z $s ]] || die "$s; run this step without --verify"
  render_expire
  for u in service timer; do
    s=$UNIT_DIR/adsb-uat-expire@.$u
    cmp -s "$WORK/expire.$u" "$s" || die "$s is missing or differs from its render; run this step without --verify"
  done
  for i in "${INSTANCES[@]}"; do
    s=$(expire_dropin "$i")
    cmp -s "$WORK/expire.$i" "$s" || die "$s is missing or differs from its render; run this step without --verify"
    for u in "$(expire_unit "$i" service)" "$(expire_unit "$i" timer)"; do
      [[ $(prop NeedDaemonReload "$u") != yes ]] || die "systemd has not read the current files of $u; run this step without --verify"
    done
    # A missing one fails every run: the unit's ReadWritePaths= needs it.
    verify_state_dir "$i"
  done
  verify_units "the expiry's units" "$UNIT_DIR/$EXPIRE_SERVICE" "$UNIT_DIR/$EXPIRE_TIMER"
  for i in "${EXPIRE_ORDER[@]}"; do
    u=$(expire_unit "$i" timer)
    enabled_by "$u" "$EXPIRE_TIMER" || die "$u is not enabled; run this step without --verify"
    s=$(prop ActiveState "$u")
    [[ $s == active ]] || die "$u is ${s:-not loaded}, not active; run this step without --verify"
    verify_next_elapse "$u"
    pass "$u is enabled and active: below $(threshold "$i") GiB free, leftover $i files are deleted"
    report_expiry_run "$i"
  done
}

verify_no_uat() {
  local i u s
  for i in "${INSTANCES[@]}"; do
    u=$(instance "$i")
    s=$(prop ActiveState "$u")
    [[ -z $s || $s == inactive || $s == failed ]] || die "$u is $s, and there is no 978 on this rig ($UAT_WHY); run this step without --verify"
    [[ -z $(enable_links "$u") ]] || die "$u is still enabled, and there is no 978 on this rig ($UAT_WHY); run this step without --verify"
  done
  pass "no 978 on this rig ($UAT_WHY): neither 978 writer runs or is enabled"
  if had_978; then
    need
    verify_expiry
  else
    verify_expiry_off "this rig has never recorded 978"
  fi
}

# read_status <instance>: J_PID, J_STATE and J_CONNECTED from its writer.json, and J_AGE, the whole
# seconds since its updated_at ("?" if that is not a time), or "". The file is the account's to
# write, so it is not followed if it is a link, and only plain characters print.
J_PID='' J_STATE='' J_CONNECTED='' J_AGE=''
read_status() {
  J_PID='' J_STATE='' J_CONNECTED='' J_AGE=''
  read -r J_PID J_STATE J_CONNECTED J_AGE < <(python3 - "$(state_dir "$1")/writer.json" <<'PY' 2>/dev/null
import calendar, json, os, re, stat, sys, time
fd = os.open(sys.argv[1], os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
if not stat.S_ISREG(os.fstat(fd).st_mode):
    sys.exit(1)
s = json.loads(os.read(fd, 1 << 20))
try:
    age = int(time.time()) - calendar.timegm(time.strptime(s.get("updated_at"), "%Y-%m-%dT%H:%M:%SZ"))
except (TypeError, ValueError):
    age = "?"
print(*(re.sub(r"[^A-Za-z0-9_-]", "?", str(s.get(k)))[:40] or "?" for k in ("pid", "state", "connected")), age)
PY
  ) || true
}

# held_part <instance> <PID>: the descriptor of the .part the process has open in its own directory,
# and the file's name, tab between; "" if none. Never by the name: at a rotation it changes.
held_part() {
  find "/proc/$2/fd" -maxdepth 1 -type l -lname "$(archive_dir "$1")/*.part" -printf '%p\t%l\n' 2>/dev/null | head -n1 || true
}

# wait_recording <instance> <seconds>: until its process holds a .part and its status is that
# process's. Sets W_PID and W_PART; returns 1 if it does not come to that.
W_PID='' W_PART=''
wait_recording() {
  local u i
  u=$(instance "$1")
  for ((i = 0; i <= $2; i++)); do
    if ((i > 0)); then sleep 1; fi
    W_PID=$(prop MainPID "$u")
    if [[ $W_PID =~ ^[1-9][0-9]*$ && $(prop SubState "$u") == running ]]; then
      W_PART=$(held_part "$1" "$W_PID")
      read_status "$1"
      if [[ -n $W_PART && $J_PID == "$W_PID" ]]; then return 0; fi
    fi
  done
  return 1
}

show_journal() {
  log "the last lines of $1's journal (raw output follows)"
  { journalctl -u "$1" -n 25 -o cat --no-pager 2>/dev/null || true; } | LC_ALL=C tr -c '[:print:]\n' '?'
  echo "----"
}

# why_not_recording <instance>: a drive that is out, a clock not set, or a drive too full is no fault
# of the install: warned, and it returns 0 (PLAN §9c, §9i). Anything else fails the step, except a
# writer that was only slow to start: then it returns 1. writer.json outlives the process that wrote
# it, so only a recent refusal counts: an old one says nothing about why this start failed.
why_not_recording() {
  local u p rc
  u=$(instance "$1")
  show_journal "$u"
  for p in "$CLOCK_PREFLIGHT" "$ARCHIVE_PREFLIGHT --stream uat-$1"; do
    rc=0
    log "$p (raw output follows)"
    # shellcheck disable=SC2086  # the command and its option, on purpose
    $p || rc=$?
    echo "----"
    case $rc in
      0) ;;
      2) warn "$u IS NOT RECORDING: ${p##*/} says not ready, for a reason outside the rig (above). The step passes; systemd tries again every 30 s"
         return 0 ;;
      *) die "${p##*/} could not run its check (exit $rc); see its output above" ;;
    esac
  done
  read_status "$1"
  if [[ $J_STATE == refused && $J_AGE =~ ^[0-9]+$ ]] && ((J_AGE <= REFUSAL_FRESH_S)); then
    warn "$u IS NOT RECORDING: free space is under its threshold, $(threshold "$1") GiB, and deleting its own files would not reach it (its journal, above). 978 gives way to 1090 by design, and the step passes. Pull the drive"
    return 0
  fi
  if wait_recording "$1" "$START_WAIT_S"; then return 1; fi
  die "$u is not recording, and both its preflights pass (ActiveState=$(prop ActiveState "$u"), status '${J_STATE:-none}'); see its journal: journalctl -u $u -n 50"
}

# verify_process <instance>: the running writer is the account, with the one group granted, no way to
# gain privileges, and this step's settings. Sets W_GROUPS, its groups as setpriv takes them.
W_GROUPS=''
verify_process() {
  local st uid gid op g nnp uids
  st=$(cat "/proc/$W_PID/status" 2>/dev/null) || die "$(instance "$1") (PID $W_PID) stopped while it was being checked; run this step again"
  uid=$(id -u "$UAT_USER")
  gid=$(id -g "$UAT_USER")
  op=$(getent group "$GROUP_NAME" | cut -d: -f3)
  uids=$(awk '$1 == "Uid:" { print $2, $3, $4, $5 }' <<<"$st")
  W_GROUPS=$(awk '$1 == "Groups:" { for (i = 2; i <= NF; i++) printf "%s%s", (i > 2 ? "," : ""), $i }' <<<"$st")
  nnp=$(awk '$1 == "NoNewPrivs:" { print $2 }' <<<"$st")
  log "$(instance "$1") (PID $W_PID): UIDs $uids; groups ${W_GROUPS:-(none)}; NoNewPrivs ${nnp:-?}"
  [[ $uids == "$uid $uid $uid $uid" ]] || die "$(instance "$1") does not run as $UAT_USER (UID $uid); run this step without --verify"
  [[ ,$W_GROUPS, == *",$op,"* ]] || die "$(instance "$1") does not have the group $GROUP_NAME; run this step without --verify"
  for g in ${W_GROUPS//,/ }; do
    [[ $g == "$gid" || $g == "$op" ]] || die "$(instance "$1") has the group $g, which this step does not give it; run this step without --verify"
  done
  [[ $nnp == 1 ]] || die "$(instance "$1") can gain privileges (NoNewPrivs ${nnp:-unreadable}), and its group has a sudoers rule; run this step without --verify"
  runs_as_set "$1" "$W_PID" || die "$(instance "$1") does not run with --stream uat-$1 --min-free-gb $(threshold "$1"); run this step without --verify"
}

# writable_by <PID> <path>...: for each path, "w <path>" if a process like that one may write it, else
# "- <path>", then "done". Asked of the kernel with access(2), in the process's own mount namespace
# and with its ids and groups, which writes nothing. bash's -w sees a read-only mount.
writable_by() {
  local pid=$1
  shift
  # shellcheck disable=SC2016  # expanded by the inner bash
  nsenter --mount --target "$pid" -- \
    setpriv --reuid "$(id -u "$UAT_USER")" --regid "$(id -g "$UAT_USER")" --groups "$W_GROUPS" --no-new-privs -- \
    bash -c 'for p; do if [[ -w $p ]]; then echo "w $p"; else echo "- $p"; fi; done; echo done' bash "$@" 2>&1 || true
}

# verify_reach <instance>: the writer can write its own two directories and none of 1090's, nor the
# other instance's. Its own are the control: were the question not asked properly, they would fail.
verify_reach() {
  local out own other=air
  if [[ $1 == air ]]; then other=ground; fi
  own=("$(archive_dir "$1")" "$(state_dir "$1")")
  out=$(writable_by "$W_PID" "${own[@]}" "$MP" "$MP/beast" "$MP/spool" "$ADSB_STATE_DIR/writer" \
    "$(archive_dir "$other")" "$(state_dir "$other")")
  log "what $(instance "$1") may write (w), of these (raw output follows)"
  printf '%s\n----\n' "$out"
  [[ ${out##*$'\n'} == "done" ]] || die "could not ask what $(instance "$1") (PID $W_PID) may write (above); if it has just stopped, run this step again"
  [[ $(grep '^w ' <<<"$out") == "w ${own[0]}"$'\n'"w ${own[1]}" ]] \
    || die "$(instance "$1") may write something other than exactly ${own[*]} (above): beast/ is the 1090 recording's. Run this step without --verify"
  pass "$(instance "$1") may write its own two directories, and not beast/ or anything else of 1090's"
}

# verify_file <instance>: the open .part is a pcap with the 978 linktype. Read through the process's
# descriptor, so a rotation or a link in its place does not matter.
verify_file() {
  local hdr='' i
  for ((i = 0; i < 5; i++)); do
    hdr=$(od -An -v -tx1 -w24 -N24 -- "${W_PART%%$'\t'*}" 2>/dev/null) || hdr=
    if [[ -n $hdr ]]; then break; fi
    sleep 1    # rotated since it was found
    W_PART=$(held_part "$1" "$W_PID")
  done
  log "${W_PART#*$'\t'}: header$hdr"
  [[ $hdr == " 4d 3c b2 a1 "*" $LINKTYPE_HEX" ]] \
    || die "${W_PART#*$'\t'} is not a nanosecond pcap with linktype 148 (its header is above)"
  pass "$(instance "$1") has ${W_PART#*$'\t'} open, linktype 148"
}

port_open() {
  ss -ltnH 2>/dev/null | awk -v p=":$UAT_PORT" \
    'substr($4, length($4) - length(p) + 1) == p { f = 1 } END { exit !f }'
}

# verify_connected <instance>: connected to dump978-fa. With nothing to connect to, a warning: the
# stick is out or not working, and step 12 says which. With the port open for REFUSED_S on end and
# the writer still not connected, its own settings are at fault, and that fails.
verify_connected() {
  local i open=0
  for ((i = 0; i <= CONNECT_WAIT_S; i++)); do
    read_status "$1"
    if [[ $J_CONNECTED == True ]]; then
      pass "$(instance "$1") is connected to port $UAT_PORT"
      return 0
    fi
    if port_open; then open=$((open + 1)); else open=0; fi
    ((open < REFUSED_S)) || die "port $UAT_PORT is open, and $(instance "$1") has not connected to it in $REFUSED_S s; see: journalctl -u $(instance "$1") -n 50"
    sleep 1
  done
  if [[ -z $UAT_DEV ]]; then
    warn "$(instance "$1") RECORDS NO 978: the stick with the serial $UAT_SERIAL is not plugged in. Its files show the gap, and the step passes"
  else
    warn "$(instance "$1") RECORDS NO 978: nothing listens on port $UAT_PORT, with the stick in. Its files show the gap, and the step passes. See: setup/steps/12-uat-decoder.sh --verify"
  fi
}

# verify_account_refused: outside its unit too, the account may not write the 1090 files. /dev/null is
# the control.
verify_account_refused() {
  local as=(setpriv --reuid "$(id -u "$UAT_USER")" --regid "$(id -g "$UAT_USER")" --init-groups)
  if [[ ! -d $MP/beast ]]; then
    log "$MP/beast is not there, so whether $UAT_USER may write it was not checked"
    return 0
  fi
  "${as[@]}" test -w /dev/null || die "could not run a command as $UAT_USER, so what it may write cannot be checked"
  if "${as[@]}" test -w "$MP/beast"; then
    die "$UAT_USER may write $MP/beast, the 1090 recording's; check its owner and mode (ls -ld $MP/beast), then run setup/steps/30-archive-drive.sh"
  fi
  pass "the account $UAT_USER, on its own, may not write $MP/beast"
}

# The 1090 writer's run, before this step does anything: systemd gives each start a new ID.
BEFORE_1090='' BEGAN=''
note_1090() {
  BEGAN=$(date +%s)
  if [[ $(prop SubState "$WRITER_1090") == running ]]; then BEFORE_1090=$(prop InvocationID "$WRITER_1090"); fi
}

# drive_out: print why the archive drive cannot be recorded on, or nothing. archive-preflight's checks
# of the device and its mount, reading only; a drive that is mounted read-write and gives I/O errors
# passes them, and preflight_refusal is for that one. ⛔ Not that script itself: when the 1090 writer is not
# yet active, a 1090 run of it renames every .part no process held a moment before, and a writer that
# started in that moment would have the file it is recording renamed.
drive_out() {
  local label devs src='' opts=''
  label=$(station_get archive.label 2>/dev/null) || return 0
  [[ -n $label ]] || return 0
  devs=$(blkid -c /dev/null -o device -t "LABEL=$label" 2>/dev/null) || true
  label=$(printable "$label")
  if [[ -z $devs ]]; then echo "no device is labeled $label"; return 0; fi
  if [[ $devs == *$'\n'* ]]; then echo "more than one device is labeled $label"; return 0; fi
  read -r src opts < <(findmnt -nr -o SOURCE,OPTIONS --mountpoint "$MP" 2>/dev/null | tail -n1) || true
  if [[ -z $src ]]; then echo "nothing is mounted at $MP"; return 0; fi
  if [[ $(realpath -- "$src") != "$(realpath -- "$devs")" ]]; then
    echo "$MP is mounted from $src, and the drive is now $devs"
  elif [[ ,$opts, != *,rw,* ]]; then
    echo "$MP is mounted read-only"
  fi
}

# preflight_refusal: print the last refusal of the drive by the 1090 writer's own archive-preflight
# since this step began, or nothing. Read from the journal, where systemd files each line under the
# program's name, so a clock refusal is not taken for one. It waits while the writer is between
# retries, since the refusal comes only with the next. ⚠️ The limit: a drive whose errors stop the
# writer but not the preflight's probe, or a refusal the journal dropped, prints nothing, and the step
# then fails.
preflight_refusal() {
  local i line
  for ((i = 0; i <= RETRY_WAIT_S; i++)); do
    if ((i > 0)); then sleep 1; fi
    line=$(journalctl -u "$WRITER_1090" -t "${ARCHIVE_PREFLIGHT##*/}" --since "@$BEGAN" -o cat --no-pager 2>/dev/null \
      | grep -F 'NOT READY: ' | tail -n1) || line=
    if [[ -n $line ]]; then
      printf '%s\n' "${line#*NOT READY: }" | LC_ALL=C tr -c '[:print:]\n' '?' | cut -c1-200
      return 0
    fi
    [[ $(prop ActiveState "$WRITER_1090") == activating ]] || return 0
  done
}

# verify_1090_untouched: a new run of the 1090 writer, or a failed one, fails the step only where 978
# can be the cause: this rig has 978, and the drive both record on is there.
verify_1090_untouched() {
  local s why
  if [[ -z $BEFORE_1090 ]]; then
    log "$WRITER_1090 was not running when this step began, so there was no run of it to interrupt"
    return 0
  fi
  s=$(prop ActiveState "$WRITER_1090")
  if [[ $s == active && $(prop InvocationID "$WRITER_1090") == "$BEFORE_1090" ]]; then
    pass "$WRITER_1090 is still in the run it was in when this step began"
  elif [[ $s == inactive || $s == deactivating ]]; then
    warn "$WRITER_1090 HAS BEEN STOPPED since this step began. This step does not stop it; a maintenance window does. If none is open, see: journalctl -u $WRITER_1090 -n 50"
  elif [[ -z $UAT_SERIAL ]]; then
    warn "$WRITER_1090 WAS RESTARTED, OR HAS FAILED, since this step began (now ${s:-unknown}). This step does not restart it, and there is no 978 on this rig to have caused it, so the step passes. See: journalctl -u $WRITER_1090 -n 50"
  else
    why=$(drive_out)
    if [[ -z $why ]]; then why=$(preflight_refusal); fi
    [[ -n $why ]] \
      || die "$WRITER_1090 was restarted, or has failed, since this step began (now ${s:-unknown}). This step does not restart it, so look for what 978 took from it: journalctl -u $WRITER_1090 -n 50"
    warn "$WRITER_1090 WAS RESTARTED, OR HAS FAILED, since this step began (now ${s:-unknown}), and the archive drive is out or not usable: $why. That is outside the rig, so the step passes; systemd tries the writer again every 30 s"
  fi
}

verify() {
  local i u problem reason st
  if [[ -z $UAT_SERIAL ]]; then
    verify_no_uat
    verify_1090_untouched
    return 0
  fi
  verify_expiry_off "978 is on, so its writers expire their own files"
  find_uat_stick    # it may have been plugged in or pulled since choose_uat looked

  problem=$(account_problem)
  [[ -z $problem ]] || die "$problem; run this step without --verify"
  pass "$UAT_USER is a locked system account, with no shell or home, in its own group alone"

  render_unit
  cmp -s "$WORK/unit" "$UNIT_DIR/$TEMPLATE" || die "$UNIT_DIR/$TEMPLATE is missing or differs from its render; run this step without --verify"
  verify_units "$TEMPLATE" "$UNIT_DIR/$TEMPLATE"
  for i in "${INSTANCES[@]}"; do
    u=$(instance "$i")
    render_dropin "$i"
    cmp -s "$WORK/dropin.$i" "$(dropin "$i")" || die "$(dropin "$i") is missing or differs from its render; run this step without --verify"
    st=$(prop FragmentPath "$u")
    [[ $st == "$UNIT_DIR/$TEMPLATE" ]] || die "systemd loads $u from '$st', not $UNIT_DIR/$TEMPLATE; run this step without --verify"
    [[ $(prop NeedDaemonReload "$u") != yes ]] || die "systemd has not read the current files of $u; run this step without --verify"
    instance_enabled "$i" || die "$u is not enabled; run this step without --verify"
    verify_state_dir "$i"
  done
  pass "both instances are loaded and enabled, with thresholds $(threshold ground) GiB (ground) and $(threshold air) GiB (air) over 1090's $MIN_FREE_GB"

  for i in "${INSTANCES[@]}"; do
    if ! wait_recording "$i" "$START_WAIT_S"; then
      if why_not_recording "$i"; then continue; fi
    fi
    verify_process "$i"
    verify_file "$i"
    verify_reach "$i"
    # By the wall clock, which can step, so not a failure.
    reason=$(restart_reason "$i")
    [[ -z $reason ]] || warn "$(instance "$i") may be on an older version: $reason. Restart it: sudo systemctl restart $(instance "$i")"
    pass "$(instance "$i") is recording as $UAT_USER, with NoNewPrivs 1"
    verify_connected "$i"
  done
  verify_account_refused
  verify_1090_untouched
}

note_1090
choose_uat
if [[ -n $UAT_SERIAL ]]; then need; fi
if ((VERIFY_ONLY == 0)); then
  install_step
fi
verify
