#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
#
# 12-uat-decoder: 978 UAT on the map. dump978-fa and skyaware978, built from source at a pinned
# commit, their units, the udev rule that gives dump978 its own stick and no other, and tar1090's
# two 978 keys. PLAN, "Update 2026-12-23, night: the 978 design".
#
# Gated by station.yml's dongles.uat alone, the 978 stick's serial, on either role, so it asserts
# none:
#   - null or absent: no 978. Nothing is installed and no network is touched; whatever 978 an
#     earlier run set up is stopped, disabled and given up (remove_uat).
#   - unusable, the same serial as dongles.adsb or one that starts or ends with it, on two sticks, or
#     on the stick readsb has open: a warning, then as null.
#   - usable, its stick not in: installed and enabled with a loud warning, and the step passes
#     (ruled 2026-12-23): no update can plug a stick in, so failing would only roll updates back.
#   - usable, its stick in, and 978 not flowing: repaired if a restart does it, else one loud warning
#     that names what failed, and the step passes (ruled 2026-12-25). A failed build, and the config
#     and access checks, still fail it.
#
#   setup/steps/12-uat-decoder.sh            install, then verify
#   setup/steps/12-uat-decoder.sh --verify   verify only
#
# 🔑 978 is a chain of its own. The recording readsb is given no 978 input, so no 978 frame has a
#    path into the 1090 archive; the verify checks that. This step changes nothing of readsb's.
#
# Network: only for a missing package, or a stale stamp (a git fetch of the pin).
#
# ⚠️ A rollback by update.sh does not undo what this step made (PLAN §9f): the units, the udev rule
#    and tar1090's two lines stay, and status.json's leftovers_possible names the step.
#
# What has run: nothing of this step on a rig. On the stationary rig, by hand, 2026-12-23 and 24
# (PLAN's rig checks): both programs at this pin, dump978 under part of the sandbox, and the
# ownership of the stick with `nobody` and a chown. Not the udev rule, the dump978 user, or either unit as root.
# On the build machine, 2026-12-25 (x86-64, Ubuntu 26.04): the pin built with this step's make
# line, and the exit codes the units' comments give were seen.

set -euo pipefail
# shellcheck source=setup/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/../lib.sh"

parse_args "$@"
require_root "$@"

DUMP978_REPO=https://github.com/flightaware/dump978.git
DUMP978_PIN=f40aa9a0d2d0a0067c0c628b44ba316f7049b8ce     # v11.1

# The stamp's recipe: a change here rebuilds. VERSION is read from the checkout (source_version),
# so a new pin is a change to one line.
DUMP978_TARGETS=(dump978-fa skyaware978)
DUMP978_RECIPE="VERSION=<debian/changelog> ${DUMP978_TARGETS[*]}"

DUMP978_SRC=/usr/local/src/dump978
BIN_DIR=/usr/local/bin
DUMP978_STAMP=$ADSB_STATE_DIR/dump978.stamp
UNIT_DIR=/etc/systemd/system
DUMP978_UNIT=dump978-fa.service
SKYAWARE_UNIT=skyaware978.service
UAT_USER=dump978
UAT_PORT=30978
UAT_JSON_DIR=/run/skyaware978
RECONNECT_S=30
# After the rtl-sdr package's own rules, which set the node's group and mode.
UDEV_RULE=/etc/udev/rules.d/90-adsb-uat-owner.rules
USB_NODES=/dev/bus/usb
TAR1090_DEFAULT=/etc/default/tar1090
TAR1090_RUN=/run/tar1090
TAR1090_URL_978=FILE://$UAT_JSON_DIR/aircraft.json
READSB_DEFAULT=/etc/default/readsb

# The -dev and Soapy packages are those the stationary rig took on 2026-12-23 (its apt log), less
# soapysdr-tools, which was for testing by hand. The module is what lets SoapySDR open an RTL-SDR;
# it is loaded at run time, so the build passes without it. The rest are the build's own tools.
UAT_PKGS=(git ca-certificates gcc g++ make libc6-dev
  libboost-program-options-dev libboost-regex-dev libboost-filesystem-dev
  libsoapysdr-dev soapysdr-module-rtlsdr iproute2)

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

pkg_installed() {
  local s
  s=$(dpkg-query -W -f='${Status}' "$1" 2>/dev/null) || return 1
  [[ $s == "install ok installed" ]]
}

# apt_ensure <pkg>...: install whichever are missing, touching no network when none is.
# --no-install-recommends, as on the stationary rig (its apt log, 2026-12-23).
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
  run env DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends "${missing[@]}"
}

# --- which stick (dongles.uat) ------------------------------------------------------

# choose_uat: set UAT_SERIAL, "" for no 978 with UAT_WHY saying why, and UAT_DEV, the stick's
# sysfs name, "" when it is not in. ⛔ Only a serial that passed uat_serial_usable gets into
# UAT_SERIAL, and nothing else from station.yml reaches a unit, a udev rule or a command here.
# READSB_NODE is the node of the stick with that serial when it is readsb that has it open, else "".
UAT_SERIAL=
UAT_WHY=
UAT_DEV=
READSB_NODE=
choose_uat() {
  local rc=0 v adsb n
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
  adsb=$(read_dongles adsb) || rc=$?
  case $rc in
    0|3|4) ;;
    *) die "could not read dongles.adsb from station.yml (exit $rc): see above" ;;
  esac
  if [[ $adsb == "$v" ]]; then
    UAT_WHY="station.yml gives dongles.uat and dongles.adsb the same serial, $v"
    warn "$UAT_WHY, so there is no 978: the stick stays the 1090 radio's. Give the 978 stick a serial of its own with rtl_eeprom -s and set dongles.uat to it"
    return 0
  fi
  if uat_serial_clashes "$v" "$adsb"; then
    UAT_WHY="station.yml's dongles.uat, $v, starts or ends with dongles.adsb, $(printable "$adsb")"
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

# --- the build ----------------------------------------------------------------------

# source_version: "v" and the version in the checkout's debian/changelog, as "v11.1", the name of
# the tag. A fetch of one commit brings no tag for git describe. The pattern lets nothing through
# that make's shell would read as more than a word.
source_version() {
  local v
  v=$(sed -nE '1s/^dump978-fa \(([0-9][0-9A-Za-z.+-]*)\) .*$/\1/p' "$DUMP978_SRC/debian/changelog") || v=
  [[ -n $v ]] || return 1
  printf 'v%s\n' "$v"
}

