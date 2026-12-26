#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
#
# 75-stationary-health: the 🏠 stationary's health sender (B1): bin/adsb-health, run every 5
# minutes by adsb-health.timer, posting alerts to Discord and a heartbeat to healthchecks.io.
# fable-architect's design of 2026-11-25, as amended by the owner's rulings of 11:44 and 11:45 that
# day (docs/RULINGS.md); PLAN B1 is to record it (documenter). What the sender reads and sends is
# in its own header.
#
# Stationary only: asserts station.role (PLAN §9h, "🏠 The stationary rigs: home and remote", its
# paragraph "Health is pushed, not pulled": "🎒 The portable rig gets a login banner and
# `status.json`, and nothing more.").
#
#   setup/steps/75-stationary-health.sh            install, then verify
#   setup/steps/75-stationary-health.sh --verify   verify only (its dry run lets systemd create the
#                                                  state directory and makes and removes one probe
#                                                  file in it; it opens no state file and sends
#                                                  nothing)
#
# What it installs:
#   - bin/adsb-health -> /usr/local/bin/adsb-health, root:root 0755.
#   - /etc/adsb-receiver/health.secrets, root:root 0600: two KEY=value lines,
#     DISCORD_WEBHOOK_URL and HEALTHCHECKS_PING_URL, one webhook and one check per rig (ruled
#     11:44). Created with blank values if absent; never overwritten, never printed: the owner
#     pastes the URLs by hand (sudoedit). Its owner and mode are put right if they drift.
#   - the system account adsb-health, and its group of the same name: a system UID, home
#     /nonexistent, shell /usr/sbin/nologin, password locked, a member of no other group. Made by
#     useradd if absent; one that is right in all but its lock is locked (usermod -L); a name that
#     exists with any other property fails the step, never adopted.
#     Why a listed account and not DynamicUser=yes (the uploader's until #51 I6): on a stationary rig
#     (Debian 13, passwd: files, no libnss-systemd) the dry run as the dynamic user (UID 64535, no
#     passwd entry) got "Transport endpoint is not connected" from systemctl show, rc 1, and the
#     same sandbox as a listed user (User=nobody) read the state: verified from runs by hand
#     there, 2026-11-30, recorded in docs/RULINGS.md's entry "2026-11-30 21:14 — the
#     health sender's sandbox user". ⚠️ Belief, not verified: the system bus refuses a peer whose
#     UID has no passwd entry. The account is fable-architect's fix, ruled in docs/RULINGS.md's
#     entry "2026-11-30 21:19 — the health sender's fix plan".
#   - adsb-health.service, a oneshot: User= and Group= adsb-health, with RemoveIPC=yes and
#     RestrictSUIDSGID=yes (which DynamicUser=yes implied); SupplementaryGroups= adsb-operator, to
#     read the writer's writer.json (its directory is that group's, 2770), and systemd-journal, to
#     read the system journal (the opener's and the update's tagged lines, and the previous boot's
#     end for the reboot notice). Those two groups are the unit's, granted per run; the account is
#     in neither in /etc/group. The URLs reach it by LoadCredential=, never by Environment= or argv.
#     NoNewPrivileges=yes, so adsb-operator's sudoers rule (step 05) can never be used by it.
#     The verify's dry run runs with the unit's own properties (sandbox_props) and fails unless an
#     entry of this boot is visible in the journal (so systemd-journal is tested on every rig),
#     every unit the sender asks systemctl about answers, its UID is listed, and it has no new
#     privileges and no effective capability. adsb-operator is tested only once writer.json exists:
#     a fresh rig's dry run reports it absent, a warning. status.json is update.sh's write_status,
#     root 0644 in the 0755 /var/lib/adsb-receiver, so any user reads it; writer.json is read
#     through the adsb-operator group.
#   - adsb-health.timer: every 5 minutes on the wall clock (OnCalendar=*:0/5). The service's
#     TimeoutStartSec=280s sits above bin/adsb-health's RUN_BOUND_S (the worst case of its bounded
#     calls, 260 s) and under the 5-minute period; tests/test_adsb_health.py checks both.
# station.yml gives the unit three values, rendered into its command line, so the sender never opens
# station.yml (the position file): archive.min_free_gb (the alert is at half of it),
# health.coarse_is_normal (true or false; absent is false), and whether dongles.uat is a usable 978
# serial (--uat: the two 978 alerts and the daily post's 978 line; without it the command line has
# nothing about 978). An edit to any of them takes effect at this step's next run.
# --uat is judged from station.yml's text alone, by the helpers in lib.sh that step 12 uses. Step 12
# also takes the serial as null for what it finds on USB (two sticks with it, or readsb has the stick
# open). That is not looked at here: the render would then change with what is plugged in, and the
# owner did ask for 978, so "978 not recording" is the true answer if the writers are set up.
# The 978 files are readable in this sandbox as it is: the writers' directories through adsb-operator,
# like the 1090 writer's, and /run/skyaware978 by anyone (0755, step 12). One that opens and cannot be
# used is a warning in the verify, never a failure: 978 content does not hold an update.
#
# ⚠️ A rollback to a tree without this step leaves all of it installed and running (update.sh's
#    LEFTOVERS: this step's name goes into status.json's rollback.leftovers_possible). The sender
#    is self-contained in /usr/local/bin and its files (writer.json, status.json) are ones the
#    older tree also writes, but three of the journal words it reads are new with it: the opener
#    (bin/adsb-home-update) says backoff, rewind-refused and fetch-failed only from this tree on. An
#    older opener says not-pending for all three, which the sender reads as "nothing waiting" and so
#    resets the held-night counter and clears the rewind and clock flags: after such a rollback,
#    nights held by the 24 h backoff or a refused rewind are not counted, a failed fetch ends a run
#    of held nights, and the held-nights alert can stay silent. The fetch-failed alert cannot fire
#    at all, since no line says a fetch failed. A rewind line from update.sh
#    itself (ADSB-UPDATE-SKIPPED rewind, under adsb-update.service) still sets the rewind alert.
#    The account adsb-health and its group stay too: nothing removes them.
# ⛔ The verify never posts and never needs the network (PLAN §9c): an outage in the window must
#    not roll back an update. Missing URLs are a warning, by key, never a failure, for the same
#    reason, and so is an input not written yet (a fresh rig's writer.json); an input there but
#    unreadable fails it. It runs `adsb-health --dry-run` through systemd-run, as the unit's
#    user in the unit's sandbox: that opens no state file and sends nothing. It is not free of
#    side effects: the unit's StateDirectory= has systemd create /var/lib/adsb-health when the
#    dry run starts, and the dry run makes and removes one probe file in it, to show the account
#    can write it. Before that, the install puts the directory right itself (lib.sh's
#    repair_account_dir, also step 45's), since systemd 257 did not (#50: a trial left it
#    nobody:nogroup 700 after the move off DynamicUser=): an earlier DynamicUser= run's symlink
#    that resolves to exactly /var/lib/private/adsb-health is removed, that directory moved into
#    place and handed to the account; a dangling symlink, or one to anything else, fails the
#    step with what to do by hand; a move cut short after the symlink went (a power cut) is
#    finished by the next install; a real directory wrongly owned is removed when empty, so
#    systemd makes it afresh, else handed to the account, contents included. When there is such
#    work, the timer and the service are stopped first, and the install starts the timer again,
#    or the step's EXIT trap does if the step dies before that.
#
# What has run on hardware is recorded in PLAN, not here (PLAN §9c: no "tested on" header).

