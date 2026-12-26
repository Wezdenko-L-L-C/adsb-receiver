#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
#
# 60-portable-pull: the maintenance window's old unit, adsb-pull-window.service (round 1 of the
# rename, #33 A4), and the narrow sudoers rule that lets a login start and stop the window under
# either name. PLAN §9m ("The pull window", "The privilege"), §9h. The rule
# serves tools/pull-archive --end-session and hand use; the home opener (adsb-home-update) runs as
# root and does not need it. A default, live pull opens no window and needs none of this step's
# privilege: only ssh, this step's rsync, and the login's membership in adsb-operator, the drive's
# group.
#
# ⭐ Round 1 of the rename to adsb-maintenance-window.service (#33 A4; that unit is step 58's):
#    the old unit below stays installed here, rendered byte-identical to before, so a window open
#    under the old name during the update that brings this change is left untouched; and the
#    sudoers rule names both units. Round 2, a later commit, removes the old unit and its two
#    commands. window_order moved to step 58.
#
# Portable only: asserts station.role and refuses a position: block (PLAN §9b).
#
#   setup/steps/60-portable-pull.sh            install, then verify
#   setup/steps/60-portable-pull.sh --verify   verify only
#
# What it installs:
#   - /etc/systemd/system/adsb-pull-window.service. Starting it stops the writer (Conflicts= and
#     After= the writer) and pulls in the update oneshot (Wants=adsb-update.service, itself After=
#     the writer), so an update runs in every window, whoever opened it: tools/pull-archive
#     --end-session (which pulls the archive inside it), the home opener, the bootstrap, or a hand
#     (ruled 2026-10-04: the pull ends the recording session; since 2026-11-11 that is true of
#     --end-session only, and a default pull leaves the writer recording and opens no window).
#     Stopping it first waits (ExecStop=, up to TimeoutStopSec=45min) while that update is
#     activating (running), so in the usual case the writer does not start only to block on the
#     lock (PLAN §9m's evening update).
#     Not covered, and the writer then waits on the lock until the update ends: the 2 h cap
#     (below); an update only queued when the window stops; and an update rolling back after a
#     SIGTERM, which is deactivating, not activating, so the wait ends at once. Capped at 2 h
#     (RuntimeMaxSec=). When it stops it starts the writer again. ⚠️ Belief, not seen: at shutdown
#     that start is refused, and the writer's WantedBy= brings it back after the boot.
#   - /etc/sudoers.d/adsb-receiver: the logins in group adsb-operator, except the writer's own
#     user adsb-receiver, may run exactly four commands as root with no password, systemctl start
#     and systemctl stop of the maintenance window (step 58's unit) and of this old one. adsb-receiver is in the group by its primary GID (step
#     05), and it is the user that parses data from the sky, so the rule excludes it by name; the
#     writer's unit also runs with NoNewPrivileges=yes (step 40), so sudo cannot work from it
#     whatever any rule says. adsb-uat, the 978 writers' user, is excluded by name too: it is
#     not in the group, but its unit is given it (step 42), and sudo goes by the groups a
#     process has. Checked with visudo -cf before it is installed: a sudoers.d file that
#     does not parse makes sudo refuse everyone.
#   - rsync, which the pull runs on this end, in both its modes.
# The pull itself runs on the workstation: tools/pull-archive. Only its --end-session opens the
# window through the sudoers rule.
#
# ⚠️ One departure from PLAN §9m's text: ExecStopPost= starts the writer with --no-block. A
#    blocking start from inside the window's own stop would wait for the writer's start job,
#    which (Conflicts= and After=) waits for the window's stop to finish: a deadlock until the
#    stop times out. That is reasoned from systemd's ordering rules, not seen.
# ⚠️ Belief, not seen: at the 2 h cap systemd signals the window's process directly and skips
#    ExecStop=, so the wait does not apply there; a writer started then waits on the lock, as
#    before. An update still only queued (not yet running) when the window stops is not waited for.
# ⛔ The verify never starts the window (PLAN §9c: a verify may never end a recording session).
# ⚠️ Unverified on the Pi: PLAN §9m's claim that Conflicts= plus After= order the writer's stop
#    before the update starts. This step's verify no longer reads that order: step 58's
#    window_order does, from the journal once a window under either name has run this boot.

set -euo pipefail
# shellcheck source=setup/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/../lib.sh"

parse_args "$@"
require_root "$@"
require_role portable
require_absent position