dump978_is_current() {
  local b
  [[ -f $DUMP978_STAMP ]] || return 1
  [[ $(stamp_field "$DUMP978_STAMP" sha) == "$DUMP978_PIN" ]] || return 1
  [[ $(stamp_field "$DUMP978_STAMP" recipe) == "$DUMP978_RECIPE" ]] || return 1
  for b in "${DUMP978_TARGETS[@]}"; do
    [[ -x $BIN_DIR/$b ]] || return 1
    [[ $(stamp_field "$DUMP978_STAMP" "sha256-$b") == "$(sha256_of "$BIN_DIR/$b")" ]] || return 1
  done
}

build_dump978() {
  local ver jobs b new
  if dump978_is_current; then
    log "dump978 at the pin, with this recipe, is installed (the stamp and both hashes agree); no build"
    return 0
  fi
  git_at_pin "$DUMP978_REPO" "$DUMP978_PIN" "$DUMP978_SRC"
  ver=$(source_version) || die "no version in the first line of $DUMP978_SRC/debian/changelog"
  jobs=$(($(nproc) - 1))
  ((jobs > 0)) || jobs=1
  log "building dump978 $ver at $DUMP978_PIN (skyaware978 alone took 41 s on a Pi 5)"
  run make -C "$DUMP978_SRC" -j"$jobs" "VERSION=$ver" "${DUMP978_TARGETS[@]}"
  printf 'sha %s\nrecipe %s\nversion %s\n' "$DUMP978_PIN" "$DUMP978_RECIPE" "$ver" >"$WORK/stamp"
  for b in "${DUMP978_TARGETS[@]}"; do
    [[ -x $DUMP978_SRC/$b ]] || die "the build produced no $DUMP978_SRC/$b"
    printf 'sha256-%s %s\n' "$b" "$(sha256_of "$DUMP978_SRC/$b")" >>"$WORK/stamp"
  done
  for b in "${DUMP978_TARGETS[@]}"; do
    # A rename, so a running program keeps its old inode.
    new=$BIN_DIR/.$b.new
    guard_path "$new"
    run install -m 0755 -o root -g root "$DUMP978_SRC/$b" "$new"
    run mv -f "$new" "$BIN_DIR/$b"
  done
  ensure_state_dir
  guard_path "$DUMP978_STAMP"
  printf 'built %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" >>"$WORK/stamp"
  run install -m 0644 -o root -g root "$WORK/stamp" "$DUMP978_STAMP"
}

# --- dump978's user and its stick -----------------------------------------------------

# ensure_uat_user: a system user of its own, in no supplementary group.
# ⛔ Never in plugdev: that group may open every RTL-SDR, the 1090 one included, and dump978 tries
#    every stick before it picks its own by serial (PLAN, "Its stick, by ownership").
ensure_uat_user() {
  local uid
  if getent passwd "$UAT_USER" >/dev/null; then
    uid=$(id -u "$UAT_USER")
    ((uid > 0 && uid < 1000)) \
      || die "a user $UAT_USER exists with uid $uid, not a system user, so it is not the one this step makes. Look at what it owns, remove it by hand (userdel $UAT_USER), then run this step again"
    log "user $UAT_USER exists"
  else
    run useradd --system --user-group --no-create-home --home-dir /nonexistent \
      --shell /usr/sbin/nologin "$UAT_USER"
  fi
  [[ $(id -gn "$UAT_USER") != plugdev ]] \
    || die "$UAT_USER's primary group is plugdev, which may open the 1090 stick; remove the user by hand (userdel $UAT_USER), then run this step again"
  if [[ $(id -G "$UAT_USER") != "$(id -g "$UAT_USER")" ]]; then
    log "$UAT_USER is in supplementary groups ($(id -nG "$UAT_USER")); taking it out of them"
    run usermod -G '' "$UAT_USER"
  fi
}