set -euo pipefail
# shellcheck source=setup/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/../lib.sh"

parse_args "$@"
require_root "$@"
require_role stationary

for t in python3 systemctl systemd-analyze systemd-run timeout journalctl cmp getent stat useradd usermod id passwd find readlink; do
  command -v "$t" >/dev/null || die "$t is not installed"
done

OPERATOR_GROUP=adsb-operator
JOURNAL_GROUP=systemd-journal
getent group "$OPERATOR_GROUP" >/dev/null || die "no group $OPERATOR_GROUP: run setup/steps/05-config.sh first"
getent group "$JOURNAL_GROUP" >/dev/null || die "no group $JOURNAL_GROUP, so the sender could not read the journal"

SRC=$ADSB_REPO/bin/adsb-health
HEALTH=/usr/local/bin/adsb-health
SECRETS=$ADSB_ETC/health.secrets
UNIT_DIR=/etc/systemd/system
SERVICE=adsb-health.service
TIMER=adsb-health.timer
HEALTH_USER=adsb-health
# The account's own group, named after it. The state directory's owner checks and its chown use
# this; the tests set it to their user's primary group.
HEALTH_GROUP=$HEALTH_USER
STATE_DIR=/var/lib/adsb-health
# The verify's dry run, in seconds (lib.sh's bounded_dry_run): the service's TimeoutStartSec=,
# which a transient unit does not take from it.
DRY_RUN_MAX_S=280

