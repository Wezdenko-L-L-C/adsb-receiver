# SPDX-License-Identifier: Apache-2.0
# shellcheck shell=bash
#
# setup/lib.sh: shared helpers for setup/steps/*.sh. Source it; do not run it.
# Each step sets `set -euo pipefail` itself, before sourcing this file.
#
# See docs/PLAN.md §9 for the design these helpers serve.

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
  echo "setup/lib.sh is sourced by the step scripts; it does nothing on its own." >&2
  exit 1
fi

ADSB_REPO=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
ADSB_ETC=/etc/adsb-receiver

# The exit code of a step run with --skip-other-role on the other role's rig
# (PLAN §9b). ⛔ Not 3: station_get exits 3 for an absent key. ⛔ Not 100, its
# value until 2026-10-15: apt-get exits 100 on any error, `run` passes a code
# through, and set -e exits with the failing command's, so a failed install read
# as a role skip. ⚠️ No value is unused: any tool may exit with any code. So the
# code alone is never the skip: setup/update.sh records "skipped (role)" (PLAN
# §9f) only for this code AND, as the last line the step printed in that call,
# require_role's own "==> skipped: this step is for the ..." line, the step's
# first output (CI checks require_role comes first). ⛔ Keep that line's text:
# update.sh matches it, in old trees too, on a rollback. update.sh reads this
# value from the tree it runs, the candidate's or, on a rollback, the applied
# one's, so the two always agree; 117 is outside apt's 100 and curl's codes.
ADSB_RC_OTHER_ROLE=117

# The run directory's paths, written down here once. Steps and bootstrap.sh
# read them from here; update.sh and the login banner, which source nothing,
# carry copies, and CI compares those copies with these values.
# The run directory is root:root 0755, the lock file in it root:root 0644
# (05-config's tmpfiles.d entry). ⛔ Not owned by adsb-receiver, the writer's
# user, as it was until 2026-10-15: root writes here by name (need_reboot's
# append, update.sh's lock and its read of the flag), and a compromised writer
# could have planted a symlink for root to follow (a review, 2026-10-15; the same
# hazard ADSB_HOME_DIR was made for). The writer needs only to open the existing
# lock file to flock it, which a read-only open allows.
ADSB_RUN_DIR=/run/adsb-receiver
# The reboot flag (PLAN §9f: update.sh never reboots; it records that a reboot is
# needed). On tmpfs, so a reboot clears it, which is exactly its meaning.
ADSB_REBOOT_FLAG=$ADSB_RUN_DIR/reboot-required
# The recording lock (PLAN §9f, §9m): held by the writer while it runs, and by
# update.sh while it runs.
# shellcheck disable=SC2034  # read by the steps and bootstrap.sh
ADSB_RECORDING_LOCK=$ADSB_RUN_DIR/recording.lock
# The home-gated opener's own runtime directory (PLAN §9f's 2026-10-04 (night)
# update), root:root 0755, made by step 70's own tmpfiles.d file. It was made
# apart from ADSB_RUN_DIR because that was owned by adsb-receiver, the writer's
# user, where a compromised writer could plant a symlink for a root write by
# name to follow (found by a security review, 2026-10-09); ADSB_RUN_DIR is
# root's too since 2026-10-15 (above). Only root writes here. It outlives each
# run of the oneshot: the banner reads the state between.
# shellcheck disable=SC2034  # read by step 70
ADSB_HOME_DIR=/run/adsb-home-update
# The opener's marker: the opener writes it before it starts the pull window and
# removes it after; while it exists and the opener's unit is running, update.sh
# records opened_by: adsb-home-update. Step 70 passes it to the opener through
# its unit's Environment=; update.sh carries a copy.
# shellcheck disable=SC2034  # read by step 70
ADSB_WINDOW_MARK=$ADSB_HOME_DIR/window-opened-by
# The opener's predicate's last verdict, "<at-home|not-at-home|off|cannot-tell>
# <UTC time>", world-readable, for the login banner, which runs as root but
# reads no station.yml, so that no config value can reach a login's screen
# (setup/files/motd-banner.sh's header). Written by bin/adsb-at-home under its unit (step
# 70 passes the path in Environment=); the banner carries a copy.
# shellcheck disable=SC2034  # read by step 70
ADSB_HOME_STATE=$ADSB_HOME_DIR/home-update-state

# --- Logging -----------------------------------------------------------------

log()  { printf '==> %s\n' "$*"; }
warn() { printf '!!  WARNING: %s\n' "$*" >&2; }
die()  { printf 'xx  FAIL: %s\n' "$*" >&2; exit 1; }
pass() { printf 'ok  PASS: %s\n' "$*"; }

# Print a command, then run it, so the output reads as the guide being followed.
run() { printf '+ %s\n' "$*"; "$@"; }

