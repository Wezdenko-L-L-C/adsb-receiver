#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
#
# 00-drivers: the RTL-SDR library and tools, from apt, and a modprobe blacklist
# for the kernel's DVB-T driver. BUILD.md §4 and §8 step 0.
#
# Shared by both rigs, so it asserts no role. It reads station.yml for one thing, which stick is the
# 978 one, and needs no station.yml: on a first build it runs before 05-config has installed it.
#
#   setup/steps/00-drivers.sh            install, then verify
#   setup/steps/00-drivers.sh --verify   verify only
#
# The package half encodes what ran on the portable rig on 2026-10-03 (PLAN
# §9j): `apt install rtl-sdr` on Raspberry Pi OS trixie. The blacklist was
# added on 2026-10-05 (below).
#
# ℹ️ The verify judges every RTL2832U stick on USB (until 2026-12-24, only the
#    first one sysfs lists), and one that fails fails the step. The one exception is
#    the 978 stick (station.yml's dongles.uat): what is wrong with it is a warning
#    here, and 12-uat-decoder judges who may open it, which can fail that step
#    (docs/RULINGS.md, 2026-12-25). Which stick readsb opens is 10-decoder's: it
#    selects the 1090 stick by its serial (station.yml's dongles.adsb) and
#    checks the one opened.
#
# ℹ️ Until 2026-10-05: no modprobe blacklist. The package installs none, and the kernel's
#    dvb_usb_rtl28xxu does claim the stick, but librtlsdr prints "Detached
#    kernel driver" and opens it anyway. It detaches the driver itself.
#    Corrected 2026-10-05: it also re-attaches the driver on every close. On 2026-10-04 rtl_test
#    hung a counterfeit stick, the DVB driver re-probed it, a USB reset storm followed and the Pi
#    4's whole hub (usb 1-1) dropped. So this step now blacklists the module (install_blacklist).
#
# ⚠️ A rollback by update.sh does not remove the blacklist file: rollback does not undo creation
#    inside an existing step. The install manifest that would let it is not built; its ruled
#    place is before the 🏠 remote stationary's deploy (PLAN §9f; ruling A in PLAN §9h). A
#    blacklist left behind is harmless: nothing on the rig uses the DVB driver.

set -euo pipefail
# shellcheck source=setup/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/../lib.sh"

parse_args "$@"
require_root "$@"

install_drivers() {
  if dpkg-query -W -f='${Status}' rtl-sdr 2>/dev/null | grep -q 'install ok installed'; then
    log "rtl-sdr is already installed; nothing to do"
    return 0
  fi
  # Only on this path: a fresh image may have stale or empty package lists.
  run apt-get update
  run apt-get install -y rtl-sdr

  # ⚠️ A stick plugged in before the udev rules existed keeps root-only
  #    permissions (`usb_open error -3` on 2026-10-03; a replug fixed it).
  #    Reloading and re-triggering should apply the new rules without a
  #    replug. That is an inference; it has not been seen working on the Pi.
  run udevadm control --reload-rules
  run udevadm trigger --subsystem-match=usb
  # trigger returns before udev has applied the rules; verify stats the node next.
  run udevadm settle --timeout=10
}

# --- the DVB driver blacklist ----------------------------------------------------

BLACKLIST=/etc/modprobe.d/adsb-receiver-rtlsdr.conf
DVB_MODULE=dvb_usb_rtl28xxu

dvb_module_loaded() { [[ -d /sys/module/$DVB_MODULE ]]; }

render_blacklist() {
  cat <<EOF
# Rendered by setup/steps/00-drivers.sh. Do not edit; re-run the step.
# The DVB-T driver claims the RTL-SDR at boot and re-binds it whenever librtlsdr lets go; nothing here uses it.
blacklist $DVB_MODULE
EOF
}