MIN_FREE_GB=$(station_get archive.min_free_gb) \
  || die "station.yml has no archive.min_free_gb: add the archive: block from config/station.stationary.example.yml"
[[ $MIN_FREE_GB =~ ^[0-9]+([.][0-9]+)?$ ]] \
  || die "archive.min_free_gb '${MIN_FREE_GB}' must be a number of GiB"
COARSE=false
if station_has health.coarse_is_normal; then
  COARSE=$(station_get health.coarse_is_normal)
fi
[[ $COARSE == true || $COARSE == false ]] \
  || die "health.coarse_is_normal is '$COARSE'; it must be true or false (or absent, which is false)"

# uat_wanted: true if station.yml's dongles.uat is a serial step 12 would take from its text (header).
uat_wanted() {
  local rc=0 uat other=''
  uat=$(read_dongles uat) || rc=$?
  case $rc in
    0) ;;
    3|4) return 1 ;;
    *) die "could not read dongles.uat from station.yml (exit $rc): see above" ;;
  esac
  uat_serial_usable "$uat" || return 1
  other=$(read_dongles adsb) || rc=$?
  case $rc in
    0|3|4) ;;
    *) die "could not read dongles.adsb from station.yml (exit $rc): see above" ;;
  esac
  ! uat_serial_clashes "$uat" "$other"
}
UAT_ARGS=()
if uat_wanted; then UAT_ARGS=(--uat); fi

WORK=$(mktemp -d)
# The timer first: a step that dies after its repair stopped the timer starts it again (lib.sh's
# restart_stopped_timer).
trap 'restart_stopped_timer; rm -rf "$WORK"' EXIT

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

# sandbox_props: the unit's identity and sandbox, one property per line, from this one place:
# render_service writes them into adsb-health.service, and verify passes each to systemd-run as
# -p, so the two cannot drift apart in these properties (step 45's, for the sender). The rest of
# the unit (Nice=, TimeoutStartSec=, its ordering) is render_service's alone.
sandbox_props() {
  cat <<EOF
User=$HEALTH_USER
Group=$HEALTH_USER
SupplementaryGroups=$OPERATOR_GROUP $JOURNAL_GROUP
RemoveIPC=yes
RestrictSUIDSGID=yes
LoadCredential=health.secrets:$SECRETS
StateDirectory=adsb-health
StateDirectoryMode=0700
UMask=0077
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
RestrictAddressFamilies=AF_UNIX AF_INET AF_INET6
RestrictNamespaces=yes
LockPersonality=yes
SystemCallArchitectures=native
EOF
}