render_udev_rule() {
  uat_serial_usable "$UAT_SERIAL" || die "render_udev_rule ran without a usable serial"
  # The serial's pattern has none of udev's glob characters (* ? [ |), so it matches itself alone.
  cat >"$WORK/uat.rules" <<EOF
# Rendered by setup/steps/12-uat-decoder.sh. Do not edit; re-run the step.
# The 978 stick's node is $UAT_USER's. Its group and mode stay the rtl-sdr rules' (plugdev, 0660).
SUBSYSTEM=="usb", ENV{DEVTYPE}=="usb_device", ATTR{idVendor}=="0bda", ATTR{idProduct}=="2832|2838", ATTR{serial}=="$UAT_SERIAL", OWNER="$UAT_USER"
EOF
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

# is_uat_node <node>: it is, at this moment, the node of a stick with the serial UAT_SERIAL.
is_uat_node() {
  local i
  if [[ -z $UAT_SERIAL ]]; then return 1; fi
  scan_sticks
  for i in "${!STICK_DEVS[@]}"; do
    if [[ ${STICK_SERIALS[i]} == "$UAT_SERIAL" && $(usb_node "${STICK_DEVS[i]}") == "$1" ]]; then return 0; fi
  done
  return 1
}

# give_back_nodes <node to keep, or "">: every USB node dump978 owns, but that one, is root's
# again. A udev trigger does not do it: with no rule setting an owner, udev left the node's owner
# as it was (seen on the stationary rig, 2026-12-24, PLAN's check 13), so the node would stay dump978's
# until a replug or a reboot. A node dump978 does not own is not touched; group and mode never are.
# Nor is READSB_NODE: readsb opens it by its group, so its owner does not matter to readsb. Nor is
# the 978 stick's node when it has come back under another number since the caller looked.
give_back_nodes() {
  local keep=$1 uid node
  uid=$(id -u "$UAT_USER" 2>/dev/null) || return 0
  while IFS= read -r -d '' node; do
    if [[ $node == "$keep" || $node == "$READSB_NODE" ]] || is_uat_node "$node"; then continue; fi
    # An unplugged stick's node goes away, which is no failure.
    run chown -- root "$node" || [[ ! -e $node ]] || die "could not give $node back to root"
  done < <(find "$USB_NODES" ! -type d -uid "$uid" -print0 2>/dev/null)
}

# install_udev_rule: the rule for this serial, in force on the stick if it is in.
# The order when the rule changes, as it does when dongles.uat names another stick:
#   1. dump978-fa stops. chown does not close a file already open, so a running one would keep the
#      old stick, and Restart= could open it again before step 4.
#   2. the rule is replaced and udev reloaded, before the chown: under the old rule, any udev event
#      for the old stick would hand it straight back to dump978.
#   3. USB is looked at again, now that a stick plugged in from here on gets its owner from the rule,
#      and that one stick is triggered, never the 1090 one: udevadm takes the device given and those
#      under it, which for a stick are its own interfaces.
#   4. every other node dump978 still owns goes back to root.
# If readsb turns out to have the stick at step 3, UAT_SERIAL is "" on return and no node was touched.
install_udev_rule() {
  local node='' uid sys
  render_udev_rule
  if ! cmp -s "$WORK/uat.rules" "$UDEV_RULE"; then stop_if_running "$DUMP978_UNIT"; fi
  install_if_changed "$WORK/uat.rules" "$UDEV_RULE" 0644 root:root
  if ((CHANGED)); then run udevadm control --reload; fi
  find_uat_stick
  leave_readsbs_stick
  if [[ -z $UAT_SERIAL ]]; then return 0; fi
  if [[ -n $UAT_DEV ]]; then
    # A stick dropping off the bus here is no failure: the rule meets it when it comes back. The
    # verify judges the owner of a node that is there. ⛔ udevadm runs only with a device to name:
    # with none it would trigger every device, the 1090 stick among them.
    if node=$(usb_node "$UAT_DEV") && sys=$(realpath -e -- "$USB_DEVICES/$UAT_DEV"); then
      uid=$(id -u "$UAT_USER")
      if ((CHANGED)) || [[ $(stat -c %u -- "$node" 2>/dev/null) != "$uid" ]]; then
        run udevadm trigger --action=change --settle "$sys" || warn "udevadm could not trigger the 978 stick at $sys; did it drop off USB?"
      fi
    else
      warn "the 978 stick at $UAT_DEV dropped off USB while it was being set up"
      node=''
      UAT_DEV=
    fi
  fi
  give_back_nodes "$node"
}

# --- the units ------------------------------------------------------------------------

# common_sandbox: the directives both units have (PLAN, "The units"). No MemoryMax=: the rig's
# kernel runs with cgroup_disable=memory, so it would limit nothing. OOMScoreAdjust= needs no
# memory controller: when the box runs out, the kernel takes 978 before readsb.
common_sandbox() {
  cat <<'EOF'
OOMScoreAdjust=500
NoNewPrivileges=yes
CapabilityBoundingSet=
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes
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
IPAddressDeny=any
IPAddressAllow=localhost
EOF
}

render_units() {
  uat_serial_usable "$UAT_SERIAL" || die "render_units ran without a usable serial"
  {
    cat <<EOF
# Rendered by setup/steps/12-uat-decoder.sh. Do not edit; re-run the step.
[Unit]
Description=978 UAT decoder (dump978-fa), raw messages on 127.0.0.1:$UAT_PORT
Documentation=https://github.com/flightaware/dump978
# No ordering against readsb.service: neither waits for the other, and what keeps this off the
# 1090 stick is the stick's owner, not the order of starting.
StartLimitIntervalSec=0

[Service]
User=$UAT_USER
Group=$UAT_USER
ExecStart=$BIN_DIR/dump978-fa --sdr driver=rtlsdr,serial=$UAT_SERIAL --format CS8 --raw-port 127.0.0.1:$UAT_PORT
# readsb's backoff: every restart closes and re-opens the stick.
Restart=always
RestartSec=15
RestartSteps=5
RestartMaxDelaySec=2min
# dump978-fa exits 1 on SIGTERM, so without this an ordinary systemctl stop leaves the unit failed.
# A stick that is missing or refused exits 2, which still reads as a failure. The cost: any other
# exit 1 reads as clean, and Restart=always restarts it either way.
SuccessExitStatus=1
# journald multiplies the burst by 1 to 2.75 here, by the room left under the journal's 200M cap
# (read in systemd 257's source), so this is 60 lines in 5 minutes with the journal full and up to
# 165 with it empty. Inferred from the program's source, not counted: a start prints about 15 lines.
# The first 5 minutes without a stick have about 6 starts.
LogRateLimitIntervalSec=5min
LogRateLimitBurst=60
EOF
    common_sandbox
    cat <<'EOF'
# AF_NETLINK for libusb, which listens to udev.
RestrictAddressFamilies=AF_INET AF_UNIX AF_NETLINK
# USB nodes only, and the node's owner says which. PrivateDevices=yes would hide them all.
DevicePolicy=closed
DeviceAllow=char-usb_device rw

[Install]
WantedBy=multi-user.target
EOF
  } >"$WORK/$DUMP978_UNIT"
  {
    cat <<EOF
# Rendered by setup/steps/12-uat-decoder.sh. Do not edit; re-run the step.
[Unit]
Description=978 UAT aircraft for tar1090 (skyaware978), in $UAT_JSON_DIR
Documentation=https://github.com/flightaware/dump978
# No BindsTo=, which would leave this unit stopped after the other one crashes, and no PartOf=, which
# would restart it at every retry while the stick is out. It connects again by itself
# (--reconnect-interval, below).
After=$DUMP978_UNIT
StartLimitIntervalSec=0

[Service]
DynamicUser=yes
# ⛔ No --lat or --lon: 978 positions are absolute, and the rig's own must not reach a command line
#    or the journal.
# --reconnect-interval: a refused first connection and a dropped one are both tried again after this
# many seconds, by the same process (read in the pin's socket_input.cc). Without it the program
# exits, and with the 978 stick out it would be restarted all day. Meanwhile it goes on writing
# aircraft.json every second, with "now" moving: a position is left out once 60 s old and the
# aircraft after 5 to 6.5 minutes (skyaware_writer.cc, track.cc), so none stands still on the map,
# and tar1090 always has a file to copy; a missing one costs it a journal line a second.
ExecStart=$BIN_DIR/skyaware978 --connect 127.0.0.1:$UAT_PORT --reconnect-interval $RECONNECT_S --json-dir $UAT_JSON_DIR
# No SuccessExitStatus=: it has no signal handler, so a stop ends it by SIGTERM, which systemd
# counts as clean.
# The backoff is dump978-fa's, for an exit that is not about the connection.
Restart=always
RestartSec=15
RestartSteps=5
RestartMaxDelaySec=2min
# 0755, so that tar1090's user can read it. ⛔ No RuntimeDirectoryPreserve=: with DynamicUser= it
# would move the directory under /run/private, which only root can enter (inferred, not tried).
RuntimeDirectory=${UAT_JSON_DIR##*/}
RuntimeDirectoryMode=0755
UMask=0022
# It prints a DISCARD line for each message it judges too old, into the journal the 1090 chain
# shares. journald multiplies the burst by 1 to 2.75, as in $DUMP978_UNIT, so this passes 20 to 55
# lines in 5 minutes, at most about 16,000 a day. How many DISCARD lines normal running gives is not
# known. A failed try to connect prints 3 lines (read in its source), so 30 in 5 minutes.
LogRateLimitIntervalSec=5min
LogRateLimitBurst=20
PrivateDevices=yes
EOF
    common_sandbox
    cat <<'EOF'
RestrictAddressFamilies=AF_INET AF_UNIX

[Install]
WantedBy=multi-user.target
EOF
  } >"$WORK/$SKYAWARE_UNIT"
}

# restart_reason <unit> <binary>: print why the running process is stale, or nothing. Read from
# the process, so a run killed between an install and its restart is caught by the next one.
restart_reason() {
  local u=$1 bin=$2 pid exe etimes groups
  pid=$(systemctl show -p MainPID --value "$u" 2>/dev/null) || pid=0
  [[ $pid =~ ^[1-9][0-9]*$ ]] || return 0
  exe=$(readlink "/proc/$pid/exe" 2>/dev/null) || exe=
  if [[ $exe != "$bin" ]]; then
    echo "the running $u (PID $pid) is '${exe:-unreadable}', not the installed $bin"
    return 0
  fi
  etimes=$(ps -o etimes= -p "$pid" 2>/dev/null | tr -d ' ') || etimes=
  if [[ ! $etimes =~ ^[0-9]+$ ]]; then
    echo "cannot read how long $u (PID $pid) has run"
  elif (($(stat -c %Y "$UNIT_DIR/$u") > $(date +%s) - etimes)); then
    echo "$UNIT_DIR/$u changed after $u (PID $pid) started"
  elif [[ $u == "$DUMP978_UNIT" ]]; then
    groups=$(awk '/^Groups:/ { $1 = ""; print }' "/proc/$pid/status" 2>/dev/null | tr -d ' ') || groups=
    if [[ -n $groups && $groups != "$(id -g "$UAT_USER")" ]]; then
      echo "the running $u (PID $pid) has supplementary groups"
    fi
  fi
  return 0
}

# idle_reason <unit>: with the 978 stick in, print why a running unit is doing nothing for it, or
# nothing. Only the install asks: what the verify makes of it is verify_flow's.
idle_reason() {
  local u=$1 pid node holders out
  if [[ -z $UAT_DEV ]]; then return 0; fi
  pid=$(systemctl show -p MainPID --value "$u" 2>/dev/null) || pid=0
  [[ $pid =~ ^[1-9][0-9]*$ ]] || return 0
  if [[ $u == "$DUMP978_UNIT" ]]; then
    # After an unplug and a replug it can be active with the old node open, or none.
    node=$(usb_node "$UAT_DEV") || return 0
    holders=$(node_holders "$node")
    if [[ $holders != "$pid " ]]; then
      echo "the 978 stick's node $node is held by PID ${holders:-(none)}, not by $u (PID $pid)"
    fi
  else
    # ⚠️ At the pin, a line it cannot parse stays in its buffer across its own reconnects (read in
    #    socket_input.cc), so every later connection fails on that line. A restart clears it.
    out=$(ss -tnpH 2>/dev/null) || return 0
    if [[ -z $(connections_to_uat_port "$out" skyaware978 "$pid") ]]; then
      echo "$u (PID $pid) is not connected to port $UAT_PORT"
    fi
  fi
}

# try_unit start|restart <unit>: a failure is a warning. The stick may be why, and whether 978 flows
# is the verify's to say.
try_unit() {
  unit "$1" "$2" || warn "systemctl $1 $2 failed; systemd goes on trying by the unit's Restart="
}

# start_or_restart <unit> <binary>: running, on what is installed. With the 978 stick out, a
# dump978-fa already waiting between its retries is left to them.
start_or_restart() {
  local u=$1 bin=$2 state reason
  state=$(systemctl show -p ActiveState --value "$u" 2>/dev/null) || state=
  case $state in
    ''|inactive|failed)
      try_unit start "$u"
      return 0 ;;
    activating)
      if [[ -n $UAT_DEV ]]; then
        log "$u is waiting between restarts; starting it now"
        try_unit restart "$u"
        return 0
      fi ;;
  esac
  reason=$(restart_reason "$u" "$bin")
  if [[ -z $reason ]]; then reason=$(idle_reason "$u"); fi
  if [[ -n $reason ]]; then
    log "restarting $u: $reason"
    try_unit restart "$u"
  else
    log "$u is $state on the installed binary and unit; not restarted"
  fi
}