# Render, diff, install. The blacklist only stops the module loading; while it
# is loaded, the kernel re-binds the stick every time librtlsdr closes it, and
# every re-bind is a probe. So whenever the module is loaded, on every run, a
# reboot is recorded (need_reboot writes a reason once; calling it each run
# also tells a bootstrap re-run in the same boot). It is never unloaded here.
# On the portable rig (checked 2026-10-05) the initramfs does not carry the
# module and it loads from the root filesystem, so the next boot applies the
# blacklist with no initramfs rebuild.
install_blacklist() {
  local tmp
  guard_path "$BLACKLIST"
  tmp=$(mktemp)
  render_blacklist >"$tmp"
  if [[ -f $BLACKLIST ]] && cmp -s "$tmp" "$BLACKLIST" \
     && [[ $(stat -c '%U:%G %a' "$BLACKLIST") == "root:root 644" ]]; then
    log "$BLACKLIST is unchanged"
  else
    run install -m 0644 -o root -g root "$tmp" "$BLACKLIST"
    log "$BLACKLIST written"
  fi
  rm -f "$tmp"

  if dvb_module_loaded; then
    need_reboot "$DVB_MODULE is loaded; the blacklist takes effect at the next boot"
  fi
}

# --- verify --------------------------------------------------------------------

# ⛔ No verify opens the stick; readsb is the only opener. While the DVB module
#    is loaded, every close by librtlsdr is a kernel re-probe of the stick (the
#    2026-10-04 hub drop followed one); readsb opens it once and holds it. So
#    this verify reads sysfs and /dev only, and 10-decoder's verify reads
#    readsb's own open (tuner, V4, the counterfeit table) from its journal.

# sysfs_str <dir> <attr>: the attribute's text, or "(none)". Anyone can program an EEPROM, so the
# text is untrusted: every byte that is not printable ASCII, a newline included, prints as "?".
# Spaces stay.
sysfs_str() {
  local LC_ALL=C
  local s
  s=$(cat "$1/$2" 2>/dev/null) || s=
  s=${s//[^[:print:]]/?}
  printf '%s\n' "${s:-(none)}"
}

# judge_stick <sysfs dir>: one stick's checks. Sets STICK_PROBLEM to what is
# wrong with it, or "", rather than dying, so every stick is judged and printed.
STICK_PROBLEM=
judge_stick() {
  local dev=$1 node perm bus devnum i
  STICK_PROBLEM=

  # The EEPROM strings, read from sysfs without opening the stick. Printed,
  # not judged: the counterfeit table is in 10-decoder's verify.
  log "EEPROM strings from sysfs, read without opening the stick (unprintable characters shown as ?): manufacturer: $(sysfs_str "$dev" manufacturer) | product: $(sysfs_str "$dev" product) | serial: $(sysfs_str "$dev" serial)"

  # The udev rule's effect on the node: root-only was the 2026-10-03 failure
  # (usb_open error -3). The packaged rule gives root:plugdev 0660 (seen on
  # the portable rig, 2026-10-05). Retried up to 5 times, 1 s apart, so a
  # verify right after a replug or a trigger does not beat udev to the node.
  # cat, not $(<file): on bash 5.2 a $(<file) that cannot open its file ends
  # the script under set -e before the || runs.
  bus=$(cat "$dev/busnum") \
    || { STICK_PROBLEM="$dev/busnum vanished while reading it; is the stick dropping off the bus?"; return 0; }
  devnum=$(cat "$dev/devnum") \
    || { STICK_PROBLEM="$dev/devnum vanished while reading it; is the stick dropping off the bus?"; return 0; }
  node=$(printf '/dev/bus/usb/%03d/%03d' "$((10#$bus))" "$((10#$devnum))")
  for ((i = 0; i <= 5; i++)); do
    perm=$(stat -c '%G %a' "$node" 2>&1) || true
    log "stat -c '%G %a' $node: $perm"
    [[ $perm == "plugdev 660" ]] && break
    if ((i < 5)); then
      log "not yet plugdev 660; waiting 1 s for udev ($((i + 1))/5)"
      sleep 1
    fi
  done
  if [[ $perm != "plugdev 660" ]]; then
    STICK_PROBLEM="$node is '$perm', not 'plugdev 660': the udev rule has not applied. Replug the stick, or run: udevadm trigger --subsystem-match=usb"
    return 0
  fi
  pass "$node is group plugdev, mode 660"
}

# uat_only_serial: print the serial of the 978 stick, or nothing when no one stick is known to be
# that: station.yml is missing or cannot be read, dongles.uat is not a usable serial or clashes with
# dongles.adsb, or it is not on exactly one of the sticks scan_sticks found. It never fails,
# and prints no error: what station.yml should say is 05-config's and 12-uat-decoder's to judge.
uat_only_serial() {
  local uat adsb rc=0
  station_file >/dev/null || return 0
  uat=$(read_dongles uat 2>/dev/null) || return 0
  uat_serial_usable "$uat" || return 0
  adsb=$(read_dongles adsb 2>/dev/null) || rc=$?
  case $rc in
    0|3|4) ;;      # 3 and 4: no 1090 serial is set (read_dongles)
    *) return 0 ;;
  esac
  if uat_serial_clashes "$uat" "$adsb"; then return 0; fi
  if [[ $(count_serial "$uat") == 1 ]]; then printf '%s\n' "$uat"; fi
}