render_service() {
  cat >"$WORK/service" <<EOF
# Rendered by setup/steps/75-stationary-health.sh. Do not edit; re-run the step.
# The health sender (B1): alerts to Discord, a heartbeat to healthchecks.io. Why each setting, in
# the step's header.
[Unit]
Description=adsb-receiver health sender: alerts to Discord, a heartbeat to healthchecks.io
Wants=network-online.target
After=network-online.target

[Service]
Type=oneshot
ExecStart=$HEALTH --min-free-gb $MIN_FREE_GB --coarse-is-normal $COARSE${UAT_ARGS[*]:+ ${UAT_ARGS[*]}}
$(sandbox_props)
Nice=10
TimeoutStartSec=280s
EOF
}

render_timer() {
  cat >"$WORK/timer" <<'EOF'
# Rendered by setup/steps/75-stationary-health.sh. Do not edit; re-run the step.
# Every 5 minutes on the wall clock. The healthchecks.io check is set to period 5 min, grace 1 h.
[Unit]
Description=adsb-receiver health sender, every 5 minutes

[Timer]
OnCalendar=*:0/5
AccuracySec=30s

[Install]
WantedBy=timers.target
EOF
}

# ensure_secrets: the URL file, created blank if absent, root:root 0600. Never read here.
ensure_secrets() {
  guard_path "$SECRETS"
  [[ ! -L $SECRETS ]] || die "$SECRETS is a symlink; remove it and re-run this step"
  if [[ ! -e $SECRETS ]]; then
    printf 'DISCORD_WEBHOOK_URL=\nHEALTHCHECKS_PING_URL=\n' >"$WORK/secrets"
    run install -m 0600 -o root -g root "$WORK/secrets" "$SECRETS"
    log "$SECRETS created with blank values: paste the two URLs with sudoedit $SECRETS"
  fi
  [[ -f $SECRETS ]] || die "$SECRETS is not a regular file"
  if [[ $(stat -c '%U:%G %a' "$SECRETS") != "root:root 600" ]]; then
    run chown root:root "$SECRETS"
    run chmod 0600 "$SECRETS"
  fi
}

# sys_uid_max: 05-config's, word for word, so the two steps judge a system UID alike. Debian's
# login.defs leaves SYS_UID_MAX commented out, and 999 is its documented default.
sys_uid_max() {
  local m
  m=$(awk '$1 == "SYS_UID_MAX" { print $2 }' /etc/login.defs 2>/dev/null | tail -n1) || true
  echo "${m:-999}"
}

# password_locked: passwd -S reports the account's password as locked (L).
password_locked() {
  [[ $(passwd -S "$HEALTH_USER" 2>/dev/null | awk '{ print $2 }') == L ]]
}

# account_problem: prints what is wrong with the account adsb-health, or nothing when it is the
# one this step makes: a system UID (1 to sys_uid_max) whose primary group is its own group of the
# same name, home /nonexistent, shell /usr/sbin/nologin, a member of no other group (the unit's
# SupplementaryGroups= grants adsb-operator and systemd-journal per run), password locked. The
# lock is checked last, so a problem printed after "not locked" is the only one.
account_problem() {
  local pw uid gid home shell ggid groups st max
  pw=$(getent passwd "$HEALTH_USER") || { echo "there is no user $HEALTH_USER"; return 0; }
  IFS=: read -r _ _ uid gid _ home shell <<<"$pw"
  max=$(sys_uid_max)
  if ! [[ $uid =~ ^[0-9]+$ && $max =~ ^[0-9]+$ ]] || ! ((uid > 0 && uid <= max)); then
    echo "$HEALTH_USER has UID $uid, not a system UID (1-$max)"; return 0
  fi
  ggid=$(getent group "$HEALTH_USER" | cut -d: -f3) || ggid=''
  [[ -n $ggid && $gid == "$ggid" ]] \
    || { echo "$HEALTH_USER's primary group is GID $gid, not its own group $HEALTH_USER"; return 0; }
  [[ $home == /nonexistent ]] || { echo "$HEALTH_USER's home is $home, not /nonexistent"; return 0; }
  [[ $shell == /usr/sbin/nologin ]] || { echo "$HEALTH_USER's shell is $shell, not /usr/sbin/nologin"; return 0; }
  groups=$(id -Gn "$HEALTH_USER" 2>/dev/null) || groups=''
  [[ $groups == "$HEALTH_USER" ]] \
    || { echo "$HEALTH_USER is in the groups '$groups', not its own group alone"; return 0; }
  if ! password_locked; then
    st=$(passwd -S "$HEALTH_USER" 2>/dev/null | awk '{ print $2 }') || st=''
    echo "$HEALTH_USER's password is not locked (passwd -S: '${st:-nothing}')"; return 0
  fi
}