# need_reboot <reason>: record that a change takes effect only after a reboot.
# Appends the reason to ADSB_REBOOT_FLAG once, as one line (newlines become
# spaces, so it matches itself next time); update.sh copies the reasons into
# status.json, the login banner shows them, and setup/bootstrap.sh reads this
# path from here. Nothing here reboots.
# ADSB_REBOOT_MARK, when setup/bootstrap.sh sets it, names a file of its own:
# every reason is also appended there, even one the flag already holds, so the
# bootstrap knows what THIS run asked for (a re-run in the same boot adds no
# line to the flag).
need_reboot() {
  local reason="$*"
  reason=${reason//$'\r'/ }
  reason=${reason//$'\n'/ }
  [[ -n ${reason// /} ]] || die "need_reboot needs a reason"
  if [[ ! -d ${ADSB_REBOOT_FLAG%/*} ]]; then
    # Before 05-config's tmpfiles.d entry exists (a first build); that entry
    # sets the directory's owner and mode when it runs.
    install -d -m 0755 "${ADSB_REBOOT_FLAG%/*}"
  fi
  if ! grep -qxF -- "$reason" "$ADSB_REBOOT_FLAG" 2>/dev/null; then
    printf '%s\n' "$reason" >>"$ADSB_REBOOT_FLAG"
  fi
  if [[ -n ${ADSB_REBOOT_MARK:-} ]]; then
    printf '%s\n' "$reason" >>"$ADSB_REBOOT_MARK" \
      || warn "could not record the reason in $ADSB_REBOOT_MARK (the bootstrap's per-run list)"
  fi
  warn "REBOOT REQUIRED: $reason (recorded in $ADSB_REBOOT_FLAG)"
}

# --- Arguments -----------------------------------------------------------------

# Every step takes the same arguments. `--verify` runs only the step's check.
# `--skip-other-role` changes only what a role mismatch means (see require_role);
# it names no role, so the role still comes from station.yml (PLAN §9b).
# Sets VERIFY_ONLY and SKIP_OTHER_ROLE to 0 or 1.
VERIFY_ONLY=0
SKIP_OTHER_ROLE=0
# shellcheck disable=SC2034  # VERIFY_ONLY is read by the steps
parse_args() {
  while (($#)); do
    case $1 in
      --verify) VERIFY_ONLY=1 ;;
      --skip-other-role) SKIP_OTHER_ROLE=1 ;;
      -h|--help)
        echo "usage: $0 [--verify] [--skip-other-role]"
        echo "  --verify           run only this step's check of the observable effect"
        echo "  --skip-other-role  if this step is for the other rig, say so and exit $ADSB_RC_OTHER_ROLE"
        echo "                     instead of failing (how update.sh runs every step, PLAN §9b)"
        exit 0 ;;
      *) die "unknown argument: $1 (usage: $0 [--verify] [--skip-other-role])" ;;
    esac
    shift
  done
}

# Re-run the calling step under sudo if it is not already root.
# Call it as: require_root "$@"
require_root() {
  if ((EUID != 0)); then
    log "re-running under sudo"
    exec sudo -- bash "$0" "$@"
  fi
}

# --- station.yml ------------------------------------------------------------

# The installed copy (written by 05-config, root-only) wins. Before 05-config
# has run, fall back to the copy you are editing in the clone.
station_file() {
  local f
  for f in "$ADSB_ETC/station.yml" "$ADSB_REPO/config/station.yml"; do
    if [[ -r $f ]]; then echo "$f"; return 0; fi
  done
  return 1
}

# station_get <dotted.key>: print the value ("" for null). Exits 3 if the key
# is absent, so a missing key and a null one can be told apart.
station_get() {
  local f
  f=$(station_file) || die "no station.yml: copy a config/station.*.example.yml to config/station.yml"
  python3 - "$f" "$1" <<'PY'
import sys, yaml
with open(sys.argv[1]) as fh:
    node = yaml.safe_load(fh) or {}
for key in sys.argv[2].split("."):
    if not isinstance(node, dict) or key not in node:
        sys.exit(3)
    node = node[key]
if node is None:
    print("")
elif isinstance(node, bool):
    print("true" if node else "false")
else:
    print(node)
PY
}

# station_has <dotted.key>: true if the key is present, even when null.
station_has() {
  local rc=0
  station_get "$1" >/dev/null || rc=$?
  case $rc in
    0) return 0 ;;
    3) return 1 ;;
    *) die "could not read $1 from station.yml" ;;
  esac
}

# require_role <portable|stationary>: the role comes from the config the rig
# carries. There is no --role flag anywhere (PLAN §9b). On a mismatch it dies,
# unless --skip-other-role was given: then it says so and exits
# ADSB_RC_OTHER_ROLE. A step calls it before any other command after
# parse_args and require_root, so a skip never half-runs; CI checks that order.
require_role() {
  local want=$1 got rc=0
  got=$(station_get station.role) || rc=$?
  case $rc in
    0) ;;
    3) die "station.yml has no station.role" ;;
    # station_get's own message, if any, is above: no station.yml, a python3 or
    # python3-yaml missing (a traceback), or a file that does not parse.
    *) die "could not read station.role from station.yml (exit $rc): see above; check python3 and python3-yaml are installed and the file parses" ;;
  esac
  [[ $got == "$want" ]] && return 0
  if ((SKIP_OTHER_ROLE)); then
    log "skipped: this step is for the $want rig; station.yml says ${got:-null}"
    exit "$ADSB_RC_OTHER_ROLE"
  fi
  die "this step is for the $want rig; station.yml says station.role: ${got:-null}"
}

# require_absent <dotted.key>: refuse the other role's blocks (PLAN §9b).
require_absent() {
  if station_has "$1"; then
    die "station.yml sets '$1', which this rig's role must not have; see the template for your role"
  fi
}

# --- The foundation denylist (PLAN §9h) --------------------------------------
#
# ⛔ Steps never touch what keeps the rig reachable. Those live in
#    setup/foundation/, run by hand, or by update.sh --bootstrap on a first
#    build (never by the timer). CI reads these arrays to grep setup/steps/,
#    setup/update.sh, setup/bootstrap.sh, setup/foundation/, setup/files/,
#    bin/ and tools/ (only setup/foundation/rtc-overlay.sh may name
#    /boot/firmware), so this is the one place the list is written down.

# Written as in the PLAN §9h table; a trailing * is a glob.
ADSB_DENY_PATHS=(
  /boot/firmware
  '/etc/network*'
  /etc/NetworkManager
  /etc/systemd/network
  /etc/ssh
  '/etc/apt/sources.list*'
  /etc/fstab
)
# ssh.service is also reachable as sshd.service on Debian, so both names are listed.
ADSB_DENY_UNITS=(tailscaled ssh sshd NetworkManager)

# guard_path <path>: die if the path is a denylisted one, or under one.
guard_path() {
  local p deny
  p=$(realpath -m -- "$1")
  for deny in "${ADSB_DENY_PATHS[@]}"; do
    # shellcheck disable=SC2053  # $deny is a glob on purpose
    if [[ $p == $deny || $p == $deny/* ]]; then
      die "refusing to write $p: it is foundation (setup/foundation/), not a step's"
    fi
  done
  return 0
}

# guard_unit <unit>: die if the unit is denylisted, as a service or a socket:
# ssh.socket starts sshd on demand (Debian's socket activation), so it is the
# same foundation under another suffix.
guard_unit() {
  local u=${1%.service} deny
  u=${u%.socket}
  for deny in "${ADSB_DENY_UNITS[@]}"; do
    [[ $u == "$deny" ]] && die "refusing to touch $1: it is foundation (setup/foundation/), not a step's"
  done
  return 0
}

# trusted_dir <dir>: die, naming the directory, its owner and its mode, unless <dir> and every
# directory above it up to / are owned by root and writable by neither group nor other. Only then
# can no account but root create, replace or rename a file staged there before root installs it
# (ruled 2026-11-30 22:10). Walked twice: along the path as given, each component through any
# symlink (so the directory holding a symlink is checked too), and along the resolved path, which
# is where the file lands. A sticky world-writable directory (/tmp) fails it too.
trusted_dir() {
  local p st
  [[ $1 == /* ]] || die "trusted_dir needs an absolute path, not $1"
  for p in "$1" "$(realpath -e -- "$1")"; do
    [[ $p == /* ]] || die "refusing to stage a file in $1: it does not resolve to a directory"
    while :; do
      st=$(stat -L -c '%u %U:%G %a' -- "$p") || die "could not read the owner and mode of $p"
      if [[ ${st%% *} != 0 ]] || ((8#${st##* } & 8#022)); then
        st=${st#* }
        die "refusing to stage a file under $p (${st% *}, mode ${st##* }): every directory up to / must be root's and writable by neither group nor other, or another account could swap the file before it is installed"
      fi
      [[ $p == / ]] && break
      p=$(dirname -- "$p")
    done
  done
}

# stage_beside <dst>: create the temporary file a step installs <dst> through, and set STAGED to
# its path. It is made in <dst>'s own directory, so the rename onto <dst> stays on one filesystem
# and is atomic; that directory is created (0755) if missing, then must pass trusted_dir. The name
# is mktemp's, unpredictable and created exclusively (O_EXCL, mode 0600): .<name>.adsb-new.<10
# random>~. It holds a '.' and ends in '~', which sudo's #includedir, run-parts --lsbsysinit and
# chrony's conf.d skip, and no unit, tmpfiles.d or drop-in reader takes (it lacks their suffix).
# Ones left by a killed run are removed first, under the install_if_changed copies' fixed names
# too: .<name>.adsb-new~, used until 2026-11-30 (retired by 9ba6129), and .<name>.adsb-new, before
# 2026-10-15. Steps 06, 50 and 55 and rtc-overlay.sh had fixed names of their own until 2026-12-17
# (retired by 9cf0f6a); each removes its own, except step 06's, which is .<name>.adsb-new.
STAGED=''
stage_beside() {
  local dir=${1%/*} base=${1##*/}
  [[ $1 == /* && -n $base ]] || die "stage_beside needs an absolute file path, not $1"
  dir=${dir:-/}
  if [[ ! -d $dir ]]; then
    run install -d -m 0755 -- "$dir" || die "could not create $dir; $1 was not changed"
  fi
  trusted_dir "$dir"
  rm -f -- "$dir/.$base.adsb-new~" "$dir/.$base.adsb-new" "$dir/.$base.adsb-new."??????????"~"
  # shellcheck disable=SC2034  # read by the steps that source this file
  STAGED=$(mktemp --suffix='~' -- "$dir/.$base.adsb-new.XXXXXXXXXX") \
    || die "could not create a temporary file in $dir; $1 was not changed"
}

# unit <verb> <unit>: systemctl, behind the denylist.
unit() {
  guard_unit "$2"
  run systemctl "$1" "$2"
}

# --- a unit's own directory, after the move off DynamicUser= -------------------------------------
# Steps 45 and 75 moved their units from DynamicUser=yes to a locked account. A DynamicUser= unit
# keeps its StateDirectory= or CacheDirectory= <dir> at private_of <dir> and leaves <dir> a symlink
# to it. On 2026-11-30 the Pi's systemd 257 left such a directory nobody:nogroup 700 after the move
# and did not hand it to the new account (step 75's header), so these helpers do the move and the
# hand-over themselves rather than leave either to systemd.

# private_of <dir>: where a DynamicUser= unit kept <dir>: /var/lib/private/<name> for
# /var/lib/<name>, and so on.
private_of() {
  echo "${1%/*}/private/${1##*/}"
}

# dynamic_link <dir>: <dir> is a symlink. Returns when it is a DynamicUser= run's: it resolves to
# exactly private_of <dir> (its parent resolved), a real directory. Any other symlink, a dangling
# one included, dies naming the path and what to do by hand.
dynamic_link() {
  local d=$1 to real parent
  to=$(readlink -- "$d") || to='?'
  parent=$(readlink -e -- "${d%/*}") || die "could not resolve ${d%/*}"
  real=$(readlink -e -- "$d") \
    || die "$d is a symlink to '$to', which does not exist, so there is nothing to move into place. Remove it by hand (rm $d), then run this step again: the unit makes a fresh directory"
  [[ $real == "$parent/private/${d##*/}" && -d $real && ! -L $real ]] \
    || die "$d is a symlink to '$to', not to the directory $(private_of "$d") a DynamicUser= run leaves. Look at what it points to, then by hand either move what is worth keeping into place (rm $d; mv -T <that directory> $d) or remove the link (rm $d), and run this step again"
}

# migration_cut_short <dir>: <dir> is absent and private_of <dir> is a real directory, which is how
# a repair_account_dir killed between its rm of the symlink and its move leaves them (a power cut):
# the only copy of the unit's data is then in private_of <dir>.
migration_cut_short() {
  local priv
  priv=$(private_of "$1")
  [[ ! -e $1 && ! -L $1 && -d $priv && ! -L $priv ]]
}

# refuse_unmigrated <dir> <user>: for a step's verify, which moves nothing: dies when <dir> is still
# a DynamicUser= run's symlink (any other symlink dies in dynamic_link) or its migration was cut
# short. Called before anything that starts a unit with <dir> as its StateDirectory= or
# CacheDirectory=: systemd would make an empty <dir>, and the migration could then not be resumed.
refuse_unmigrated() {
  local d=$1 user=$2
  if [[ -L $d ]]; then
    dynamic_link "$d"
    die "$d is still the symlink to $(private_of "$d") a DynamicUser= run left; run this step without --verify, which moves it into place and hands it to $user"
  fi
  ! migration_cut_short "$d" \
    || die "$d is absent and its data is in $(private_of "$d"): a move into place was cut short. Do not remove $(private_of "$d"); run this step without --verify, which finishes the move and hands it to $user"
}

# warn_private_left <dir>: for a step's verify, with <dir> in place: warns when private_of <dir>
# exists too. That is a leftover, or the older data of a migration cut short before a run made
# <dir> afresh; which one only its contents say, so nothing here merges or removes it.
warn_private_left() {
  local d=$1 priv
  priv=$(private_of "$d")
  [[ -e $priv || -L $priv ]] || return 0
  warn "$priv exists beside $d, and the unit uses only $d. It is either a leftover of an earlier DynamicUser= run or the unit's earlier data, from a move into $d that was cut short. Look at what it holds and compare it with $d (sudo ls -laR $priv $d) before you remove or keep anything; this step touches neither"
}

# RESTART_TIMER: the timer stop_for_repair stopped that was active before, else ''. The step clears
# it once its install has started the timer again (or left it stopped on purpose); a step that dies
# before that leaves it set, for restart_stopped_timer.
RESTART_TIMER=''

# restart_stopped_timer: for the EXIT trap of a step that calls repair_account_dir. Starts
# RESTART_TIMER, if set, so a step that dies between the stop and its install's own start does not
# leave the timer stopped until the next run that succeeds. Always returns 0, so the step's exit
# status stands.
#
# It starts the timer whichever unit is installed. A step that died after the repair and before its
# new unit was installed leaves the old one, which on a rig that ran DynamicUser=yes meets a
# directory already handed to the account, 0700. ⚠️ What systemd 257 does with that pair is
# unchecked: the old unit may run, or fail to start on every tick. The timer is started all the
# same: a failing run is no worse than none, since both units write only their own files and the
# uploader deletes nothing it has not checked in the store, while its failures are in the journal
# and a stopped timer says nothing. Any state it leaves the directory in is one the next run's
# repair_account_dir judges again. Undoing the repair instead would be more changes, by a step that
# is already failing.
restart_stopped_timer() {
  local t=$RESTART_TIMER
  [[ -n $t ]] || return 0
  RESTART_TIMER=''
  if (unit start "$t"); then
    warn "this step stopped $t for a repair and did not finish: $t is started again"
  else
    warn "this step stopped $t for a repair and did not finish, and $t could not be started again: systemctl start $t"
  fi
  return 0
}

# stop_for_repair <timer> <service>: before a repair touches the service's directory, stop the
# timer, so it starts no run meanwhile, then the service, and wait until the service is inactive
# (or failed). An active timer is noted in RESTART_TIMER first; the step's install starts it again
# after, or its EXIT trap does (restart_stopped_timer). A unit not loaded (a first install) is
# skipped; with no service named (the tests), nothing is stopped.
stop_for_repair() {
  local timer=$1 service=$2 u s i
  [[ -n $service ]] || return 0
  s=$(systemctl show -p ActiveState --value -- "$timer" 2>/dev/null) || s=''
  [[ $s != active ]] || RESTART_TIMER=$timer
  for u in "$timer" "$service"; do
    [[ $(systemctl show -p LoadState --value -- "$u" 2>/dev/null) == loaded ]] || continue
    unit stop "$u" || die "could not stop $u, so its directory was not touched; look at systemctl status $u, then run this step again"
  done
  for ((i = 0; i < 120; i++)); do
    s=$(systemctl show -p ActiveState --value -- "$service" 2>/dev/null) || s=''
    [[ $s == inactive || $s == failed ]] && return 0
    sleep 1
  done
  die "$service is still '${s:-unknown}' 120 s after systemctl stop, so its directory was not touched; look at journalctl -u $service, then run this step again"
}

# repair_account_dir <dir> <user> <group> <timer> <service>: put a unit's StateDirectory= or
# CacheDirectory= <dir> right for a unit that runs as <user>, before the unit next starts. When
# there is work, the service and its timer are stopped first (stop_for_repair), and the path is
# looked at again, since a run may have changed it before the stop. Then:
#   - a DynamicUser= run's symlink (dynamic_link; any other symlink dies): the link is removed, the
#     private directory moved into its place, and handed to the account, contents included, 0700.
#     If the move fails, the link is put back, so the unit does not start afresh in an empty
#     directory with the old one out of its sight, and the next run migrates it;
#   - <dir> absent and the private directory there (migration_cut_short): the same migration, from
#     the move on; if the move fails, the link is made again, for the same reason;
#   - a real directory not <user>:<group> 0700, or holding anything not the account's: removed when
#     empty, for the unit to create afresh, else handed to the account, contents included, 0700.
#     An empty one with a private directory beside it is handed over, not removed: with <dir>
#     absent, the next run would take that pair for a migration cut short. The private directory
#     is left as it is (warn_private_left).
# The searches run before the stop, so a file the unit removes meanwhile is no failure
# (-ignore_readdir_race; a directory removed meanwhile still is). Any other error of the ownership search dies.
# chown -R -h -P, after the stop: never through a symlink. Absent with no private directory, the account's already, or not a directory: left
# for the unit to create, or for the step's verify to judge.
repair_account_dir() {
  local d=$1 user=$2 group=$3 timer=$4 service=$5 st='' stray='' work priv link was
  priv=$(private_of "$d")
  if [[ -L $d ]]; then
    dynamic_link "$d"
    work=migrate
  elif [[ -d $d ]]; then
    st=$(stat -c '%U:%G %a' -- "$d") || die "could not read the owner and mode of $d"
    stray=$(find "$d" -ignore_readdir_race -mindepth 1 ! -user "$user" -print -quit 2>&1) \
      || die "could not search $d for files not owned by $user: ${stray:-find failed}"
    if [[ $st == "$user:$group 700" && -z $stray ]]; then
      return 0
    fi
    if [[ -z $(find "$d" -ignore_readdir_race -mindepth 1 -print -quit) && ! -e $priv ]]; then work=remove; else work=handover; fi
  elif migration_cut_short "$d"; then
    work=resume
  else
    return 0
  fi
  stop_for_repair "$timer" "$service"
  if [[ $work == migrate ]]; then
    [[ -L $d ]] || die "$d was a symlink and is not one now that $service is stopped; run this step again"
    dynamic_link "$d"
  elif [[ $work == resume ]]; then
    migration_cut_short "$d" || die "$d was absent, with its data in $priv, and that changed before $service stopped; run this step again"
  else
    [[ ! -L $d ]] || die "$d became a symlink before $service stopped; run this step again"
  fi
  case $work in
    migrate|resume)
      if [[ $work == migrate ]]; then
        link=$(readlink -- "$d") || die "could not read the symlink $d"
        priv=$(readlink -e -- "$d") || die "could not resolve $d"
        was="a DynamicUser= run's symlink to $priv"
        run rm -- "$d" || die "could not remove the symlink $d"
      else
        was="absent, its move from $priv cut short"
        link=private/${d##*/}
      fi
      if ! run mv -T -- "$priv" "$d"; then
        run ln -s -T -- "$link" "$d" \
          || die "could not move $priv to $d, and the symlink $d is gone: with $timer and $service stopped, move it by hand (mv -T $priv $d; remove first any new $d a run has made since), then run this step again"
        die "could not move $priv to $d; the symlink $d is put back, and nothing in $priv was changed. Run this step again"
      fi
      run chown -R -h -P -- "$user:$group" "$d" || die "could not hand $d to $user"
      run chmod 0700 -- "$d" || die "could not set $d to 0700"
      log "$d was $was: moved into place, handed to $user, contents included, 0700"
      ;;
    remove)
      run rmdir -- "$d" || die "could not remove the empty $d ($st)"
      log "$d was $st and empty: removed, for the unit to create it as $user's"
      ;;
    handover)
      run chown -R -h -P -- "$user:$group" "$d" || die "could not hand $d ($st) to $user"
      run chmod 0700 -- "$d" || die "could not set $d to 0700"
      [[ -z $stray ]] || st+=", with $stray not the account's"
      log "$d was $st: handed to $user, contents included, 0700"
      ;;
  esac
}

# bounded_dry_run <seconds> <file> <systemd-run argument>...: run a verify's dry run in a transient
# unit, its output in <file>, and return its exit status. The unit is stopped after <seconds>
# (RuntimeMaxSec=), and systemd-run itself 30 s later, should it still be waiting: a program stuck
# on a dead drive may not die when told to. The output goes to a file, not a pipe, because such a
# program would hold the pipe open and the step would wait on it past both bounds. Sets
# DRY_RUN_STOPPED to 1 when the run failed at or past <seconds>, so a bound may have ended it: the
# exit status alone does not say (systemd-run gave 1 for RuntimeMaxSec= on systemd 259, and
# timeout's own is 124, which a program inside may also return).
DRY_RUN_STOPPED=0
bounded_dry_run() {
  local max=$1 file=$2 t0=$SECONDS rc=0
  shift 2
  DRY_RUN_STOPPED=0
  timeout -k 10 "$((max + 30))" \
    systemd-run --pipe --wait --quiet --collect -p "RuntimeMaxSec=$max" "$@" \
    >"$file" 2>&1 </dev/null || rc=$?
  # shellcheck disable=SC2034  # read by the steps
  if ((rc != 0 && SECONDS - t0 >= max)); then DRY_RUN_STOPPED=1; fi
  return "$rc"
}

# verify_units <what> [option]... <unit file>...: a verify's `systemd-analyze
# verify --recursive-errors=no` (systemd 250 and later; the Pi runs 257), run
# with the arguments as given after that flag and its raw output printed, so the
# run log holds the lines it fails on. The flag makes each step judge only the
# units it names: with it, systemd 257 and 259 print nothing, and exit 0, about a
# unit those units reference (Wants=, After=, a unit= setting), whose own step's
# verify judges it; a fault in a named unit still prints and exits nonzero (seen
# 2026-11-22). Without it, 257 printed a referenced unit's warning at exit 0. It
# dies on a nonzero exit, and on any output at all, stdout or stderr: a warning
# can come with exit 0, and PLAN §9c allows no pass with a warning. <what> names
# the units in the failure message.
verify_units() {
  local what=$1 out rc=0
  shift
  log "systemd-analyze verify --recursive-errors=no $* (raw output follows)"
  out=$(systemd-analyze verify --recursive-errors=no "$@" 2>&1) || rc=$?
  printf '%s\n' "${out:-(no output)}"
  echo "----"
  ((rc == 0)) || die "systemd-analyze verify rejected $what (exit $rc); see above"
  [[ -z $out ]] || die "systemd-analyze verify printed the lines above about $what (exit 0): a warning is not a pass (PLAN §9c); fix them in the step that writes them"
}

# enable_links <unit>: the enablement symlinks for <unit> (with its suffix, such
# as readsb.service), one per line.
enable_links() {
  local l
  for l in /etc/systemd/system/*.wants/"$1"; do
    [[ -L $l ]] && printf '%s -> %s\n' "$l" "$(readlink "$l")"
  done
  return 0
}

# enabled_at_etc <unit file>: the unit that file defines is enabled, and every
# enablement symlink for it points at that file, not at a copy elsewhere
# (readsb-install's points at its /usr/lib copy).
enabled_at_etc() {
  local links
  links=$(enable_links "${1##*/}")
  [[ -n $links ]] || return 1
  ! grep -qv -- "-> $1\$" <<<"$links"
}

# --- source builds at a pin, and their stamps -------------------------------------

# Runtime state lives under here (PLAN §9d), the build stamps among it.
ADSB_STATE_DIR=/var/lib/adsb-receiver
ensure_state_dir() {
  guard_path "$ADSB_STATE_DIR"
  [[ -d $ADSB_STATE_DIR ]] || run install -d -m 0755 -o root -g root "$ADSB_STATE_DIR"
}

# git_at_pin <repo-url> <sha> <dir>: a checkout of exactly <sha>, detached, with
# no stray files. Fetches the one commit, never a branch.
#
# It recovers from an earlier run that was killed or lost power, which would
# otherwise fail every later one, deleting nothing outside <dir>:
#   - a .git that git does not take for a repository (an init cut short) is
#     removed and made again: git can read nothing out of it;
#   - a repository with no origin (cut short after the init) is given one;
#   - files a checkout cut short left in <dir> are overwritten (--force);
#   - git's lock files are removed. ⚠️ That assumes no other git is at work in
#     <dir>, which is this function's own: two steps run by hand at once over the
#     same source would already spoil each other's build;
#   - a repository git accepts but cannot work with (an index or objects a power
#     cut left empty) shows only as a fetch, checkout or clean that fails. After
#     any such failure, the commit is fetched once more into a new repository,
#     which then replaces .git. A second failure ends the step.
# With the network down, that second fetch fails too, and .git stays: 10-decoder
# reads tar1090's HEAD from it, so a rollback to the old pin needs no network.
git_at_pin() {
  local url=$1 sha=$2 dir=$3 fresh=$3/.git-fresh head lock
  guard_path "$dir"
  if [[ -e $fresh ]]; then run rm -rf -- "$fresh"; fi
  # --git-dir, not -C alone, which would go on to look for a repository in the directories above.
  if [[ -d $dir/.git ]] && ! git --git-dir="$dir/.git" rev-parse --git-dir >/dev/null 2>&1; then
    log "$dir/.git is not a whole repository (an earlier run cut short?); making it again"
    run rm -rf -- "$dir/.git"
  fi
  if [[ ! -d $dir/.git ]]; then
    run mkdir -p "$dir"
    run git -C "$dir" init -q
  fi
  while IFS= read -r -d '' lock; do
    log "an earlier git left a lock file behind"
    run rm -f -- "$lock"
  done < <(find "$dir/.git" -name '*.lock' -type f -print0)
  if git -C "$dir" remote get-url origin >/dev/null 2>&1; then
    run git -C "$dir" remote set-url origin "$url"
  else
    run git -C "$dir" remote add origin "$url"
  fi
  if ! { fetch_pin "$dir" "$sha" && checkout_pin "$dir" "$sha"; }; then
    log "git could not bring $dir to $sha (its messages are above); trying once more with a new repository"
    run mkdir -- "$fresh"
    run git -C "$fresh" init -q
    run git -C "$fresh" remote add origin "$url"
    fetch_pin "$fresh" "$sha" \
      || die "could not fetch $sha from $url, with a new repository either; git's messages are above. Is the network up? $dir/.git was left as it was"
    run rm -rf -- "$dir/.git"
    run mv -T -- "$fresh/.git" "$dir/.git"
    run rmdir -- "$fresh"
    checkout_pin "$dir" "$sha" \
      || die "could not check out $sha in $dir, from a new repository either; git's messages are above. Is the disk full or failing?"
  fi
  head=$(git -C "$dir" rev-parse HEAD)
  [[ $head == "$sha" ]] || die "$dir is at $head after the checkout, not the pin $sha"
  log "$dir is at the pin $sha"
}

# fetch_pin and checkout_pin <dir> <sha>: git_at_pin's two halves. They return 1 on a failure, each
# command checked, because set -e is off inside a condition.
fetch_pin() {
  run git -C "$1" fetch -q --depth 1 origin "$2" || return 1
}
checkout_pin() {
  run git -C "$1" checkout -q --force --detach "$2" || return 1
  run git -C "$1" clean -q -fdx || return 1
}

# stamp_field <file> <key>: the rest of the "key value..." line; empty if absent.
stamp_field() {
  awk -v k="$2" '$1 == k { sub(/^[^ ]+ /, ""); print; exit }' "$1" 2>/dev/null || true
}

sha256_of() {
  sha256sum "$1" 2>/dev/null | awk '{ print $1 }'
}

# --- the RTL-SDR sticks -----------------------------------------------------------

# Every USB device, in sysfs (sdr_on_usb, scan_sticks). The tests point it elsewhere.
USB_DEVICES=/sys/bus/usb/devices

# An RTL2832U on USB: Realtek 0bda, product 2838 or 2832. Read from sysfs, so no
# lsusb is needed. Prints the matches, "<device> <vendor>:<product>", one per line.
sdr_on_usb() {
  local d v p
  for d in "$USB_DEVICES"/*; do
    [[ -f $d/idVendor && -f $d/idProduct ]] || continue
    # A device whose IDs cannot be read is skipped, whatever the reason (most
    # likely it has just left the bus), and cat's message is kept off the output. (An
    # empty v or p would fail the vendor test anyway; this makes the skip explicit.)
    v=$(cat "$d/idVendor" 2>/dev/null) || continue
    p=$(cat "$d/idProduct" 2>/dev/null) || continue
    if [[ $v == 0bda && ( $p == 2838 || $p == 2832 ) ]]; then
      printf '%s %s:%s\n' "$(basename "$d")" "$v" "$p"
    fi
  done
}

# printable <text>: a stick's serial made safe to print. Anyone can program an
# EEPROM, so the text is untrusted: anything outside a serial's plain
# characters prints as "?", and an empty serial as "(none)".
printable() {
  local LC_ALL=C
  local s=${1:0:40}
  s=${s//[^A-Za-z0-9._-]/?}
  printf '%s\n' "${s:-(none)}"
}

# scan_sticks: every RTL2832U on USB, from sysfs, opening none. Sets
# STICK_DEVS and STICK_SERIALS, index for index; a stick with no serial string
# has no `serial` file, and gets "".
STICK_DEVS=()
STICK_SERIALS=()
scan_sticks() {
  local d s _
  STICK_DEVS=()
  STICK_SERIALS=()
  while read -r d _; do
    # cat, not $(<file): on bash 5.2 a $(<file) that cannot open its file
    # ends the script under set -e, whatever || follows.
    s=$(cat "$USB_DEVICES/$d/serial" 2>/dev/null) || s=
    STICK_DEVS+=("$d")
    STICK_SERIALS+=("$s")
  done < <(sdr_on_usb)
}

# sticks_text: what scan_sticks found, as one printable line.
sticks_text() {
  local i out=''
  for i in "${!STICK_DEVS[@]}"; do
    out+="${out:+, }${STICK_DEVS[i]} serial $(printable "${STICK_SERIALS[i]}")"
  done
  printf '%s\n' "${out:-(none)}"
}

# count_serial <serial>: how many of the sticks scan_sticks found carry it.
count_serial() {
  local s n=0
  for s in "${STICK_SERIALS[@]}"; do
    if [[ $s == "$1" ]]; then n=$((n + 1)); fi
  done
  printf '%s\n' "$n"
}

# read_dongles adsb|uat: print dongles.adsb or dongles.uat, as written and
# unchecked. Exits 3 when it is null or absent, 4 when it is a list or a mapping.
# read_dongles owner <serial>: print the dongles key, other than adsb, whose
# value is this serial; nothing if none is. It reads whatever keys are there,
# so a radio added to station.yml later is covered.
# ⚠️ BaseLoader, not station_get's safe_load: it keeps a scalar as the text
#    written, where safe_load makes an unquoted 00000001 1 and 00001000 512.
#    So null is known by its spellings, and a quoted "null" is null too.
read_dongles() {
  local f
  f=$(station_file) || die "no station.yml: copy a config/station.*.example.yml to config/station.yml"
  python3 - "$f" "$@" <<'PY'
import sys, yaml
sys.stdout.reconfigure(encoding="utf-8", errors="replace")
with open(sys.argv[1], "rb") as fh:
    node = yaml.load(fh, Loader=yaml.BaseLoader)
dongles = node.get("dongles") if isinstance(node, dict) else None
if not isinstance(dongles, dict):
    dongles = {}
dongles = {k: v for k, v in dongles.items() if v not in ("", "null", "Null", "NULL", "~")}
want = sys.argv[2]
if want in ("adsb", "uat"):
    if want not in dongles:
        sys.exit(3)
    if not isinstance(dongles[want], str):
        sys.exit(4)
    print(dongles[want])
elif want == "owner":
    for key, value in dongles.items():
        if key != "adsb" and value == sys.argv[3]:
            print(key)
            break
else:
    sys.exit("read_dongles: no such reading: " + want)
PY
}

# uat_serial_usable <text>: true if a dongles.uat value fits the fixed pattern
# that lets it into a udev rule (PLAN, "The pin, the build and the config" and
# the rule's own entry): 1 to 32 letters, digits, "-" and "_", starting with a
# letter or digit. No dot, unlike dongles.adsb's pattern (step 10). It judges the
# text only; what an unusable or doubled serial means is the calling step's.
uat_serial_usable() {
  local LC_ALL=C
  [[ $1 =~ ^[A-Za-z0-9][A-Za-z0-9_-]{0,31}$ ]]
}

# uat_serial_clashes <uat> <adsb>: true if a dongles.uat value is the dongles.adsb one, or starts or
# ends with it. readsb matches --device exactly, then as a prefix, then as a suffix (10-decoder), so
# with the 1090 stick out it could open such a 978 stick. Quoted, <adsb> is compared as plain text;
# an empty one clashes with nothing.
uat_serial_clashes() {
  [[ -n $2 && ( $1 == "$2"* || $1 == *"$2" ) ]]
}

# --- which stick is 978's (dongles.uat) ---------------------------------------------
# One decision for the two steps gated by dongles.uat, 12-uat-decoder and 42-uat-writer.

# USB device nodes. The tests point it elsewhere.
USB_NODES=/dev/bus/usb

# choose_uat: set UAT_SERIAL, "" for no 978 with UAT_WHY saying why, and UAT_DEV, the stick's
# sysfs name, "" when it is not in. ⛔ Only a serial that passed uat_serial_usable gets into
# UAT_SERIAL, and nothing else from station.yml reaches a unit, a udev rule or a command here.
# READSB_NODE is the node of the stick with that serial when it is readsb that has it open, else "".
UAT_SERIAL=
UAT_WHY=
UAT_DEV=
# shellcheck disable=SC2034  # read by 12-uat-decoder
READSB_NODE=
choose_uat() {
  local rc=0 v radio n
  UAT_SERIAL=
  UAT_WHY=
  UAT_DEV=
  READSB_NODE=
  scan_sticks
  v=$(read_dongles uat) || rc=$?
  case $rc in
    0) ;;
    3) UAT_WHY="station.yml's dongles.uat is null or absent"; return 0 ;;
    4) UAT_WHY="station.yml's dongles.uat is a list or a mapping, not one serial"
       warn "$UAT_WHY, so there is no 978: correct it to the 978 stick's serial, in quotes"
       return 0 ;;
    *) die "could not read dongles.uat from station.yml (exit $rc): see above" ;;
  esac
  if ! uat_serial_usable "$v"; then
    UAT_WHY="station.yml's dongles.uat is '$(printable "$v")' (unusual characters shown as ?), which is not a usable serial"
    warn "$UAT_WHY, so there is no 978: a usable one is 1 to 32 letters, digits, dashes or underscores, starting with a letter or digit. Correct dongles.uat, or give the stick such a serial with rtl_eeprom -s"
    return 0
  fi
  rc=0
  radio=$(read_dongles adsb) || rc=$?
  case $rc in
    0|3|4) ;;
    *) die "could not read dongles.adsb from station.yml (exit $rc): see above" ;;
  esac
  if [[ $radio == "$v" ]]; then
    UAT_WHY="station.yml gives dongles.uat and dongles.adsb the same serial, $v"
    warn "$UAT_WHY, so there is no 978: the stick stays the 1090 radio's. Give the 978 stick a serial of its own with rtl_eeprom -s and set dongles.uat to it"
    return 0
  fi
  if uat_serial_clashes "$v" "$radio"; then
    UAT_WHY="station.yml's dongles.uat, $v, starts or ends with dongles.adsb, $(printable "$radio")"
    warn "$UAT_WHY, so there is no 978: readsb matches the serial it is given by a stick's start or end too, so it could take the 978 stick when the 1090 one is out. Give the 978 stick a serial that neither starts nor ends with the 1090 one, with rtl_eeprom -s, and set dongles.uat to it"
    return 0
  fi
  n=$(count_serial "$v")
  if ((n > 1)); then
    UAT_WHY="$n sticks on USB have the 978 serial $v"
    warn "$UAT_WHY, so there is no 978: they cannot be told apart ($(sticks_text)). Give each its own serial, with one stick plugged in at a time: rtl_eeprom -d 0 -s <serial>, then replug it"
    return 0
  fi
  UAT_SERIAL=$v
  find_uat_stick
  leave_readsbs_stick
  if [[ -z $UAT_SERIAL ]]; then return 0; fi
  if [[ -n $UAT_DEV ]]; then
    log "the 978 stick, serial $v, is $UAT_DEV"
  else
    warn "THE 978 STICK IS NOT PLUGGED IN: no RTL-SDR on USB has the serial $v (sticks in: $(sticks_text)). 978 is set up and enabled all the same, and nothing is received until the stick is in; dump978-fa retries by itself, at most 2 minutes apart"
  fi
}

# find_uat_stick: look at USB again and set UAT_DEV. apt and the build take minutes, in which a
# stick can be plugged in, pulled, or come back under another number.
find_uat_stick() {
  local i
  UAT_DEV=
  scan_sticks
  for i in "${!STICK_SERIALS[@]}"; do
    if [[ ${STICK_SERIALS[i]} == "$UAT_SERIAL" ]]; then UAT_DEV=${STICK_DEVS[i]}; fi
  done
}

# leave_readsbs_stick: when readsb has the stick UAT_DEV open, there is no 978, whatever
# dongles.adsb says: that stick is the one recording 1090. Its node is kept in READSB_NODE, which
# give_back_nodes leaves as it is.
leave_readsbs_stick() {
  local node pid
  if [[ -z $UAT_DEV ]]; then return 0; fi
  node=$(usb_node "$UAT_DEV") || return 0
  pid=$(systemctl show -p MainPID --value readsb 2>/dev/null) || return 0
  if [[ ! $pid =~ ^[1-9][0-9]*$ || " $(node_holders "$node")" != *" $pid "* ]]; then return 0; fi
  UAT_WHY="station.yml's dongles.uat names the stick readsb has open, serial $UAT_SERIAL"
  # shellcheck disable=SC2034  # read by 12-uat-decoder
  READSB_NODE=$node
  UAT_SERIAL=
  UAT_DEV=
  warn "$UAT_WHY, so there is no 978: that stick stays the 1090 radio's. Correct dongles.uat and dongles.adsb to the serials of the two sticks (sticks in: $(sticks_text))"
}

# usb_node <sysfs name>: the device node of a USB device, /dev/bus/usb/BBB/DDD.
usb_node() {
  local b d
  b=$(cat "$USB_DEVICES/$1/busnum" 2>/dev/null) || b=
  d=$(cat "$USB_DEVICES/$1/devnum" 2>/dev/null) || d=
  [[ $b =~ ^[0-9]+$ && $d =~ ^[0-9]+$ ]] || return 1
  printf '%s/%03d/%03d\n' "$USB_NODES" "$((10#$b))" "$((10#$d))"
}

# node_holders <node>: the PIDs that have it open, sorted, on one line.
node_holders() {
  find /proc/[0-9]*/fd -maxdepth 1 -lname "$1" 2>/dev/null | cut -d/ -f3 | sort -un | tr '\n' ' ' || true
}

# stop_if_running <unit>: stop it unless it is stopped already or not loaded. "activating", the
# wait between restarts, counts as running.
stop_if_running() {
  local s
  s=$(systemctl show -p ActiveState --value "$1" 2>/dev/null) || s=
  case $s in
    ''|inactive|failed) ;;
    *) unit stop "$1" ;;
  esac
}