install_units() {
  local u changed=0
  render_units
  for u in "$DUMP978_UNIT" "$SKYAWARE_UNIT"; do
    install_if_changed "$WORK/$u" "$UNIT_DIR/$u" 0644 root:root
    if ((CHANGED)) || [[ $(systemctl show -p NeedDaemonReload --value "$u" 2>/dev/null) == yes ]]; then
      changed=1
    fi
  done
  if ((changed)); then run systemctl daemon-reload; fi
  for u in "$DUMP978_UNIT" "$SKYAWARE_UNIT"; do
    enabled_at_etc "$UNIT_DIR/$u" || unit reenable "$u"
  done
  start_or_restart "$DUMP978_UNIT" "$BIN_DIR/dump978-fa"
  start_or_restart "$SKYAWARE_UNIT" "$BIN_DIR/skyaware978"
}

# --- tar1090's two keys -----------------------------------------------------------------

# render_tar1090 yes|no: /etc/default/tar1090 as it should be, into $WORK/tar1090.default. Its
# ENABLE_978 and URL_978 lines are this step's and no other byte is; a comment naming a key is not
# a key. For "yes" a missing key is added at the end. For "no" only ENABLE_978 is set, and only
# where there is one: without it tar1090 shows no 978 anyway.
render_tar1090() {
  python3 - "$TAR1090_DEFAULT" "$1" "$TAR1090_URL_978" >"$WORK/tar1090.default" <<'PY'
import re, sys
path, enable, url = sys.argv[1:]
keys = {b"ENABLE_978": enable.encode()}
if enable == "yes":
    keys[b"URL_978"] = url.encode()
with open(path, "rb") as fh:
    lines = fh.read().splitlines(keepends=True)
seen = set()
for i, line in enumerate(lines):
    m = re.match(rb"[ \t]*([A-Za-z0-9_]+)[ \t]*=", line)
    if m and m.group(1) in keys:
        seen.add(m.group(1))
        end = b"\n" if line.endswith(b"\n") else b""
        lines[i] = m.group(1) + b"=" + keys[m.group(1)] + end
if enable == "yes":
    for key in keys:
        if key not in seen:
            if lines and not lines[-1].endswith(b"\n"):
                lines[-1] += b"\n"
            lines.append(key + b"=" + keys[key] + b"\n")
sys.stdout.buffer.write(b"".join(lines))
PY
}