# ensure_account: the account adsb-health, made if absent (05-config's install_group_and_user:
# getent first). An existing one whose only fault is an unlocked password is locked and kept; a
# name that exists with any other property is never adopted: the step fails.
ensure_account() {
  local problem
  if getent passwd "$HEALTH_USER" >/dev/null; then
    log "user $HEALTH_USER exists"
  else
    getent group "$HEALTH_USER" >/dev/null \
      && die "a group $HEALTH_USER exists with no user of that name, so this step did not make it. Check what it owns (find / -xdev -group $HEALTH_USER), then remove it by hand (groupdel $HEALTH_USER) and run this step again"
    run useradd --system --user-group --no-create-home --home-dir /nonexistent \
      --shell /usr/sbin/nologin "$HEALTH_USER"
  fi
  # useradd leaves a system account's password '!' (locked). Lock it if it is not, made here or
  # found, but only when every other property is already this step's (account_problem checks the
  # lock last): an account wrong in any other way is not touched.
  problem=$(account_problem)
  if [[ $problem == "$HEALTH_USER's password is not locked"* ]]; then
    run usermod -L "$HEALTH_USER"
    password_locked || die "usermod -L did not lock $HEALTH_USER's password"
    log "$HEALTH_USER's password locked"
  fi
  problem=$(account_problem)
  [[ -z $problem ]] \
    || die "$problem, so it is not the account this step makes and was not adopted. Check what it owns (find / -xdev -user $HEALTH_USER), then remove it by hand (userdel $HEALTH_USER) and run this step again"
}

# repair_state_dir: lib.sh's repair_account_dir for $STATE_DIR, before the dry run's
# StateDirectory= meets it, since systemd does not put it right (#50): on 2026-11-30 systemd 257
# left it nobody:nogroup 700 after the move off DynamicUser=, and did not hand it over; removing it
# let systemd create it right, the route seen to work, so an empty one is removed. Verify's check 6
# still judges the result.
repair_state_dir() {
  repair_account_dir "$STATE_DIR" "$HEALTH_USER" "$HEALTH_GROUP" "$TIMER" "$SERVICE"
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
  # The account, the URL file and the state directory come before the program's install, so a
  # refusal never leaves a new program under the old unit. The directory comes last of these: its
  # repair may stop the timer and the service.
  ensure_account
  ensure_secrets
  repair_state_dir
  install_if_changed "$SRC" "$HEALTH" 0755 root:root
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
  # Compared to "enabled": is-enabled also exits 0 for static, linked, alias and others.
  [[ $(systemctl is-enabled "$TIMER" 2>/dev/null) == enabled ]] || unit enable "$TIMER"
  if ! systemctl is-active --quiet "$TIMER"; then
    unit start "$TIMER"
  elif ((timer_changed)); then
    unit restart "$TIMER"
  fi
  # shellcheck disable=SC2034  # read by lib.sh's restart_stopped_timer
  RESTART_TIMER=''  # started again: the EXIT trap has nothing to do
}

# --- verify --------------------------------------------------------------------