for t in systemctl systemd-analyze visudo sudo journalctl getent cmp grep; do
  command -v "$t" >/dev/null || die "$t is not installed"
done

GROUP_NAME=adsb-operator
SERVICE_USER=adsb-receiver
UAT_USER=adsb-uat   # step 42's, on a rig with 978; a name sudo does not know excludes nobody
WINDOW=adsb-pull-window.service
NEW_WINDOW=adsb-maintenance-window.service   # step 58's (the header)
WRITER=adsb-writer.service
UPDATE=adsb-update.service
UNIT_FILE=/etc/systemd/system/$WINDOW
SUDOERS=/etc/sudoers.d/adsb-receiver
SYSTEMCTL=/usr/bin/systemctl
[[ -x $SYSTEMCTL ]] || die "$SYSTEMCTL is missing; the sudoers rule names it by that path"
getent group "$GROUP_NAME" >/dev/null || die "no group $GROUP_NAME: run setup/steps/05-config.sh first"

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

# install_if_changed <src> <dst> <mode> <owner:group> [check...]: render, diff, install (PLAN
# §9f), by a temporary file in the destination's directory and a rename (lib.sh's stage_beside), so sudo or
# a daemon-reload never reads a half-written file. A check, when given, runs on the temporary file
# (its path appended) before the rename; if it fails, the temporary file is removed and the step
# dies with the destination untouched. The temporary name holds a '.', so sudo skips it in
# /etc/sudoers.d (sudoers(5): #includedir skips names containing '.' or ending in '~'). Sets
# CHANGED to 0 or 1.
CHANGED=0
install_if_changed() {
  local src=$1 dst=$2 mode=$3 owner=$4 tmp
  shift 4
  guard_path "$dst"
  CHANGED=0
  if [[ -f $dst ]] && cmp -s "$src" "$dst" \
     && [[ $(stat -c '%U:%G %a' "$dst") == "$owner ${mode#0}" ]]; then
    log "$dst is unchanged"
    return 0
  fi
  # lib.sh's stage_beside names the temporary file and removes one left by a
  # killed run, under the names used before it too (its header lists them). The
  # name ends in "~": run-parts --lsbsysinit (pam_motd's, over /etc/update-motd.d)
  # and sudo's includedir skip such a name, and no unit, tmpfiles.d or drop-in
  # reader takes it (it lacks their suffix). A failure here removes its own.
  stage_beside "$dst"
  tmp=$STAGED
  { run cp -- "$src" "$tmp" && run chown -- "$owner" "$tmp" && run chmod -- "$mode" "$tmp"; } \
    || { rm -f -- "$tmp"; die "could not write $tmp; $dst was not changed"; }
  if (($#)); then
    log "$* on $tmp, before the rename (raw output follows)"
    if ! "$@" "$tmp"; then
      rm -f -- "$tmp"
      die "$* failed on the installed copy of $src; $dst was not changed"
    fi
    echo "----"
  fi
  run mv -f "$tmp" "$dst" || { rm -f -- "$tmp"; die "could not rename $tmp to $dst; $dst was not changed"; }
  CHANGED=1
  log "$dst changed; installed by rename"
}

pkg_installed() {
  local s
  s=$(dpkg-query -W -f='${Status}' "$1" 2>/dev/null) || return 1
  [[ $s == "install ok installed" ]]
}

render_unit() {
  cat >"$WORK/unit" <<EOF
# Rendered by setup/steps/60-portable-pull.sh. Do not edit; re-run the step. PLAN §9m.
[Unit]
Description=adsb-receiver pull window: the writer stopped for an update and any --end-session pull
# Starting the window stops the writer first: the open .part is closed and renamed.
Conflicts=$WRITER
After=$WRITER
# Starting the window also starts the update oneshot. It is After= the writer too, so it starts
# after the writer's stop; its flock -n on the recording lock is the backstop.
Wants=$UPDATE

[Service]
Type=exec
ExecStart=/bin/sleep infinity
# Closing the window waits for that update to finish, so the writer starts free to record rather
# than blocked on the lock. 45 min is above the update's own 40 min TimeoutStartSec=.
ExecStop=/bin/sh -c 'while $SYSTEMCTL is-active $UPDATE | grep -qx activating; do sleep 5; done'
TimeoutStopSec=45min
# The ruled 2 h cap: it bounds how long a window keeps the writer off, whoever opened it
# (tools/pull-archive --end-session, a hand, the opener, the bootstrap); a default, live pull opens
# no window and never stops the writer. An update still running at the cap is the lock's job: the
# writer starts, waits on the lock, then records.
RuntimeMaxSec=2h
# Starts the writer again when the window stops or hits its cap. '-': a refused start (as during
# a shutdown) does not fail the window; after a reboot the writer's WantedBy= brings it back.
# --no-block: see the step's header.
ExecStopPost=-$SYSTEMCTL --no-block start $WRITER
EOF
}

render_sudoers() {
  cat >"$WORK/sudoers" <<EOF
# Rendered by setup/steps/60-portable-pull.sh. Do not edit; re-run the step. PLAN §9m.
# Exactly four commands, no wildcards: start and stop the maintenance window, under its name and,
# until round 2 of the rename (#33 A4), its old one. Not for $SERVICE_USER, a member by its
# primary group, which runs the writer, nor for $UAT_USER, whose unit is given the group.
%$GROUP_NAME,!$SERVICE_USER,!$UAT_USER ALL=(root) NOPASSWD: $SYSTEMCTL start $NEW_WINDOW, $SYSTEMCTL stop $NEW_WINDOW, $SYSTEMCTL start $WINDOW, $SYSTEMCTL stop $WINDOW
EOF
}

install_window() {
  render_unit
  install_if_changed "$WORK/unit" "$UNIT_FILE" 0644 root:root
  if ((CHANGED)); then
    run systemctl daemon-reload
  fi
  # No [Install] section: the window is started by hand (through sudo) and never at boot.
}

install_sudoers() {
  render_sudoers
  log "visudo -cf on the rendered rule (raw output follows)"
  visudo -cf "$WORK/sudoers" || die "the rendered sudoers rule does not parse; nothing was installed"
  echo "----"
  # visudo -cf again on the copy with its final owner and mode, before it is renamed into place.
  install_if_changed "$WORK/sudoers" "$SUDOERS" 0440 root:root visudo -cf
  if ((CHANGED)); then
    log "visudo -c on the whole configuration (raw output follows)"
    visudo -c || die "sudo's whole configuration does not parse after installing $SUDOERS, which parsed on its own (visudo -cf above). Read visudo's message above for the file it names; if that is $SUDOERS, remove it at once (rm $SUDOERS). Until it is fixed, sudo may refuse everyone"
    echo "----"
  fi
}

install_rsync() {
  if pkg_installed rsync; then
    log "rsync is installed"
    return 0
  fi
  run apt-get update
  run env DEBIAN_FRONTEND=noninteractive apt-get install -y rsync
}

install_step() {
  install_rsync
  install_window
  install_sudoers
}

# --- verify --------------------------------------------------------------------

verify() {
  render_unit
  cmp -s "$WORK/unit" "$UNIT_FILE" || die "$UNIT_FILE is missing or differs from the rendered unit; run this step without --verify"
  local rc=0 load
  # verify_units passes --recursive-errors=no, so this judges $UNIT_FILE only: a fault in a unit
  # it names ($WRITER, $UPDATE) is neither printed nor in the exit status here. The verify of the
  # step that installs that unit (40 or 50) judges it.
  verify_units "$UNIT_FILE" "$UNIT_FILE"
  load=$(systemctl show -p LoadState --value "$WINDOW" 2>/dev/null) || load=''
  [[ $load == loaded ]] || die "$WINDOW is '$load', not loaded; run this step without --verify"
  pass "$WINDOW matches its render, passes systemd-analyze verify, and is loaded (not started: a verify never starts it)"

  log "stat $SUDOERS; visudo -cf $SUDOERS (raw output follows)"
  stat -c '%U:%G %a %n' "$SUDOERS" 2>&1 || true
  rc=0
  visudo -cf "$SUDOERS" || rc=$?
  echo "----"
  ((rc == 0)) || die "$SUDOERS does not parse; remove it at once (rm $SUDOERS), then run this step"
  [[ $(stat -c '%U:%G %a' "$SUDOERS") == "root:root 440" ]] || die "$SUDOERS is not root:root 0440; run this step without --verify"
  render_sudoers
  cmp -s "$WORK/sudoers" "$SUDOERS" || die "$SUDOERS differs from the rendered rule; run this step without --verify"
  pass "$SUDOERS parses, is root:root 0440, and is the rendered rule"

  # Who the rule reaches, asked of sudo itself: `sudo -l -U <user> <command>` prints the command
  # and exits 0 only if that user may run it (it starts nothing). The group's logins are its
  # listed members and every user whose primary group it is (getent group lists only the
  # former). ⚠️ A yes here does not tell NOPASSWD from a password grant: a login with (ALL) ALL
  # passes on that alone. That the window's rule is NOPASSWD is the rendered file's, checked above.
  local gid members=() m others=() cmd listing
  gid=$(getent group "$GROUP_NAME" | cut -d: -f3)
  IFS=, read -r -a members <<<"$(getent group "$GROUP_NAME" | cut -d: -f4)"
  while IFS=: read -r m _ _ pg _; do
    [[ $pg == "$gid" ]] && members+=("$m")
  done < <(getent passwd)
  for m in "${members[@]}"; do
    [[ -n $m && $m != "$SERVICE_USER" && " ${others[*]} " != *" $m "* ]] && others+=("$m")
  done
  ((${#others[@]})) || die "$GROUP_NAME has no members besides $SERVICE_USER, so nobody can open the maintenance window (tools/pull-archive --end-session, or by hand), and no login can read or delete the archive for any pull, live or not. See setup/steps/05-config.sh"
  for cmd in "$SYSTEMCTL start $NEW_WINDOW" "$SYSTEMCTL stop $NEW_WINDOW" "$SYSTEMCTL start $WINDOW" "$SYSTEMCTL stop $WINDOW"; do
    for m in "${others[@]}"; do
      log "sudo -l -U $m $cmd (raw output follows)"
      # shellcheck disable=SC2086  # the command's words, on purpose
      listing=$(sudo -l -U "$m" $cmd 2>&1) || die "sudo does not let $m run '$cmd'; see setup/steps/05-config.sh and $SUDOERS"
      printf '%s\n----\n' "$listing"
    done
    # The writer's user: no grant, whatever its group (PLAN §9m's evening update). Only an actual
    # refusal passes: sudo's manual says `sudo -l <command>` exits 1 when the command is not
    # allowed, and here it prints nothing then, or "... is not allowed to run sudo ...".
    # Anything else (exit 0, or an error such as an unknown user or a sudoers parse error, which
    # sudo prints with a "sudo:" prefix) is not a refusal. ⚠️ The exact refusal text is from
    # sudo's documentation and its usual output, not seen on the Pi. Corrected 2026-10-10: this
    # check passed on the 🎒 portable in every update PLAN §9f records, the last at 11:18 that day
    # (PLAN §9m), so sudo's answer there was one of the two refusal forms above; which one is not
    # recorded.
    log "sudo -l -U $SERVICE_USER $cmd: must be refused (raw output follows)"
    rc=0
    # shellcheck disable=SC2086
    listing=$(sudo -l -U "$SERVICE_USER" $cmd 2>&1) || rc=$?
    printf '%s\n----\n' "${listing:-(no output)}"
    if ((rc == 0)); then
      die "sudo lets $SERVICE_USER, the writer's user, run '$cmd'; the rule must exclude it (%$GROUP_NAME,!$SERVICE_USER,!$UAT_USER)"
    fi
    if ((rc != 1)) || grep -q '^sudo:' <<<"$listing" \
       || ! { [[ -z ${listing//[[:space:]]/} ]] || grep -qi 'is not allowed to run' <<<"$listing"; }; then
      die "sudo's answer for $SERVICE_USER and '$cmd' (exit $rc, above) is not a plain refusal, so whether the rule excludes it is not shown"
    fi
  done
  if grep -vE '^[[:space:]]*#' "$SUDOERS" | grep -E "adsb-(pull|maintenance)-window" | grep -qE '\*'; then
    die "$SUDOERS names a window unit with a wildcard; PLAN §9m allows none"
  fi
  pass "${others[*]} may start and stop $NEW_WINDOW and $WINDOW; $SERVICE_USER may not. This reads the rule, not the units: $NEW_WINDOW is step 58's, and may be absent if step 58 failed"

  command -v rsync >/dev/null || die "rsync is not on PATH; run this step without --verify"
  pass "rsync is installed ($(command -v rsync))"

  pass "the maintenance window's old unit ($WINDOW), the sudoers rule for both window names and rsync are installed"
}

if ((VERIFY_ONLY == 0)); then
  install_step
fi
verify
