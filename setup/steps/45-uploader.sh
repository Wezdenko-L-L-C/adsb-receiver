#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
#
# 45-uploader: install bin/adsb-uploader, its configuration and its timer,
# which every 10 minutes copies the writer's closed files to the archive's
# off-site store, checks each there by size and MD5, and deletes the local copy
# only once it checks. Issue #1; PLAN §9i ("Update 2026-11-22: the uploader, to
# a Google Drive shared drive"); the mirror rule in §9m.
#
# Stationary only, for now: asserts station.role. Both rigs get the uploader
# (ruled 2026-10-10, PLAN §9i); the 🎒 portable's needs the at-home and
# metered-link guards §9i records, which are not built, so its gate stays
# until they are. The portable template's own uploader: block is untouched.
#
#   setup/steps/45-uploader.sh            install, then verify
#   setup/steps/45-uploader.sh --verify   verify only
#
# station.yml's uploader: block (config/station.stationary.example.yml):
#   enabled          true or false. false: the units are installed and the
#                    timer is stopped and disabled; nothing uploads.
#   shared_drive_id  the store's shared drive ID. ⛔ Never in this repo
#                    (PLAN §9m, B): station.yml is gitignored and root-only.
#   root_folder      a folder path in that drive standing for the store's
#                    root, or "" for its top level.
# Rendered into /etc/adsb-receiver/uploader.conf, root:root 0644: neither key
# is a secret, and the unit's account must read it.
#
# The credential: /etc/adsb-receiver/uploader-sa.json, a Google Cloud service
# account's JSON key, put on the rig by hand (BUILD.md §8 step 4b), root:root
# 0600. The step checks it is a service account key and prints its
# client_email, never anything else from it; with enabled: true and no valid
# key, the step fails and says how to add one. The unit hands it to the
# uploader by LoadCredential= (systemd.exec(5)), so the uploader's user never
# opens the root-only file. The verify's dry run takes the key the same way,
# under the same User=. ⚠️ LoadCredential= with User= has not yet been seen to
# work on a rig (systemd 257).
#
# The system account adsb-uploader, and its group of the same name: a system
# UID, home /nonexistent, shell /usr/sbin/nologin, password locked, a member of
# no other group. Made by useradd if absent; one that is right in all but its
# lock is locked (usermod -L); a name that exists with any other property fails
# the step, never adopted. Step 75's account rules, word for word. The unit
# ran as DynamicUser=yes before #51 I6; the move was ordered in
# docs/RULINGS.md's entry headed "2026-11-30 after the 22:13 stamp", for the
# class of fault step 75's header records: on a stationary rig the system bus
# refused the health sender's unlisted dynamic user. The uploader makes no bus
# call today.
#
# The unit, adsb-uploader.service, a oneshot:
#   - User= and Group= adsb-uploader, with RemoveIPC=yes and
#     RestrictSUIDSGID=yes (which DynamicUser=yes implied), and
#     SupplementaryGroups=adsb-operator, granted per run (the account is not in
#     it in /etc/group): the group that owns the archive's files (0660) and
#     directories (2770), so it can read the closed files and delete them, and
#     nothing of the writer's. NoNewPrivileges=yes, so the group's sudoers rule
#     (step 05) can never be used by it, as for the writer.
#   - ProtectSystem=strict; the one path it writes is the archive's beast/
#     (ReadWritePaths=, "-" so a missing drive does not fail the namespace:
#     the uploader then finds no mount point and exits 0). StateDirectory= for
#     its state.json and failures.json, CacheDirectory= for rclone's cache and
#     its file list, each mode 0700: under DynamicUser= their 0700 parent,
#     /var/lib/private or /var/cache/private, was what kept others out.
#   - The move off DynamicUser= on a rig that ran it: its directories are
#     symlinks into those private/ parents. On 2026-11-30 the Pi's systemd 257
#     did not hand such a directory to the new account (step 75's header), so
#     the install does not leave it to systemd: lib.sh's repair_account_dir,
#     also step 75's, removes a symlink that resolves to exactly the private/
#     directory, moves that directory into place and hands it to the account,
#     contents included, 0700; a dangling symlink, or one to anything else,
#     fails the step, naming the path and what to do by hand. A move cut short
#     after the symlink went (a power cut) is finished by the next install. A real directory
#     the account does not own, or holding a file it does not own, is put
#     right too: removed when empty, else handed to the account, contents
#     included. When there is such work, the install first stops the timer and
#     the service and waits for it to be inactive: a stopped run deletes no
#     local file before that file checks in the store, and writes state.json by
#     tmp + rename, so the next run sends what is left (the uploader's header,
#     A RUN). The install starts the timer again; if the step dies before it
#     does, the step's EXIT trap starts it. The verify accepts each directory absent (not run yet) or the
#     account's, 0700, everything in it the account's; a symlink fails it.
#   - After= and Wants= network-online.target, and After= the archive's mount.
#   - Nice=10 and IOSchedulingClass=idle: recording comes first.
#   - TimeoutStartSec=3h: a backlog after an outage is sent across runs
#     (MAX_FILES per run in the uploader), each bounded. The uploader's own
#     COPY_TIMEOUT_S (2 h) is kept shorter, so the check and the deletes
#     still run inside this bound after a long copy.
# The timer: 10 minutes after boot, then 10 minutes after each run started,
# monotonic, as the burst timer is (20-portable-clock's header): the writer
# closes a file every 10 minutes.
#
# ⛔ The verify never judges the network or the store (PLAN §9c): the
#    uploader's --check is readiness, and its exit 2 passes the install tier;
#    the last run's result is printed, not judged, since a dropped Wi-Fi link is
#    not a broken install.
#
# What has run on hardware is recorded in PLAN §9i, not here (PLAN §9c: no
# script carries a "tested on" header).