verify() {
  local out rc=0 next
  # 1. The program is this checkout's.
  cmp -s "$SRC" "$HEALTH" || die "$HEALTH is missing or differs from $SRC; run this step without --verify"
  [[ $(stat -c '%U:%G %a' "$HEALTH") == "root:root 755" ]] \
    || die "$HEALTH is not root:root 0755; run this step without --verify"
  pass "$HEALTH matches this checkout"

  # 2. The URL file: root:root 0600, a regular file. Its contents are judged by the sender, by key.
  [[ -f $SECRETS && ! -L $SECRETS ]] || die "$SECRETS is missing or not a regular file; run this step without --verify"
  [[ $(stat -c '%U:%G %a' "$SECRETS") == "root:root 600" ]] \
    || die "$SECRETS is $(stat -c '%U:%G %a' "$SECRETS"), not root:root 600; run this step without --verify"
  pass "$SECRETS is root:root 0600"

  # 3. The units match their render, pass systemd-analyze, and are loaded; the timer is enabled,
  #    active, and has a next elapse.
  render_service
  render_timer
  cmp -s "$WORK/service" "$UNIT_DIR/$SERVICE" \
    || die "$UNIT_DIR/$SERVICE is missing or differs from its render; run this step without --verify"
  cmp -s "$WORK/timer" "$UNIT_DIR/$TIMER" \
    || die "$UNIT_DIR/$TIMER is missing or differs from its render; run this step without --verify"
  verify_units "the health sender's units" "$UNIT_DIR/$SERVICE" "$UNIT_DIR/$TIMER"
  need_reload && die "systemd has not read the current units (NeedDaemonReload=yes); run this step without --verify"
  local en
  en=$(systemctl is-enabled "$TIMER" 2>/dev/null) || true
  [[ $en == enabled ]] || die "$TIMER is '${en:-unknown}', not enabled; run this step without --verify"
  systemctl is-active --quiet "$TIMER" || die "$TIMER is not active; run this step without --verify"
  next=$(systemctl show -p NextElapseUSecRealtime --value "$TIMER" 2>/dev/null) || next=''
  [[ -n $next ]] || die "$TIMER has no next elapse; run this step without --verify"
  pass "$SERVICE and $TIMER match their render and pass systemd-analyze verify; the timer is enabled and next fires $next"

  # 4. The account is the one this step makes (account_problem: a system UID, home /nonexistent,
  #    shell nologin, its own group alone, password locked).
  local problem uid
  problem=$(account_problem)
  [[ -z $problem ]] || die "$problem; run this step without --verify"
  uid=$(id -u "$HEALTH_USER")
  pass "$HEALTH_USER is a locked system account (UID $uid), nologin, home /nonexistent, in its own group alone"

  # 5. The sender reads every input, as the timer's runs do: --dry-run in a transient unit with
  #    the service's own identity and sandbox (sandbox_props: the adsb-health user, its two groups,
  #    the credential). It sends nothing and leaves state.json alone, its one write a probe file it
  #    removes; its output names each URL by key only, never its value. It exits 3 when an input
  #    it must read cannot be read, when its UID has no passwd entry, when it has new privileges
  #    allowed or an effective capability, or when it cannot make and remove a probe file in the
  #    state directory; a file not written yet (a fresh rig's writer.json) is printed as absent,
  #    and warned here, never failed. Its identity line must name this account. A state directory
  #    still a symlink, or whose migration was cut short, fails first (refuse_unmigrated): the dry
  #    run's StateDirectory= is not to meet it.
  refuse_unmigrated "$STATE_DIR" "$HEALTH_USER"
  local props=() p
  while IFS= read -r p; do props+=(-p "$p"); done < <(sandbox_props)
  log "$HEALTH --dry-run under the unit's identity and sandbox (raw output follows)"
  bounded_dry_run "$DRY_RUN_MAX_S" "$WORK/dry-run" "${props[@]}" -- \
    "$HEALTH" --dry-run --min-free-gb "$MIN_FREE_GB" --coarse-is-normal "$COARSE" "${UAT_ARGS[@]}" || rc=$?
  out=$(<"$WORK/dry-run")
  printf '%s\n----\n' "${out:-(no output)}"
  ((DRY_RUN_STOPPED == 0 || rc == 3)) \
    || die "$HEALTH --dry-run did not finish in $DRY_RUN_MAX_S s and was stopped (exit $rc); a drive that does not answer can hold it"
  ((rc != 3)) || die "$HEALTH --dry-run failed a check as the timer's runs will (UNREADABLE, UNLISTED, NOT CONFINED or UNWRITABLE, above)"
  ((rc == 0)) || die "$HEALTH --dry-run under systemd-run exited $rc (above): the sender failed, or its sandbox did not start"
  grep -qxF "identity: uid=$uid($HEALTH_USER)" <<<"$out" \
    || die "$HEALTH --dry-run did not run as $HEALTH_USER (UID $uid): no line 'identity: uid=$uid($HEALTH_USER)' above"
  if grep -qE '^url [A-Z_]+: (UNCONFIGURED|MALFORMED)$' <<<"$out"; then
    warn "a URL in $SECRETS is not configured (above, by key): nothing is sent until it is; sudoedit $SECRETS, then sudo $HEALTH --test"
  fi
  if grep -qE '^input [a-z.]+: absent$' <<<"$out"; then
    warn "an input the sender reads is not written yet (above): its conditions have no judgment until it is"
  fi
  if grep -qE '^input (uat-(air|ground)-writer/writer|skyaware978/aircraft)[.]json: (absent|unusable)$' <<<"$out"; then
    warn "a 978 file the sender reads is not there or not usable (above): if that lasts, the 978 alerts or the daily post say so"
  fi
  pass "$HEALTH --dry-run read every input as $HEALTH_USER in the unit's sandbox (it posts nothing; the network is never judged here)"

  # 6. The state directory, which the install's repair_state_dir put right and the dry run's
  #    StateDirectory= made if absent (and the dry run wrote a probe file in): a real directory,
  #    the account's, 0700, and everything in it the account's (an old state.json under a dynamic
  #    UID that a chown missed would be unreadable to the sender). A --verify run repairs nothing.
  [[ ! -L $STATE_DIR ]] || die "$STATE_DIR is a symlink; run this step without --verify"
  [[ -d $STATE_DIR ]] \
    || die "$STATE_DIR is missing or not a directory after the dry run; remove anything there by hand, then run this step again"
  [[ $(stat -c '%U:%G %a' "$STATE_DIR") == "$HEALTH_USER:$HEALTH_GROUP 700" ]] \
    || die "$STATE_DIR is $(stat -c '%U:%G %a' "$STATE_DIR"), not $HEALTH_USER:$HEALTH_GROUP 700"
  local stray
  # -ignore_readdir_race: the sender may be running, and removes files of its own.
  stray=$(find "$STATE_DIR" -ignore_readdir_race ! -user "$HEALTH_USER" -print -quit 2>&1) \
    || die "could not search $STATE_DIR for files not owned by $HEALTH_USER: ${stray:-find failed}"
  [[ -z $stray ]] \
    || die "$stray is not owned by $HEALTH_USER, so the sender may not read or replace it; chown -R $HEALTH_USER:$HEALTH_GROUP $STATE_DIR, or remove it, then run this step again"
  warn_private_left "$STATE_DIR"
  pass "$STATE_DIR is a directory, $HEALTH_USER:$HEALTH_GROUP 0700, and everything in it is $HEALTH_USER's"

  # 7. The last run, printed and not judged: a dropped link is not a broken install.
  log "the last run's line (raw, not judged)"
  journalctl -q --no-pager -u "$SERVICE" -n 1 -g '^ADSB-HEALTH run:' 2>/dev/null || true
  echo "----"
}

if ((VERIFY_ONLY == 0)); then
  install_step
fi
verify