# tar1090_env <key>: its value in the running tar1090's environment, which systemd filled from the
# file when tar1090 started. Returns 1 when tar1090 is not running or cannot be read.
tar1090_env() {
  local pid
  pid=$(systemctl show -p MainPID --value tar1090 2>/dev/null) || return 1
  [[ $pid =~ ^[1-9][0-9]*$ && -r /proc/$pid/environ ]] || return 1
  tr '\0' '\n' <"/proc/$pid/environ" | sed -n "s/^$1=//p"
}

# tar1090_current yes|no: the running tar1090 has the keys in force. For "no", one that is not
# running is current too: its next start reads the file.
tar1090_current() {
  local enable url
  enable=$(tar1090_env ENABLE_978) || { [[ $1 == no ]]; return; }
  url=$(tar1090_env URL_978) || url=
  if [[ $1 == yes ]]; then
    [[ $enable == yes && $url == "$TAR1090_URL_978" ]]
  else
    [[ $enable != yes ]]
  fi
}

# set_tar1090 yes|no: the keys in the file, and tar1090 restarted only when the values it is
# running on are not these, so a run that changes no line restarts nothing.
set_tar1090() {
  local owner mode
  if [[ ! -f $TAR1090_DEFAULT ]]; then
    [[ $1 == no ]] || die "$TAR1090_DEFAULT is missing: tar1090's installer writes it, in setup/steps/10-decoder.sh; run that step first"
    log "$TAR1090_DEFAULT does not exist: no 978 to turn off in tar1090"
    return 0
  fi
  render_tar1090 "$1" || die "could not read $TAR1090_DEFAULT; it was not changed"
  owner=$(stat -c '%U:%G' -- "$TAR1090_DEFAULT")
  mode=$(stat -c '%a' -- "$TAR1090_DEFAULT")
  install_if_changed "$WORK/tar1090.default" "$TAR1090_DEFAULT" "$mode" "$owner"
  if tar1090_current "$1"; then
    log "tar1090 already runs with 978 set to '$1'; not restarted"
  else
    unit restart tar1090.service
  fi
}

# --- install --------------------------------------------------------------------------

# is_ours <unit>: its file in /etc is one this step wrote, by the line render_units puts first. A
# unit of the same name from a package or a person is not this step's to stop or to judge.
is_ours() {
  [[ -f $UNIT_DIR/$1 && $(head -n1 -- "$UNIT_DIR/$1") == "# Rendered by setup/steps/12-uat-decoder.sh."* ]]
}

# remove_uat: no 978 on this rig. On one that never had it, every line below finds nothing to do.
# The programs, the packages, the user and the disabled unit files stay: none of them runs.
# The order is install_udev_rule's, for its reasons: the service, the rule, then the node.
remove_uat() {
  local u
  for u in "$SKYAWARE_UNIT" "$DUMP978_UNIT"; do
    if ! is_ours "$u"; then continue; fi
    stop_if_running "$u"
    if [[ -n $(enable_links "$u") ]]; then unit disable "$u"; fi
  done
  if [[ -e $UDEV_RULE ]]; then
    guard_path "$UDEV_RULE"
    run rm -f -- "$UDEV_RULE"
    run udevadm control --reload
  fi
  give_back_nodes ''
  set_tar1090 no
}

install_step() {
  if [[ -z $UAT_SERIAL ]]; then
    log "no 978 on this rig: $UAT_WHY"
    remove_uat
    return 0
  fi
  apt_ensure "${UAT_PKGS[@]}"
  build_dump978
  ensure_uat_user
  install_udev_rule
  if [[ -z $UAT_SERIAL ]]; then
    remove_uat
    return 0
  fi
  install_units
  set_tar1090 yes
}

# --- verify --------------------------------------------------------------------------------

json_now() {
  python3 - "$1" <<'PY' 2>/dev/null || true
import json, sys
with open(sys.argv[1]) as fh:
    print(json.load(fh)["now"])
PY
}

# wait_advancing <json file> <seconds>: its "now" is seen to grow within that time.
wait_advancing() {
  local f=$1 max=$2 i first='' v
  for ((i = 0; i <= max; i++)); do
    v=$(json_now "$f")
    if [[ -n $v && -z $first ]]; then
      first=$v
    elif [[ -n $v ]] && awk -v a="$first" -v b="$v" 'BEGIN { exit !(b > a) }'; then
      log "$f now: $first, then $v"
      return 0
    fi
    sleep 1
  done
  log "$f now: ${first:-(unreadable)}, and no later value in $max s"
  return 1
}

# as_user <user> <command>...: run it with exactly the ids and groups a login of that user has.
as_user() {
  local u=$1
  shift
  setpriv --reuid="$u" --regid="$(id -g "$u")" --init-groups "$@"
}