set -euo pipefail
# shellcheck source=setup/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/../lib.sh"

parse_args "$@"
require_root "$@"
require_role stationary

for t in python3 systemctl systemd-analyze systemd-escape systemd-run timeout cmp getent stat useradd usermod id passwd find readlink; do
  command -v "$t" >/dev/null || die "$t is not installed"
done

GROUP_NAME=adsb-operator
getent group "$GROUP_NAME" >/dev/null || die "no group $GROUP_NAME: run setup/steps/05-config.sh first"

PKGS=(rclone)
SRC=$ADSB_REPO/bin/adsb-uploader
UPLOADER=/usr/local/bin/adsb-uploader
CONF=$ADSB_ETC/uploader.conf
CRED=$ADSB_ETC/uploader-sa.json
UNIT_DIR=/etc/systemd/system
SERVICE=adsb-uploader.service
TIMER=adsb-uploader.timer
MP=/var/lib/adsb-receiver/archive
MOUNT_UNIT=$(systemd-escape --path --suffix=mount "$MP")
UPLOAD_USER=adsb-uploader
# The account's own group, named after it. The directories' owner checks and their chown use
# this; the tests set it to their user's primary group.
UPLOAD_GROUP=$UPLOAD_USER
# The unit's StateDirectory= and CacheDirectory=, each with the private/ parent
# a DynamicUser= run kept it in.
STATE_DIR=/var/lib/adsb-uploader
CACHE_DIR=/var/cache/adsb-uploader
# The verify's dry run, in seconds: --check's own bound inside it (dry_run_script), and the whole
# run's (lib.sh's bounded_dry_run), longer so that --check's is reached first.
CHECK_MAX_S=120
DRY_RUN_MAX_S=180

WORK=$(mktemp -d)
# The timer first: a step that dies after its repair stopped the timer starts it again (lib.sh's
# restart_stopped_timer), unless station.yml has the uploader disabled.
trap '[[ ${ENABLED:-} == true ]] || RESTART_TIMER=""; restart_stopped_timer; rm -rf "$WORK"' EXIT

# install_if_changed <src> <dst> <mode> <owner:group>: render, diff, install (PLAN §9f), by a
# temporary file in the destination's directory and a rename (lib.sh's stage_beside, which says
# why). Sets CHANGED to 0 or 1.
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
  run mv -f "$tmp" "$dst" || { rm -f -- "$tmp"; die "could not rename $tmp to $dst; $dst was not changed"; }
  CHANGED=1
  log "$dst changed; installed by rename"
}