verify() {
  # 1. The package's effect: its tools are on PATH.
  local t
  for t in rtl_test rtl_eeprom; do
    command -v "$t" >/dev/null || die "$t is not on PATH; run this step without --verify"
  done
  pass "rtl_test and rtl_eeprom are on PATH"

  # 2. The sticks, from sysfs. Install tier, like the archive drive: no stick fails.
  local i d uat problems=''
  scan_sticks
  ((${#STICK_DEVS[@]} > 0)) || die "no RTL-SDR (0bda:2838 or 0bda:2832) on USB; is the stick plugged in?"
  log "RTL2832U devices on USB, from sysfs (raw): ${STICK_DEVS[*]/#/"$USB_DEVICES/"}"

  # 3. Each stick, whichever radio it is for. All are judged before one fails the step.
  uat=$(uat_only_serial)
  for i in "${!STICK_DEVS[@]}"; do
    d=${STICK_DEVS[i]}
    if ((${#STICK_DEVS[@]} > 1)); then log "the stick at $USB_DEVICES/$d:"; fi
    judge_stick "$USB_DEVICES/$d"
    if [[ -z $STICK_PROBLEM ]]; then continue; fi
    if [[ -n $uat && ${STICK_SERIALS[i]} == "$uat" ]]; then
      warn "THE 978 STICK, serial $uat, HAS A PROBLEM: $STICK_PROBLEM. It does not fail this step; setup/steps/12-uat-decoder.sh judges who may open that stick"
    else
      problems+="${problems:+; and }$STICK_PROBLEM"
    fi
  done
  [[ -z $problems ]] || die "$problems"

  # 4. The blacklist. The module's state is reported, never judged.
  log "$BLACKLIST (raw output follows)"
  cat "$BLACKLIST" 2>&1 || true
  echo "----"
  grep -qx "blacklist $DVB_MODULE" "$BLACKLIST" 2>/dev/null \
    || die "$BLACKLIST does not blacklist $DVB_MODULE; run this step without --verify"
  if dvb_module_loaded; then
    warn "$DVB_MODULE is loaded; the kernel may re-bind the stick on any close until the next boot, when the blacklist takes effect"
    # In --verify mode too, so a verify-only run records the reason.
    need_reboot "$DVB_MODULE is loaded; the blacklist takes effect at the next boot"
    pass "$BLACKLIST blacklists $DVB_MODULE (the module is loaded)"
  else
    pass "$BLACKLIST blacklists $DVB_MODULE, and the module is not loaded"
  fi
}

if ((VERIFY_ONLY == 0)); then
  install_drivers
  install_blacklist
fi
verify