# node_holders <node>: the PIDs that have it open, sorted, on one line.
node_holders() {
  find /proc/[0-9]*/fd -maxdepth 1 -lname "$1" 2>/dev/null | cut -d/ -f3 | sort -un | tr '\n' ' ' || true
}

# listeners_on_uat_port <ss -ltnH output>: each local address listening on UAT_PORT.
listeners_on_uat_port() {
  awk -v p=":$UAT_PORT" 'substr($4, length($4) - length(p) + 1) == p { print $4 }' <<<"$1"
}

# connections_to_uat_port <ss -tnpH output> <program> <PID>: that program's connections to UAT_PORT,
# known by its name or its PID.
connections_to_uat_port() {
  awk -v p=":$UAT_PORT" -v name="(\"$2\"," -v pid="pid=$3," '
    substr($5, length($5) - length(p) + 1) == p && (index($0, name) || index($0, pid))' <<<"$1"
}

# show_journal <unit>: its last lines, for a failure. They can carry a stick's EEPROM strings,
# which are untrusted: no control character gets through.
show_journal() {
  log "the last lines of $1's journal (raw output follows)"
  { journalctl -u "$1" -n 15 -o cat --no-pager 2>/dev/null || true; } | LC_ALL=C tr -c '[:print:]\n' '?'
  echo "----"
}

# verify_readsb_apart: 978 has no way into the recording readsb. ⛔ Neither the file nor readsb's
# command line is printed.
verify_readsb_apart() {
  local pid out hits
  [[ -r $READSB_DEFAULT ]] || die "$READSB_DEFAULT is missing; run setup/steps/10-decoder.sh first"
  if grep -qF uat_in "$READSB_DEFAULT"; then
    die "$READSB_DEFAULT has uat_in: readsb would put 978 into the 1090 archive. Run setup/steps/10-decoder.sh, which rewrites the file"
  fi
  pid=$(systemctl show -p MainPID --value readsb 2>/dev/null) || pid=0
  if [[ $pid =~ ^[1-9][0-9]*$ ]] && grep -qaF uat_in "/proc/$pid/cmdline" 2>/dev/null; then
    die "the running readsb (PID $pid) was started with uat_in: it would put 978 into the 1090 archive. Run setup/steps/10-decoder.sh"
  fi
  out=$(ss -tnpH 2>&1) || die "ss -tnpH failed: $out"
  hits=$(connections_to_uat_port "$out" readsb "$pid")
  [[ -z $hits ]] || die "readsb is connected to port $UAT_PORT, dump978's: $hits. It would put 978 into the 1090 archive; check: systemctl cat readsb"
  pass "readsb has no 978 input: no uat_in in $READSB_DEFAULT or its command line, and no connection to port $UAT_PORT"
}

# verify_no_uat: nothing of this step's 978 runs, will start, or holds a stick.
verify_no_uat() {
  local u s uid node on
  for u in "$DUMP978_UNIT" "$SKYAWARE_UNIT"; do
    s=$(systemctl show -p ActiveState --value "$u" 2>/dev/null) || s=
    if ! is_ours "$u"; then
      on=no
      if [[ -n $(enable_links "$u") ]]; then on=yes; fi
      if [[ $on == yes || ! $s =~ ^(inactive|failed)?$ ]]; then
        warn "there is a $u this step did not write (state: ${s:-unknown}, enabled: $on). It is left alone and not judged; if it is not wanted, look at: systemctl cat $u"
      fi
      continue
    fi
    [[ -z $s || $s == inactive || $s == failed ]] || die "$u is $s, and there is no 978 on this rig ($UAT_WHY); run this step without --verify"
    [[ -z $(enable_links "$u") ]] || die "$u is still enabled, and there is no 978 on this rig ($UAT_WHY); run this step without --verify"
  done
  [[ ! -e $UDEV_RULE ]] || die "$UDEV_RULE still exists, and there is no 978 on this rig ($UAT_WHY); run this step without --verify"
  if uid=$(id -u "$UAT_USER" 2>/dev/null); then
    # But not the node readsb has open, which remove_uat leaves as it is.
    node=$(find "$USB_NODES" ! -type d -uid "$uid" ! -path "${READSB_NODE:-/}" -print -quit 2>/dev/null) || node=
    [[ -z $node ]] || die "$node is still owned by $UAT_USER; run this step without --verify"
  fi
  tar1090_current no || die "tar1090 is running with ENABLE_978=yes; run this step without --verify"
  pass "no 978 on this rig ($UAT_WHY): this step's units are absent or stopped and disabled, no udev rule or USB node is $UAT_USER's, and tar1090 shows no 978"
}

# judge_node <sysfs name>: what is wrong with who may open this one stick, now. Sets NODE, its device
# node or "", NODE_FAULT, or "" when nothing is, and NODE_OPEN to 1 when the fault is that dump978
# may open a stick that is not the 978 one.
NODE=
NODE_FAULT=
NODE_OPEN=0
judge_node() {
  local d=$1 st
  NODE_FAULT=
  NODE_OPEN=0
  NODE=$(usb_node "$d") || { NODE_FAULT="sysfs gives no bus and device number for the stick $d"; return 0; }
  st=$(stat -c '%U:%G %a' -- "$NODE") || { NODE_FAULT="could not read the owner of $NODE, the stick $d"; return 0; }
  log "stick $d: $NODE is $st"
  if [[ $d != "$UAT_DEV" ]]; then
    if as_user "$UAT_USER" test -r "$NODE" || as_user "$UAT_USER" test -w "$NODE"; then
      NODE_OPEN=1
      NODE_FAULT="$UAT_USER may open $NODE ($st), a stick that is not the 978 one, so it could take the 1090 stick from readsb. Run this step without --verify; if it stays, check which udev rule sets that node's owner and mode"
    fi
  elif [[ ${st%%:*} != "$UAT_USER" ]]; then
    NODE_FAULT="the 978 stick's node $NODE is owned by ${st%%:*}, not $UAT_USER: the udev rule $UDEV_RULE did not take; run this step without --verify, or replug the stick"
  elif ! as_user "$UAT_USER" test -r "$NODE" -a -w "$NODE"; then
    NODE_FAULT="$UAT_USER owns $NODE and still may not open it ($st)"
  fi
}