pkg_installed() {
  local s
  s=$(dpkg-query -W -f='${Status}' "$1" 2>/dev/null) || return 1
  [[ $s == "install ok installed" ]]
}

apt_ensure() {
  local p missing=()
  for p in "$@"; do
    pkg_installed "$p" || missing+=("$p")
  done
  if ((${#missing[@]} == 0)); then
    log "already installed: $*"
    return 0
  fi
  run apt-get update
  run env DEBIAN_FRONTEND=noninteractive apt-get install -y "${missing[@]}"
}

# read_block: the uploader: block, validated by the uploader's own rules (its
# read_conf and check_root). Sets ENABLED (true/false) and renders
# $WORK/uploader.conf when enabled. With enabled: false the other keys may be
# null, and no conf is rendered.
ENABLED=false
read_block() {
  local f out
  f=$(station_file) || die "no station.yml: run setup/steps/05-config.sh"
  out=$(python3 - "$f" "$SRC" "$WORK/uploader.conf" <<'PY'
import importlib.machinery, importlib.util, sys, yaml
yml, src, conf = sys.argv[1:4]
loader = importlib.machinery.SourceFileLoader("adsb_uploader", src)
spec = importlib.util.spec_from_loader("adsb_uploader", loader)
U = importlib.util.module_from_spec(spec)
sys.dont_write_bytecode = True
loader.exec_module(U)
with open(yml) as fh:
    doc = yaml.safe_load(fh)
b = doc.get("uploader") if isinstance(doc, dict) else None
if not isinstance(b, dict):
    sys.exit("station.yml has no uploader: block: add it from config/station.stationary.example.yml")
en = b.get("enabled")
if not isinstance(en, bool):
    sys.exit(f"uploader.enabled must be true or false, not {en!r}")
if not en:
    print("false")
    sys.exit(0)
did, root = b.get("shared_drive_id"), b.get("root_folder")
root = "" if root is None else root
if not isinstance(did, str) or not U.DRIVE_ID_RE.fullmatch(did):
    sys.exit("uploader.shared_drive_id is missing or not a shared drive's ID (the last part of its URL)")
if not isinstance(root, str):
    sys.exit("uploader.root_folder must be text, or \"\" for the drive's top level")
try:
    U.check_root(root)
except U.ConfError as e:
    sys.exit(f"uploader.root_folder: {e}")
with open(conf, "w") as fh:
    fh.write("# Rendered by setup/steps/45-uploader.sh from station.yml's uploader: block.\n"
             "# Do not edit; edit station.yml and re-run the step. Read by adsb-uploader.\n"
             f"drive_id={did}\nroot={root}\n")
print("true")
PY
  ) || die "station.yml's uploader: block is not valid (above); fix it, then run this step again"
  ENABLED=$out
}

# check_cred: the key exists, is root:root 0600, and is a service account key.
# Prints its client_email only.
check_cred() {
  local email
  if [[ ! -f $CRED || -L $CRED ]]; then
    cat >&2 <<EOF
    uploader.enabled is true, and there is no service account key at $CRED.
    Put the key there by hand (BUILD.md §8 step 4b), then run this step again:
      sudo install -m 0600 -o root -g root <the downloaded key>.json $CRED
      shred -u <the downloaded key>.json
EOF
    die "no service account key at $CRED"
  fi
  [[ $(stat -c '%U:%G %a' "$CRED") == "root:root 600" ]] \
    || die "$CRED is $(stat -c '%U:%G %a' "$CRED"), not root:root 600: sudo chown root:root $CRED; sudo chmod 0600 $CRED"
  email=$(python3 - "$SRC" "$CRED" <<'PY'
import importlib.machinery, importlib.util, sys
loader = importlib.machinery.SourceFileLoader("adsb_uploader", sys.argv[1])
spec = importlib.util.spec_from_loader("adsb_uploader", loader)
U = importlib.util.module_from_spec(spec)
sys.dont_write_bytecode = True
loader.exec_module(U)
try:
    print(U.check_credential(sys.argv[2]))
except U.ConfError as e:
    sys.exit(str(e))
PY
  ) || die "$CRED is not a usable service account key (above)"
  log "$CRED: a service account key for $email (add that address to the store's shared drive as a Contributor)"
}

# sys_uid_max: 05-config's, word for word, so the steps judge a system UID alike. Debian's
# login.defs leaves SYS_UID_MAX commented out, and 999 is its documented default.
sys_uid_max() {
  local m
  m=$(awk '$1 == "SYS_UID_MAX" { print $2 }' /etc/login.defs 2>/dev/null | tail -n1) || true
  echo "${m:-999}"
}

# password_locked: passwd -S reports the account's password as locked (L).
password_locked() {
  [[ $(passwd -S "$UPLOAD_USER" 2>/dev/null | awk '{ print $2 }') == L ]]
}

# account_problem: step 75's, for adsb-uploader. Prints what is wrong with the account, or nothing
# when it is the one this step makes: a system UID (1 to sys_uid_max) whose primary group is its
# own group of the same name, home /nonexistent, shell /usr/sbin/nologin, a member of no other
# group (the unit's SupplementaryGroups= grants adsb-operator per run), password locked. The lock
# is checked last, so a problem printed after "not locked" is the only one.
account_problem() {
  local pw uid gid home shell ggid groups st max
  pw=$(getent passwd "$UPLOAD_USER") || { echo "there is no user $UPLOAD_USER"; return 0; }
  IFS=: read -r _ _ uid gid _ home shell <<<"$pw"
  max=$(sys_uid_max)
  if ! [[ $uid =~ ^[0-9]+$ && $max =~ ^[0-9]+$ ]] || ! ((uid > 0 && uid <= max)); then
    echo "$UPLOAD_USER has UID $uid, not a system UID (1-$max)"; return 0
  fi
  ggid=$(getent group "$UPLOAD_USER" | cut -d: -f3) || ggid=''
  [[ -n $ggid && $gid == "$ggid" ]] \
    || { echo "$UPLOAD_USER's primary group is GID $gid, not its own group $UPLOAD_USER"; return 0; }
  [[ $home == /nonexistent ]] || { echo "$UPLOAD_USER's home is $home, not /nonexistent"; return 0; }
  [[ $shell == /usr/sbin/nologin ]] || { echo "$UPLOAD_USER's shell is $shell, not /usr/sbin/nologin"; return 0; }
  groups=$(id -Gn "$UPLOAD_USER" 2>/dev/null) || groups=''
  [[ $groups == "$UPLOAD_USER" ]] \
    || { echo "$UPLOAD_USER is in the groups '$groups', not its own group alone"; return 0; }
  if ! password_locked; then
    st=$(passwd -S "$UPLOAD_USER" 2>/dev/null | awk '{ print $2 }') || st=''
    echo "$UPLOAD_USER's password is not locked (passwd -S: '${st:-nothing}')"; return 0
  fi
}

# ensure_account: step 75's, for adsb-uploader. Made if absent; an existing one whose only fault
# is an unlocked password is locked and kept; a name that exists with any other property is never
# adopted: the step fails.
ensure_account() {
  local problem
  if getent passwd "$UPLOAD_USER" >/dev/null; then
    log "user $UPLOAD_USER exists"
  else
    getent group "$UPLOAD_USER" >/dev/null \
      && die "a group $UPLOAD_USER exists with no user of that name, so this step did not make it. Check what it owns (find / -xdev -group $UPLOAD_USER), then remove it by hand (groupdel $UPLOAD_USER) and run this step again"
    run useradd --system --user-group --no-create-home --home-dir /nonexistent \
      --shell /usr/sbin/nologin "$UPLOAD_USER"
  fi
  # useradd leaves a system account's password '!' (locked). Lock it if it is not, made here or
  # found, but only when every other property is already this step's (account_problem checks the
  # lock last): an account wrong in any other way is not touched.
  problem=$(account_problem)
  if [[ $problem == "$UPLOAD_USER's password is not locked"* ]]; then
    run usermod -L "$UPLOAD_USER"
    password_locked || die "usermod -L did not lock $UPLOAD_USER's password"
    log "$UPLOAD_USER's password locked"
  fi
  problem=$(account_problem)
  [[ -z $problem ]] \
    || die "$problem, so it is not the account this step makes and was not adopted. Check what it owns (find / -xdev -user $UPLOAD_USER), then remove it by hand (userdel $UPLOAD_USER) and run this step again"
}

# repair_dir <dir>: lib.sh's repair_account_dir, for each of the unit's two directories (the
# header). Verify's check 3 still judges the result.
repair_dir() {
  repair_account_dir "$1" "$UPLOAD_USER" "$UPLOAD_GROUP" "$TIMER" "$SERVICE"
}

# verify_dir <dir>: one of the unit's two directories is absent or the account's, 0700, everything
# in it the account's, and dies on any other state, a symlink and a migration cut short
# (refuse_unmigrated) included. A --verify run repairs nothing.
verify_dir() {
  local d=$1 st stray
  refuse_unmigrated "$d" "$UPLOAD_USER"
  if [[ ! -e $d ]]; then
    log "$d does not exist yet: the uploader's first run makes it"
    return 0
  fi
  [[ -d $d ]] || die "$d is not a directory; remove it by hand, then run this step again"
  st=$(stat -c '%U:%G %a' "$d") || die "could not read the owner and mode of $d"
  [[ $st == "$UPLOAD_USER:$UPLOAD_GROUP 700" ]] \
    || die "$d is $st, not $UPLOAD_USER:$UPLOAD_GROUP 700; run this step without --verify"
  # -ignore_readdir_race: the uploader may be running, and removes files of its own.
  stray=$(find "$d" -ignore_readdir_race ! -user "$UPLOAD_USER" -print -quit 2>&1) \
    || die "could not search $d for files not owned by $UPLOAD_USER: ${stray:-find failed}"
  [[ -z $stray ]] \
    || die "$stray is not owned by $UPLOAD_USER, so the uploader may not read or replace it; run this step without --verify"
  warn_private_left "$d"
  log "$d is $UPLOAD_USER:$UPLOAD_GROUP 0700, and everything in it is $UPLOAD_USER's"
}

# sandbox_props: the unit's identity and sandbox, one property per line, from this one place:
# render_service writes them into adsb-uploader.service, and verify passes each to systemd-run as
# -p, so the two cannot drift apart in these properties (step 75's, for the uploader). The rest of
# the unit (Nice=, IOSchedulingClass=, TimeoutStartSec=, its ordering) is render_service's alone.
sandbox_props() {
  cat <<EOF
User=$UPLOAD_USER
Group=$UPLOAD_USER
SupplementaryGroups=$GROUP_NAME
RemoveIPC=yes
RestrictSUIDSGID=yes
LoadCredential=sa.json:$CRED
StateDirectory=${STATE_DIR##*/}
StateDirectoryMode=0700
CacheDirectory=${CACHE_DIR##*/}
CacheDirectoryMode=0700
UMask=0007
NoNewPrivileges=yes
CapabilityBoundingSet=
ProtectSystem=strict
ReadWritePaths=-$MP/beast
ProtectHome=yes
PrivateTmp=yes
PrivateDevices=yes
ProtectKernelTunables=yes
ProtectKernelModules=yes
ProtectControlGroups=yes
RestrictAddressFamilies=AF_UNIX AF_INET AF_INET6
EOF
}

# dry_run_script: what verify's dry run runs under sandbox_props, as /bin/sh -c with $1 the
# uploader, $2 the archive's beast/ and $3 the seconds --check may take. It prints the identity and groups the run got, makes and
# removes a probe file in each of the unit's two directories (STATE_DIRECTORY and
# CACHE_DIRECTORY, which systemd sets), checks beast/ is writable when it exists (the archive
# group and ReadWritePaths=), then runs the uploader's --check, which uploads and deletes
# nothing (the uploader's header) and takes the key from $CREDENTIALS_DIRECTORY, as the unit's
# runs do. Exit 3 is a failed probe; any other exit is --check's (0, 1 or 2), or timeout's 124,
# and its last line, "check: exit N", shows that --check ended or ran out of its own time.
dry_run_script() {
  cat <<'SH'
printf 'identity: uid=%s(%s)\n' "$(id -u)" "$(id -un)"
printf 'groups: %s\n' "$(id -Gn)"
for d in "${STATE_DIRECTORY:-}" "${CACHE_DIRECTORY:-}"; do
  [ -n "$d" ] || { echo 'NOT SET: STATE_DIRECTORY or CACHE_DIRECTORY'; exit 3; }
  p="$d/.verify-probe.$$"
  if (umask 077; : >"$p") 2>/dev/null && rm -f -- "$p"; then
    echo "writable: $d"
  else
    echo "UNWRITABLE: $d"; exit 3
  fi
done
if [ -d "$2" ]; then
  if [ -r "$2" ] && [ -w "$2" ] && [ -x "$2" ]; then
    echo "writable: $2"
  else
    echo "UNWRITABLE: $2"; exit 3
  fi
else
  echo "absent: $2 (no archive drive mounted, or nothing recorded yet)"
fi
rc=0
timeout "$3" "$1" --check || rc=$?
echo "check: exit $rc"
exit "$rc"
SH
}

render_service() {
  cat >"$WORK/service" <<EOF
# Rendered by setup/steps/45-uploader.sh. Do not edit; re-run the step.
# Copies the writer's closed files to the store, checks each by size and MD5,
# and deletes the local copy only once it checks. Why each setting, in the
# step's header. PLAN §9i.
[Unit]
Description=adsb-receiver uploader: closed archive files to the store, checked, then removed
Wants=network-online.target
After=network-online.target $MOUNT_UNIT

[Service]
Type=oneshot
ExecStart=$UPLOADER
$(sandbox_props)
Nice=10
IOSchedulingClass=idle
TimeoutStartSec=3h
EOF
}

render_timer() {
  cat >"$WORK/timer" <<'EOF'
# Rendered by setup/steps/45-uploader.sh. Do not edit; re-run the step.
# 10 min after boot, then 10 min after each run started: monotonic time, so a
# step in the wall clock does not move it. The writer closes a file every 10
# minutes.
[Unit]
Description=adsb-receiver uploader timer, every 10 minutes

[Timer]
OnBootSec=10min
OnUnitActiveSec=10min

[Install]
WantedBy=timers.target
EOF
}

need_reload() {
  local u
  for u in "$SERVICE" "$TIMER"; do
    [[ $(systemctl show -p NeedDaemonReload --value "$u" 2>/dev/null) == yes ]] && return 0
  done
  return 1
}

install_step() {
  [[ -f $SRC ]] || die "$SRC is missing from this checkout"
  read_block
  # Everything that can refuse comes before the program's install: the key, the account, the
  # package (the network and apt can fail it), then the directories. Their repair may stop the
  # timer and the service, so it comes last of these. Only then the program and the conf, so a
  # refusal never leaves a new program under the old unit.
  [[ $ENABLED != true ]] || check_cred
  ensure_account
  apt_ensure "${PKGS[@]}"
  repair_dir "$STATE_DIR"
  repair_dir "$CACHE_DIR"
  install_if_changed "$SRC" "$UPLOADER" 0755 root:root
  if [[ $ENABLED == true ]]; then
    install_if_changed "$WORK/uploader.conf" "$CONF" 0644 root:root
  fi
  local svc_changed timer_changed
  render_service
  render_timer
  install_if_changed "$WORK/service" "$UNIT_DIR/$SERVICE" 0644 root:root
  svc_changed=$CHANGED
  install_if_changed "$WORK/timer" "$UNIT_DIR/$TIMER" 0644 root:root
  timer_changed=$CHANGED
  if ((svc_changed || timer_changed)) || need_reload; then
    run systemctl daemon-reload
  fi
  if [[ $ENABLED == true ]]; then
    systemctl is-enabled --quiet "$TIMER" || unit enable "$TIMER"
    if ! systemctl is-active --quiet "$TIMER"; then
      unit start "$TIMER"
    elif ((timer_changed)); then
      unit restart "$TIMER"
    fi
  else
    log "uploader.enabled is false: the timer is stopped and disabled; nothing uploads"
    if systemctl is-active --quiet "$TIMER"; then unit stop "$TIMER"; fi
    if systemctl is-enabled --quiet "$TIMER" 2>/dev/null; then unit disable "$TIMER"; fi
  fi
  # shellcheck disable=SC2034  # read by lib.sh's restart_stopped_timer
  RESTART_TIMER=''  # the timer is as this install wants it: the EXIT trap has nothing to start
}

# --- verify --------------------------------------------------------------------

verify() {
  local en ac rc out svc s_active s_result s_status s_started
  read_block

  # 1. The program is this checkout's.
  cmp -s "$SRC" "$UPLOADER" || die "$UPLOADER is missing or differs from $SRC; run this step without --verify"
  [[ $(stat -c '%U:%G %a' "$UPLOADER") == "root:root 755" ]] \
    || die "$UPLOADER is not root:root 0755; run this step without --verify"
  command -v rclone >/dev/null || die "rclone is not installed; run this step without --verify"
  log "rclone version (raw, first line): $(rclone version 2>&1 | head -n1)"
  pass "$UPLOADER matches this checkout, and rclone is installed"

  # 2. The units match their render, load, and pass systemd-analyze.
  render_service
  render_timer
  cmp -s "$WORK/service" "$UNIT_DIR/$SERVICE" \
    || die "$UNIT_DIR/$SERVICE is missing or differs from its render; run this step without --verify"
  cmp -s "$WORK/timer" "$UNIT_DIR/$TIMER" \
    || die "$UNIT_DIR/$TIMER is missing or differs from its render; run this step without --verify"
  verify_units "the uploader's units" "$UNIT_DIR/$SERVICE" "$UNIT_DIR/$TIMER"
  ! need_reload || die "systemd has not read the current $SERVICE or $TIMER; run this step without --verify"
  pass "$SERVICE and $TIMER match their render, load, and pass systemd-analyze"

  # 3. The account is the one this step makes (account_problem: a system UID, home /nonexistent,
  #    shell nologin, its own group alone, password locked), and each of the unit's directories
  #    is absent or the account's (verify_dir; the header).
  local problem uid
  problem=$(account_problem)
  [[ -z $problem ]] || die "$problem; run this step without --verify"
  uid=$(id -u "$UPLOAD_USER")
  verify_dir "$STATE_DIR"
  verify_dir "$CACHE_DIR"
  pass "$UPLOAD_USER is a locked system account (UID $uid), nologin, home /nonexistent, in its own group alone; its directories are as printed above"

  # 4. The timer, by uploader.enabled.
  en=$(systemctl is-enabled "$TIMER" 2>&1) || true
  ac=$(systemctl is-active "$TIMER" 2>&1) || true
  log "$TIMER: is-enabled $en, is-active $ac; uploader.enabled: $ENABLED"
  if [[ $ENABLED != true ]]; then
    [[ $ac != active ]] || die "uploader.enabled is false, and $TIMER is active; run this step without --verify"
    [[ $en != enabled ]] || die "uploader.enabled is false, and $TIMER is enabled; run this step without --verify"
    pass "uploader.enabled is false, and the timer is stopped and disabled"
    return 0
  fi
  [[ $en == enabled ]] || die "$TIMER is '$en', not enabled; run this step without --verify"
  [[ $ac == active ]] || die "$TIMER is '$ac', not active; run this step without --verify"
  pass "$TIMER is enabled and active"

  # 5. The conf matches station.yml, and the key is a service account's.
  cmp -s "$WORK/uploader.conf" "$CONF" \
    || die "$CONF differs from what station.yml's uploader: block renders now; run this step without --verify"
  [[ $(stat -c '%U:%G %a' "$CONF") == "root:root 644" ]] \
    || die "$CONF is not root:root 0644; run this step without --verify"
  check_cred
  pass "$CONF matches station.yml, and $CRED is a root-only service account key"

  # 6. Readiness (PLAN §9c, §9i), under the unit's own identity and sandbox: --check in a
  #    transient unit with sandbox_props (the account, adsb-operator, the credential by
  #    LoadCredential=, ProtectSystem=strict with beast/ writable, the two directories), behind
  #    dry_run_script's probes. It uploads and deletes nothing. It fails unless the run's identity
  #    is this account, adsb-operator is among its groups, and every probe passed; then --check's
  #    0 and 2 pass the install tier and 1 fails it. So does 124, --check's own time running out
  #    (a slow store, not a broken install), but not the whole run's (DRY_RUN_MAX_S), which has no
  #    "check: exit" line. With beast/ absent it passes, saying the archive was not probed. It is not free of side effects: systemd
  #    creates the two directories as the run starts if they are absent, and rclone may write
  #    its cache in CACHE_DIRECTORY.
  #    --expand-environment=no (systemd 254 and later): without it systemd rewrites the script
  #    before sh sees it, "$$" to "$" and any plain ${NAME} to its own value or nothing.
  local props=() p unprobed=''
  while IFS= read -r p; do props+=(-p "$p"); done < <(sandbox_props)
  rc=0
  log "$UPLOADER --check under the unit's identity and sandbox (raw output follows)"
  bounded_dry_run "$DRY_RUN_MAX_S" "$WORK/dry-run" --expand-environment=no "${props[@]}" -- \
    /bin/sh -c "$(dry_run_script)" sh "$UPLOADER" "$MP/beast" "$CHECK_MAX_S" || rc=$?
  out=$(<"$WORK/dry-run")
  printf '%s\n----\n' "${out:-(no output)}"
  if ((DRY_RUN_STOPPED && rc != 3)) && ! grep -qxF "check: exit $rc" <<<"$out"; then
    die "the dry run did not finish in $DRY_RUN_MAX_S s and was stopped (exit $rc); the lines above show how far it got: a drive that does not answer can hold it"
  fi
  grep -qxF "identity: uid=$uid($UPLOAD_USER)" <<<"$out" \
    || die "the dry run did not run as $UPLOAD_USER (UID $uid): no line 'identity: uid=$uid($UPLOAD_USER)' above (exit $rc)"
  grep -qE "^groups: ([^ ]+ )*$GROUP_NAME( [^ ]+)*\$" <<<"$out" \
    || die "the dry run as $UPLOAD_USER did not have the group $GROUP_NAME (its groups line above), so it could not read the archive"
  ((rc != 3)) || die "the dry run as $UPLOAD_USER could not write a directory the uploader needs (UNWRITABLE or NOT SET, above); run this step without --verify"
  if grep -q '^absent: ' <<<"$out"; then
    unprobed="; the archive was not probed ($MP/beast is absent, above)"
  fi
  case $rc in
    0) pass "adsb-uploader --check as $UPLOAD_USER in the unit's sandbox: ready$unprobed" ;;
    2|124) warn "adsb-uploader --check: not ready (exit $rc): the store was not reached or refused; see above"
       pass "adsb-uploader --check ran as $UPLOAD_USER in the unit's sandbox (exit $rc passes the install tier, PLAN §9c)$unprobed" ;;
    *) die "adsb-uploader --check as $UPLOAD_USER in the unit's sandbox could not run its check, or its sandbox did not start (exit $rc); see above" ;;
  esac

  # 7. The last run, as systemd recorded it: printed, never judged (the header).
  svc=$(LC_ALL=C systemctl show -p ActiveState -p Result -p ExecMainStatus \
          -p ExecMainStartTimestampMonotonic -p ExecMainExitTimestamp "$SERVICE" 2>&1) \
    || die "systemctl show $SERVICE failed: $svc"
  s_active=$(sed -n 's/^ActiveState=//p' <<<"$svc")
  s_result=$(sed -n 's/^Result=//p' <<<"$svc")
  s_status=$(sed -n 's/^ExecMainStatus=//p' <<<"$svc")
  s_started=$(sed -n 's/^ExecMainStartTimestampMonotonic=//p' <<<"$svc")
  if [[ $s_active == activating ]]; then
    log "$SERVICE is running now"
  elif [[ -z $s_started || $s_started == 0 ]]; then
    log "$SERVICE has not run since boot"
  else
    log "$SERVICE's last run: Result=${s_result:-?}, exit ${s_status:-?} (0 all checked; 2 the store not reached or some files kept; 1 could not run). Its log: journalctl -u $SERVICE -n 50"
  fi
  pass "the uploader is installed and enabled; the last run's result is printed above, not judged"
}

if ((VERIFY_ONLY == 0)); then
  install_step
fi
verify