# verify_sticks: dump978 can open its own stick's node and no other's. Asked of the kernel with
# access(2), as that user with its real groups, which opens no stick. The first test is the
# control: if a command cannot be run as the user at all, "refused" below would mean nothing.
#
# A stick can leave USB, or come back under another number, between the scan and the check, and udev
# sets a new node's owner a moment after it appears. So a fault is looked at again, a second apart,
# with a new scan each time, for at most STICK_LOOKS looks:
#   - the same fault-bearing node on STICK_STABLE looks running is a real fault, and fails the step;
#   - the 978 stick missing from STICK_GONE looks running is unplugged: UAT_DEV is "" on return;
#   - another stick that is gone is not checked, and if dump978 could open it when it was last seen,
#     that is a warning and no pass;
#   - a 978 stick still coming and going at the last look is a warning. dump978 being able to open
#     another stick at the last look fails the step, however few looks have seen it.
STICK_LOOKS=10
STICK_STABLE=5
STICK_GONE=3
verify_sticks() {
  local i n d key others gone=0 had=$UAT_DEV first open faults left
  local -A before=() now=() was_open=()
  as_user "$UAT_USER" test -w /dev/null || die "could not run a command as $UAT_USER, so what it may open cannot be checked"
  first=("${STICK_DEVS[@]}")
  for ((i = 1; i <= STICK_LOOKS; i++)); do
    others=0
    open=
    faults=
    now=()
    for d in "${STICK_DEVS[@]}"; do
      judge_node "$d"
      if [[ $d != "$UAT_DEV" ]]; then others=$((others + 1)); fi
      if ((NODE_OPEN)); then was_open[$d]=$NODE_FAULT; fi
      if [[ -z $NODE_FAULT ]]; then
        was_open[$d]=
        continue
      fi
      key="$d $NODE"
      n=$((${before[$key]:-0} + 1))
      now[$key]=$n
      if ((n >= STICK_STABLE)); then die "$NODE_FAULT"; fi
      if ((NODE_OPEN)); then open=$NODE_FAULT; fi
      faults+="${faults:+; }$NODE_FAULT"
    done
    if [[ -n $had && -z $UAT_DEV ]]; then
      gone=$((gone + 1))
      if ((gone < STICK_GONE)); then faults+="${faults:+; }the 978 stick is not on USB"; fi
    else
      gone=0
    fi
    if [[ -z $faults ]]; then break; fi
    if ((i == STICK_LOOKS)); then break; fi
    log "look $i of at most $STICK_LOOKS, looking again in 1 s: $faults"
    before=()
    for key in "${!now[@]}"; do before[$key]=${now[$key]}; done
    sleep 1
    find_uat_stick
  done
  for d in "${first[@]}"; do
    if [[ $d != "$had" && " ${STICK_DEVS[*]} " != *" $d "* ]]; then log "the stick $d left USB during the check, so it was not checked"; fi
  done
  left=
  for d in "${!was_open[@]}"; do
    if [[ -n ${was_open[$d]} && " ${STICK_DEVS[*]} " != *" $d "* ]]; then left+="${left:+; }${was_open[$d]}"; fi
  done
  if [[ -n $left ]]; then
    warn "A STICK LEFT USB, AND WHEN IT WAS LAST SEEN: $left. udev may not have set that node's mode yet. The step passes all the same; plug the stick in and run this step again to check it"
  fi
  if [[ -z $faults ]]; then
    if [[ -n $left ]]; then return 0; fi
    pass "$UAT_USER may open no stick but the 978 one ($others other(s) in, each refused)"
    return 0
  fi
  [[ -z $open ]] || die "$open"
  warn "A STICK KEEPS DROPPING OFF USB AND COMING BACK, so who may open it could not be settled in $STICK_LOOKS looks (sticks in: $(sticks_text)): $faults. The step passes all the same. Check its plug, its cable and the hub's power"
}

# flow_fault <text>: one more thing that keeps 978 from flowing.
FLOW_PROBLEM=
flow_fault() {
  FLOW_PROBLEM+="${FLOW_PROBLEM:+; }$1"
}

# verify_flow: with the stick in, 978 flows from the stick to tar1090. Returns 1, with FLOW_PROBLEM
# naming every check that failed. Every check that a stick which is in but not working would fail is
# here, and no config or access check is.
# ⛔ No aircraft is not a failure: a quarter of a day's ten-minute rows had none (37 of 145, on the
#    stationary rig, 2026-12-24).
verify_flow() {
  local node pid=0 holders='' listen='' out i sky conn='' wait=$((RECONNECT_S + 10))
  FLOW_PROBLEM=
  node=$(usb_node "$UAT_DEV") || node=
  for ((i = 0; i < 30; i++)); do
    pid=$(systemctl show -p MainPID --value "$DUMP978_UNIT" 2>/dev/null) || pid=0
    if [[ -n $node ]]; then holders=$(node_holders "$node"); fi
    out=$(ss -ltnH 2>&1) || die "ss -ltnH failed: $out"
    listen=$(listeners_on_uat_port "$out")
    if [[ $pid != 0 && $holders == "$pid " && -n $listen ]]; then break; fi
    sleep 1
  done
  log "${node:-the 978 stick (no node)} is held by PID ${holders:-(none)}; $DUMP978_UNIT's MainPID is $pid; listening on port $UAT_PORT: ${listen:-(none)}"
  if [[ $pid == 0 || $holders != "$pid " ]]; then
    flow_fault "$DUMP978_UNIT (PID $pid) is not the one process holding the 978 stick, which is held by PID ${holders:-(none)}"
  fi
  if [[ -z $listen ]]; then flow_fault "nothing listens on port $UAT_PORT"; fi
  if [[ -n $FLOW_PROBLEM ]]; then
    show_journal "$DUMP978_UNIT"
    wait=1    # with nothing to connect to, one look is enough
  else
    pass "$DUMP978_UNIT holds the stick with the serial $UAT_SERIAL, and listens on port $UAT_PORT"
  fi

  # skyaware978 writes its file connected or not, so the file alone does not show that 978 reaches it.
  for ((i = 0; i < wait; i++)); do
    sky=$(systemctl show -p MainPID --value "$SKYAWARE_UNIT" 2>/dev/null) || sky=0
    out=$(ss -tnpH 2>&1) || die "ss -tnpH failed: $out"
    conn=$(connections_to_uat_port "$out" skyaware978 "$sky")
    if [[ -n $conn ]]; then break; fi
    sleep 1
  done
  if [[ -z $conn ]]; then flow_fault "$SKYAWARE_UNIT is not connected to port $UAT_PORT"; fi
  wait=40
  if ! wait_advancing "$UAT_JSON_DIR/aircraft.json" "$wait"; then
    show_journal "$SKYAWARE_UNIT"
    flow_fault "$UAT_JSON_DIR/aircraft.json is not advancing"
    wait=3    # its copy cannot advance either
  fi
  # tar1090 copies it every second into its own directory, which the page reads.
  if ! wait_advancing "$TAR1090_RUN/978.json" "$wait"; then
    flow_fault "tar1090's copy, $TAR1090_RUN/978.json, is not advancing (journalctl -u tar1090 -n 20)"
  fi
  [[ -z $FLOW_PROBLEM ]] || return 1
  pass "$SKYAWARE_UNIT is connected, $UAT_JSON_DIR/aircraft.json is advancing, and tar1090 picks it up"
}

# verify_loopback: dump978's port is open to this machine alone. It may be closed: dump978-fa opens
# it before it looks for the stick, so with the stick out it is there only for a moment.
verify_loopback() {
  local out
  out=$(ss -ltnH 2>&1) || die "ss -ltnH failed: $out"
  out=$(listeners_on_uat_port "$out")
  [[ -z $out || $out == "127.0.0.1:$UAT_PORT" ]] || die "port $UAT_PORT listens on more than 127.0.0.1: $out; check: ss -ltnp"
  pass "port $UAT_PORT is open on no address but 127.0.0.1 (now: ${out:-closed})"
}

# verify_programs: what runs is what is installed, and tar1090's user may read skyaware978's file. A
# program that is not running, or a file that is not there, is verify_flow's to report.
verify_programs() {
  local user u reason i
  user=$(systemctl show -p User --value tar1090 2>/dev/null) || user=
  [[ -n $user ]] || die "tar1090's unit names no User=, so who reads the 978 file cannot be checked; check: systemctl cat tar1090"
  # The second test is for a skyaware978 that stopped in between: systemd removes its directory.
  as_user "$user" cat -- "$UAT_JSON_DIR/aircraft.json" >/dev/null 2>&1 || [[ ! -e $UAT_JSON_DIR/aircraft.json ]] \
    || die "tar1090's user $user cannot read $UAT_JSON_DIR/aircraft.json"
  for u in "$DUMP978_UNIT:dump978-fa" "$SKYAWARE_UNIT:skyaware978"; do
    # Asked again for 5 s: a program that keeps restarting can be caught before its exec, when its
    # process is still systemd's.
    for ((i = 0; i < 5; i++)); do
      reason=$(restart_reason "${u%:*}" "$BIN_DIR/${u#*:}")
      if [[ -z $reason ]]; then break; fi
      sleep 1
    done
    [[ -z $reason ]] || die "$reason; run this step without --verify, which restarts it"
  done
  pass "neither program runs an old binary or an old unit, and nothing keeps tar1090's user from $UAT_JSON_DIR/aircraft.json"
}

verify() {
  local u frag out gid i
  if [[ -z $UAT_SERIAL ]]; then
    verify_no_uat
    return 0
  fi
  # The stick may have been plugged in or pulled since the install looked.
  find_uat_stick
  dump978_is_current || die "$BIN_DIR/dump978-fa and $BIN_DIR/skyaware978 are not this pin's build ($DUMP978_STAMP and their hashes do not agree); run this step without --verify"
  pass "dump978-fa and skyaware978 are $(stamp_field "$DUMP978_STAMP" version), built at $DUMP978_PIN"

  verify_units "the two 978 units" "$UNIT_DIR/$DUMP978_UNIT" "$UNIT_DIR/$SKYAWARE_UNIT"
  for u in "$DUMP978_UNIT" "$SKYAWARE_UNIT"; do
    frag=$(systemctl show -p FragmentPath --value "$u" 2>&1) || true
    [[ $frag == "$UNIT_DIR/$u" ]] || die "systemd loads $u from '$frag', not $UNIT_DIR/$u; run this step without --verify"
    enabled_at_etc "$UNIT_DIR/$u" || die "$u is not enabled; run this step without --verify"
  done
  pass "both units are loaded and enabled"

  gid=$(id -g "$UAT_USER") || die "there is no user $UAT_USER; run this step without --verify"
  out=$(id -nG "$UAT_USER")
  log "$UAT_USER's groups: $out"
  [[ $(id -G "$UAT_USER") == "$gid" && $out != plugdev ]] || die "$UAT_USER must be in no group but its own, and never plugdev, which may open the 1090 stick; run this step without --verify"
  pass "$UAT_USER is in no supplementary group"

  verify_sticks
  # Polled: just after a restart, the main process is not tar1090 yet.
  for ((i = 0; i < 10; i++)); do
    if tar1090_current yes; then break; fi
    sleep 1
  done
  tar1090_current yes || die "tar1090 is not running with ENABLE_978=yes and URL_978=$TAR1090_URL_978; run this step without --verify"
  pass "tar1090 runs with 978 on, from $TAR1090_URL_978"
  verify_readsb_apart
  if [[ -n $UAT_DEV ]]; then
    # Ruled 2026-12-25: a warning, by hand and under update.sh alike.
    verify_flow || warn "978 IS SET UP BUT NOT FLOWING, with its stick in: $FLOW_PROBLEM. The step passes all the same, and the 1090 chain is apart from this. Try replugging the 978 stick, then run this step again; see: journalctl -u $DUMP978_UNIT -u $SKYAWARE_UNIT -n 50"
    verify_loopback
    verify_programs
  else
    verify_loopback
    warn "978 IS SET UP BUT RECEIVES NOTHING: the stick with the serial $UAT_SERIAL is not plugged in. Nothing about reception was checked"
  fi
}

choose_uat
if ((VERIFY_ONLY == 0)); then
  install_step
fi
verify
