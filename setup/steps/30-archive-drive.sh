#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
#
# 30-archive-drive: mount the archive drive at /var/lib/adsb-receiver/archive,
# make beast/ and spool/ on it, and install bin/archive-preflight. PLAN §9m.
#
# Shared by both rigs since 2026-11-22, so it asserts no role. It does read
# station.yml's archive: block (archive.label, archive.min_free_gb), which both
# templates carry. Until then it was portable-only (asserted station.role and
# refused a position: block), gated on the stationary's storage question; A5 of
# #33 (PLAN §9h) answered it with a separate labeled ext4 partition, which this
# step mounts as it is, and the stand-in home stationary carries a USB drive
# like the portable's (PLAN §9i's 2026-11-22 update). The 2026-10-04 note
# foresaw this: "If the answer is a labeled partition, deleting this gate
# shares the step, with no rename."
#
#   setup/steps/30-archive-drive.sh            install, then verify
#   setup/steps/30-archive-drive.sh --verify   verify only
#
# ⛔ It never formats anything (PLAN §9m: no step runs mkfs). With no ext4
#    filesystem carrying archive.label, it prints the commands and exits
#    non-zero. It runs no mkfs, and tune2fs only to read (-l). The one other
#    thing that may format the drive is the bootstrap's foundation tier,
#    setup/foundation/format-archive.sh, which update.sh --bootstrap runs on a
#    first build only, on either role. It formats only when exactly one USB
#    drive qualifies.
# ⛔ It creates no users or groups. 05-config does (PLAN §9m rejects this step
#    doing it).
#
# The archive is on one of two transports, and verify refuses any other:
#   - USB: a drive on a 480 Mb/s (USB 2) link (PLAN §9m). A USB-to-NVMe bridge
#     is USB.
#   - NVMe: a partition, any one, of an NVMe drive on PCIe (A5 of #33, PLAN
#     §9h), made and labeled by hand at imaging. Nothing here makes, formats or
#     resizes it. The check does not ask which PCIe NVMe drive it is.
#
# The mount is a native systemd mount unit, not a line in the fstab, which
# carries the root filesystem's line and is on the PLAN §9h denylist.
#
# On NVMe only, a drop-in on the distro's fstrim.service adds the archive to the
# weekly trim, which otherwise covers only the fstab's filesystems (render_trim).
#
# ⚠️ Two systemd behaviors this design rests on are UNVERIFIED. They were
#    recalled during the PLAN §9m consultation and not checked:
#    1. that x-systemd.device-timeout= is ignored in a mount unit's Options=.
#       That is why the device timeout is a drop-in on the device unit.
#    2. that a native mount unit does not pull in systemd-fsck@ by itself.
#       That is why Requires= and After= name it explicitly.
#    The observable check, on the Pi: a boot without the drive reaches the
#    login banner in seconds, and `journalctl -u 'systemd-fsck@*'` shows a run.
#    If the native unit cannot do both, the fallback is the fstab with
#    nofail,x-systemd.device-timeout=10s, which conflicts with the denylist and
#    goes back for a ruling (PLAN §9m).

set -euo pipefail
# shellcheck source=setup/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/../lib.sh"

parse_args "$@"
require_root "$@"

for t in blkid lsblk findmnt mountpoint systemd-escape tune2fs python3; do
  command -v "$t" >/dev/null || die "$t is not installed"
done

LABEL=$(station_get archive.label) \
  || die "station.yml has no archive.label: add the archive: block from config/station.<role>.example.yml"
MIN_FREE_GB=$(station_get archive.min_free_gb) \
  || die "station.yml has no archive.min_free_gb: add the archive: block from config/station.<role>.example.yml"
# ext4 caps a label at 16 bytes. This set also keeps /dev/disk/by-label/<label>
# free of udev's \x escapes.
[[ $LABEL =~ ^[A-Za-z0-9_-]{1,16}$ ]] \
  || die "archive.label '${LABEL}' must be 1-16 letters, digits, '-' or '_' (ext4's 16-byte limit)"
[[ $MIN_FREE_GB =~ ^[0-9]+([.][0-9]+)?$ ]] \
  || die "archive.min_free_gb '${MIN_FREE_GB}' must be a number of GiB (2^30 bytes, as the writer counts it)"

USER_NAME=adsb-receiver
GROUP_NAME=adsb-operator
getent passwd "$USER_NAME" >/dev/null || die "no user $USER_NAME: run setup/steps/05-config.sh first"
getent group "$GROUP_NAME" >/dev/null || die "no group $GROUP_NAME: run setup/steps/05-config.sh first"

MP=/var/lib/adsb-receiver/archive
BY_LABEL=/dev/disk/by-label/$LABEL
UNIT_DIR=/etc/systemd/system
MOUNT_UNIT=$(systemd-escape -p --suffix=mount "$MP")
FSCK_UNIT="systemd-fsck@$(systemd-escape -p "$BY_LABEL").service"
DEVICE_UNIT=$(systemd-escape -p --suffix=device "$BY_LABEL")
DROPIN=$UNIT_DIR/$DEVICE_UNIT.d/timeout.conf
# Copied, not symlinked: update.sh flips between two worktrees (PLAN §9f), and
# a symlink into one would follow the flip.
PREFLIGHT=/usr/local/bin/archive-preflight
TRIM_DROPIN=$UNIT_DIR/fstrim.service.d/adsb-receiver.conf
# What the drop-in runs, as one sh -c argument (see render_trim).
TRIM_SH="if /usr/bin/mountpoint -q $MP; then exec /sbin/fstrim --verbose --quiet-unsupported $MP; fi"
SYSFS=/sys

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

# install_if_changed <src> <dst> <mode> <owner:group>: render, diff, install (PLAN §9f), by a
# temporary file in the destination's directory and a rename (lib.sh's stage_beside: mktemp's
# name, in a directory that passes trusted_dir), so a reader or a daemon-reload never sees a
# half-written file. Installs only when the content, mode or owner differs, and logs which. Sets
# CHANGED to 0 or 1.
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
  # The temporary name ends in "~", which no unit reader takes (lib.sh's stage_beside).
  stage_beside "$dst"
  tmp=$STAGED
  { run cp -- "$src" "$tmp" && run chown -- "$owner" "$tmp" && run chmod -- "$mode" "$tmp"; } \
    || { rm -f -- "$tmp"; die "could not write $tmp; $dst was not changed"; }
  run mv -f "$tmp" "$dst" || { rm -f -- "$tmp"; die "could not rename $tmp to $dst; $dst was not changed"; }
  CHANGED=1
  log "$dst changed; installed by rename"
}

# format_help <reason>: the human gate. Print the drives and the commands, and fail.
format_help() {
  log "lsblk -o NAME,SIZE,FSTYPE,LABEL,MODEL (raw output follows)"
  lsblk -o NAME,SIZE,FSTYPE,LABEL,MODEL 2>&1 || true
  echo "----"
  warn "$1"
  cat >&2 <<EOF
    Formatting the archive drive is done once (PLAN §9m). No step runs mkfs. On a
    first build the bootstrap formats it (setup/foundation/format-archive.sh)
    only when exactly one removable USB drive of at least 8 GB qualifies: one
    with no filesystem, or whose single partition holds only an empty FAT,
    exFAT, NTFS or ext filesystem, as a new stick does. That filesystem is
    erased. A drive already labeled $LABEL is never formatted automatically:
    this step mounts it if it is ext4, and stops here if it is not (format
    that device by hand, below, if it may be erased; otherwise unplug it or
    remove its label). The bootstrap's --no-format turns formatting off.
EOF
  # Before the commands, so it is read before one is copied.
  if compgen -G "$SYSFS/class/block/nvme*n*" >/dev/null; then
    cat >&2 <<EOF
    ⛔ This rig has an NVMe drive. Never format a partition the running system
    boots from or has as its root: that erases the system. See which they are:
      lsblk -o NAME,SIZE,LABEL,MOUNTPOINTS
    and never name a device it shows mounted at / or under /boot, or the whole
    disk it is on. The partition number does not tell you: partition 1 is normally the
    boot partition on a drive the rig boots from, and can be the archive on one
    it does not. The steps below are written for a USB drive. If the archive
    belongs on the NVMe, it is a partition of its own, made at imaging (PLAN
    §9h, A5); no script here makes or formats it. Use that partition's name from
    the listing (/dev/nvme0n1pN) in place of /dev/sdX1 in steps 2 and 3.
EOF
  fi
  cat >&2 <<EOF
    Otherwise, by hand:
    On a USB stick, format partition 1, not the whole device: the stick ships
    with an MBR partition table, and formatting partition 1 keeps that table.
    1. Find the drive in the listing above by its SIZE and MODEL. Check it twice:
       mkfs erases whatever device you name, the wrong one included.
    2. sudo mkfs.ext4 -L $LABEL -m 0 /dev/sdX1
    3. sudo tune2fs -c 1 /dev/sdX1       (an fsck on every mount)
    Then run this step again.
EOF
  die "no ext4 filesystem labeled $LABEL"
}

# find_device: exactly one block device carries the label, and it is ext4.
# Sets DEV. -c /dev/null makes blkid probe the devices rather than trust its cache.
DEV=
find_device() {
  local devs n fstype
  devs=$(blkid -c /dev/null -o device -t "LABEL=$LABEL" 2>/dev/null) || true
  n=$(grep -c . <<<"$devs") || true
  if ((n > 1)); then
    log "blkid: devices labeled $LABEL (raw output follows)"
    printf '%s\n' "$devs"
    echo "----"
    die "more than one device carries the label $LABEL; unplug or relabel all but one"
  fi
  ((n == 1)) || format_help "no filesystem is labeled $LABEL"
  DEV=$devs
  fstype=$(blkid -c /dev/null -o value -s TYPE "$DEV" 2>/dev/null) || true
  [[ $fstype == ext4 ]] || format_help "$DEV is labeled $LABEL but is ${fstype:-not formatted}, not ext4. It is never formatted automatically. If it may be erased, format it by hand as below, naming $DEV in place of /dev/sdX1; otherwise unplug it or remove its label"
  log "the archive drive: $DEV, ext4, label $LABEL"
}

# The per-mount flags the unit sets, which findmnt lists for the live mount.
NOEXEC_OPTS=(nosuid nodev noexec)

# live_opts_missing: print which of noatime, errors=remount-ro, nosuid, nodev
# and noexec, a list written here to match render_units' Options= (not read from
# the unit), the live mount at $MP lacks; print nothing when it has them all. Reads findmnt and, for errors=, /proc/fs/ext4/<dev>/options
# (see verify).
live_opts_missing() {
  local opts kname procopts o
  opts=$(findmnt -nr -o OPTIONS --mountpoint "$MP" | tail -n1) || true
  kname=$(basename "$(realpath -- "$DEV")")
  procopts=$(cat "/proc/fs/ext4/$kname/options" 2>/dev/null) || true
  for o in noatime errors=remount-ro "${NOEXEC_OPTS[@]}"; do
    if [[ ,$opts, != *,"$o",* ]] && ! grep -qx -- "$o" <<<"$procopts"; then
      printf '%s ' "$o"
    fi
  done
}

install_mount_point() {
  # While mounted, the path is the drive's root directory: leave its mode alone.
  if mountpoint -q "$MP"; then
    log "$MP is mounted; the mount point underneath is left as it is"
    return 0
  fi
  guard_path "$MP"
  [[ -d $MP ]] || run mkdir -p "$MP"
  # ⚠️ 0555 stops only a writer that is not root (PLAN §9m). The other guard is
  #    archive-preflight, which the writer's unit runs before every start: the
  #    unit only Wants= the mount (step 40), so the preflight's refusal is what
  #    keeps it off the root filesystem, whichever device that is on.
  if [[ $(stat -c '%U:%G %a' "$MP") == "root:root 555" ]]; then
    log "$MP is root:root 0555"
  else
    run chown root:root "$MP"
    run chmod 0555 "$MP"
  fi
  if [[ -n $(find "$MP" -mindepth 1 -maxdepth 1 -print -quit) ]]; then
    warn "the bare mount point $MP is not empty: those files are on the root filesystem, not on the archive drive. The mount will hide what is there; look before you trust it"
  fi
}

# ⚠️ The comments inside the unit text are part of the installed file: a change
#    to one asks every rig already built for a reboot (install_units). So its
#    note on discard still speaks of USB only, and is wrong about the timer:
#    fstrim.service stops at the first non-empty list, the fstab, which does not
#    name the archive, so on its own it never trims it. An NVMe archive mounts
#    without discard too, and is trimmed through render_trim's drop-in; a USB one
#    is not trimmed.
render_units() {
  cat >"$WORK/mount" <<EOF
# Rendered by setup/steps/30-archive-drive.sh from station.yml (archive.label).
# Do not edit; re-run the step. PLAN §9m.
[Unit]
Description=adsb-receiver archive drive (label $LABEL)
# An fsck on every mount (the drive is formatted with tune2fs -c 1), wired
# explicitly: a native mount unit is believed not to pull it in (unverified).
Requires=$FSCK_UNIT
After=$FSCK_UNIT

[Mount]
What=$BY_LABEL
Where=$MP
Type=ext4
# No discard: continuous TRIM over USB mass storage is often unsupported, and
# it can stall a cheap controller. The weekly fstrim.timer skips a device
# without TRIM (PLAN §9m). nosuid,nodev,noexec: the drive is data only, and
# one carried in from elsewhere may hold anything.
Options=noatime,errors=remount-ro,nosuid,nodev,noexec

[Install]
WantedBy=multi-user.target
EOF

  # Believed to be what the fstab option x-systemd.device-timeout=10s generates
  # (a belief, not checked). Without it, a boot with no drive waits out the
  # default device timeout before the mount fails.
  cat >"$WORK/timeout.conf" <<EOF
# Rendered by setup/steps/30-archive-drive.sh. Do not edit; re-run the step.
# A missing archive drive fails its mount in about 10 s (PLAN §9m).
[Unit]
JobRunningTimeoutSec=10s
EOF
}

install_units() {
  local first=0 mount_changed=0 dropin_changed=0
  render_units
  [[ -f $UNIT_DIR/$MOUNT_UNIT ]] || first=1
  install_if_changed "$WORK/mount" "$UNIT_DIR/$MOUNT_UNIT" 0644 root:root
  mount_changed=$CHANGED
  install_if_changed "$WORK/timeout.conf" "$DROPIN" 0644 root:root
  dropin_changed=$CHANGED
  if ((mount_changed || dropin_changed)); then
    run systemctl daemon-reload
  fi

  if ! systemctl is-enabled --quiet "$MOUNT_UNIT"; then
    unit enable "$MOUNT_UNIT"
  fi
  # Starting a mount that is not active interrupts nothing, first install or not.
  local missing
  if ! systemctl is-active --quiet "$MOUNT_UNIT"; then
    unit start "$MOUNT_UNIT" \
      || die "the mount did not start; check: systemctl status '$MOUNT_UNIT' and journalctl -b -u '$FSCK_UNIT'"
  elif ((mount_changed && !first)); then
    # ⛔ A changed mount unit never restarts the mount (PLAN §9m): unmounting
    #    under a recording would end it. need_reboot records it; update.sh
    #    copies it into status.json as reboot_required, and the banner shows it.
    warn "################################################################"
    warn "$MOUNT_UNIT changed while mounted. It was NOT restarted."
    warn "################################################################"
    need_reboot "the archive mount unit $MOUNT_UNIT changed while mounted"
  fi
  if ((dropin_changed && !first)); then
    log "the device timeout changed; it applies from the next boot"
  fi
  # A path already mounted before the unit existed (by hand, say) keeps the
  # options it was mounted with, whatever the unit now says.
  missing=$(live_opts_missing)
  if [[ -n $missing ]]; then
    warn "################################################################"
    warn "$MP is mounted without: $missing"
    warn "The unit file is right; the live mount is older than it. Unmount and"
    warn "start the unit (systemctl stop/start '$MOUNT_UNIT'), or reboot."
    warn "################################################################"
  fi
}

# render_trim: the drop-in for the distro's fstrim.service. It has no empty
# ExecStart=, which would clear the list: the distro's command stays, and runs
# first. fstrim given a directory trims whatever filesystem holds it, so with the
# archive not mounted it would trim the root; hence the mountpoint test, which
# then ends in exit 0. The leading "-" keeps a failed trim of the archive from
# failing the unit; fstrim's own error is still in the journal.
render_trim() {
  cat >"$WORK/trim.conf" <<EOF
# Rendered by setup/steps/30-archive-drive.sh. Do not edit; re-run the step.
# The archive is not in the fstab, so the weekly trim does not cover it by itself.
[Service]
ExecStart=-/bin/sh -c '$TRIM_SH'
EOF
}

# trim_loaded: the fstrim.service systemd has loaded, not the file, carries the
# archive's trim.
trim_loaded() {
  local show
  show=$(systemctl show fstrim.service -p ExecStart 2>/dev/null) || true
  grep -qF -- "argv[]=/bin/sh -c $TRIM_SH ; ignore_errors=yes" <<<"$show"
}

# archive_on_nvme: the archive is on an NVMe drive and not behind USB. Whether
# that NVMe is an acceptable one is check_transport's question.
archive_on_nvme() {
  local kname
  kname=$(basename "$(realpath -- "$DEV")")
  [[ $kname == nvme* && -z $(usb_device_above "$(realpath -- "$SYSFS/class/block/$kname")") ]]
}

# install_trim: the drop-in on NVMe; on USB nothing, and one left from an earlier
# NVMe archive is removed. The reload also runs when systemd's loaded copy is out
# of step with the file, as after a run stopped between the two. No reboot is
# needed: the service is a oneshot that reads its commands at each start.
install_trim() {
  if ! archive_on_nvme; then
    if [[ -e $TRIM_DROPIN || -L $TRIM_DROPIN ]]; then
      guard_path "$TRIM_DROPIN"
      log "the archive is not on an NVMe drive; removing its weekly trim"
      run rm -f "$TRIM_DROPIN"
      rmdir --ignore-fail-on-non-empty "${TRIM_DROPIN%/*}"
      run systemctl daemon-reload
    elif trim_loaded; then
      run systemctl daemon-reload
    fi
    return 0
  fi
  render_trim
  install_if_changed "$WORK/trim.conf" "$TRIM_DROPIN" 0644 root:root
  if ((CHANGED)) || ! trim_loaded; then
    run systemctl daemon-reload
  fi
  systemctl is-enabled --quiet fstrim.timer || unit enable fstrim.timer
  systemctl is-active --quiet fstrim.timer || unit start fstrim.timer
}

install_drive_dirs() {
  mountpoint -q "$MP" || die "$MP is not mounted; check: systemctl status '$MOUNT_UNIT'"
  local d path
  guard_path "$MP"
  # The drive's top directory is root's alone to write, or another account could swap an entry of it
  # under the commands below; and open to all to enter, or the writers could not reach their
  # directories (read as well is mkfs's own 0755). The owner first, since an owner could undo the
  # mode. archive-preflight makes the same repair, for a drive that no step has seen.
  if [[ $(stat -c '%U:%G' "$MP") != root:root ]]; then run chown root:root "$MP"; fi
  if (((8#$(stat -c '%a' "$MP") & 8#077) != 8#055)); then run chmod go-w,a+rx "$MP"; fi
  log "$MP: $(stat -c '%U:%G %a' "$MP")"
  for d in beast spool; do
    path=$MP/$d
    guard_path "$path"
    # ⛔ Never a symlink: chown and chmod follow one, so a drive carrying
    #    beast -> /some/root/file would hand that file to the writer's user, and
    #    the writer would record wherever it points. The drive comes from
    #    outside the rig, so this refuses rather than repairs. This -L test is
    #    the protection; chmod below has no form that spares a link's target,
    #    and the chown's -h only keeps it from following one. The target is the
    #    drive's text, so it is printed quoted (%q), control characters escaped.
    [[ ! -L $path ]] \
      || die "$path is a symbolic link (to $(printf '%q' "$(readlink -- "$path")")); it must be a real directory on the drive. Look at what it points to, remove the link (sudo rm $path), then run this step again"
    [[ -d $path ]] || run mkdir "$path"
    if [[ $(stat -c '%U:%G' "$path") != "$USER_NAME:$GROUP_NAME" ]]; then
      run chown -h "$USER_NAME:$GROUP_NAME" "$path"
    fi
    # 2770: the group can read and delete without root; setgid passes the group
    # on; no sticky bit, which would stop the group deleting (PLAN §9m).
    if [[ $(stat -c '%a' "$path") != 2770 ]]; then
      run chmod 2770 "$path"
      [[ $(stat -c '%a' "$path") == 2770 ]] || run chmod u-s,-t "$path"
    fi
    log "$path: $(stat -c '%U:%G %a' "$path")"
  done
}

install_preflight() {
  local src=$ADSB_REPO/bin/archive-preflight
  [[ -f $src ]] || die "$src is missing from this checkout"
  install_if_changed "$src" "$PREFLIGHT" 0755 root:root
}

install_step() {
  find_device
  install_mount_point
  install_units
  install_drive_dirs
  install_preflight
  install_trim
}

# --- verify --------------------------------------------------------------------

# usb_device_above <sysfs directory>: print the first ancestor with both speed and
# busnum, the USB device; print nothing when there is none.
usb_device_above() {
  local sys=$1
  while [[ $sys == "$SYSFS"/* && ! ( -f $sys/speed && -f $sys/busnum ) ]]; do
    sys=$(dirname "$sys")
  done
  [[ ! -f $sys/speed ]] || printf '%s\n' "$sys"
}

# check_transport <kernel name>: what the archive's block device hangs from, read
# from sysfs. USB must be a 480 Mb/s link; an NVMe archive must be a partition of
# a PCIe NVMe disk; anything else (SD card, SATA, loop, device-mapper) fails.
check_transport() {
  local kname=$1 dev sys speed
  dev=$(realpath -- "$SYSFS/class/block/$kname")

  # USB first, so a USB-to-NVMe bridge is judged as USB. USB 2, by the drive's
  # own link speed.
  sys=$(usb_device_above "$dev")
  if [[ -z $sys ]]; then
    check_nvme_partition "$kname" "$dev"
    return 0
  fi
  speed=$(<"$sys/speed")
  log "the drive's USB device: $sys, speed $speed (Mb/s)"
  if command -v lsusb >/dev/null; then
    log "lsusb -t (raw output follows)"
    lsusb -t 2>&1 || true
    echo "----"
  else
    warn "lsusb is not installed (usbutils); the sysfs speed above is the evidence"
  fi
  [[ $speed == 480 ]] || die "the drive's USB link is $speed Mb/s, not 480: move it to a black USB 2 port (PLAN §9m)"
  pass "the drive is on a 480 Mb/s (USB 2) link"
}

# check_nvme_partition <kernel name> <its sysfs directory>: a device that is not
# on USB passes only as a partition (sysfs gives one a `partition` file) whose
# parent is an NVMe disk, whose own parent is a controller on PCIe. That the
# partition is labeled, ext4 and mounted here is checked before this, in verify.
check_nvme_partition() {
  local kname=$1 dev=$2 disk ctrl transport
  disk=$(dirname "$dev")
  # A whole disk named nvme* fails on its missing partition file, below.
  [[ $kname =~ ^nvme[0-9]+n[0-9]+(p[0-9]+)?$ ]] \
    || die "$DEV is not on USB (no USB device above $SYSFS/class/block/$kname) and is not an NVMe partition; the archive must be on one or the other (PLAN §9m, §9h)"
  [[ -f $dev/partition && $(basename "$disk") =~ ^nvme[0-9]+n[0-9]+$ ]] \
    || die "$DEV is an NVMe device but not a partition of an NVMe disk; the archive there must be a partition of its own (PLAN §9h, A5)"
  ctrl=$(dirname "$disk")
  transport=$(cat "$ctrl/transport" 2>/dev/null) || true
  log "the archive's NVMe disk: $disk, partition $(<"$dev/partition"), controller transport ${transport:-unreadable}"
  [[ $transport == pcie ]] \
    || die "the NVMe controller above $DEV reads transport '${transport:-unreadable}', not pcie ($ctrl/transport)"
  pass "the archive is partition $(<"$dev/partition") of the NVMe disk /dev/$(basename "$disk"), on PCIe"
}

# check_trim: on NVMe, the weekly trim as systemd has it loaded: the distro's own
# command first, then the archive's, and the timer that runs them. On USB it says
# nothing unless an NVMe archive's trim is still there.
check_trim() {
  local show en ac
  if ! archive_on_nvme; then
    if [[ -e $TRIM_DROPIN || -L $TRIM_DROPIN ]] || trim_loaded; then
      die "the archive is not on an NVMe drive, but its weekly trim is still in $TRIM_DROPIN or loaded; run this step without --verify"
    fi
    return 0
  fi
  show=$(systemctl show fstrim.service -p ExecStart 2>&1) || true
  en=$(systemctl is-enabled fstrim.timer 2>&1) || true
  ac=$(systemctl is-active fstrim.timer 2>&1) || true
  log "systemctl show fstrim.service -p ExecStart; is-enabled / is-active fstrim.timer (raw output follows)"
  printf '%s\n%s\n%s\n' "$show" "$en" "$ac"
  echo "----"
  trim_loaded \
    || die "the fstrim.service systemd has loaded does not trim $MP; run this step without --verify"
  [[ ${show%%$'\n'*} == *"fstrim --listed-in "* ]] \
    || die "fstrim.service's first command is not the distro's own fstrim --listed-in; check: systemctl cat fstrim.service"
  [[ $en == enabled ]] || die "fstrim.timer is not enabled; run this step without --verify"
  [[ $ac == active ]] || die "fstrim.timer is not active; run this step without --verify"
  pass "the weekly fstrim.timer is enabled and active, and its service also trims $MP"
}

# check_top_dir <archive-preflight's exit code>: the drive's top directory is as install_drive_dirs and
# the preflight leave it. After a preflight that was not ready (2) it only warns: that run may have
# stopped before its repair, and 2 passes the install tier.
check_top_dir() {
  local top
  top=$(stat -c '%U:%G %a' "$MP") || true
  if [[ ${top% *} == root:root ]] && (((8#${top#* } & 8#077) == 8#055)); then
    pass "$MP is root:root ${top#* }: root's alone to write, open to all to read and enter"
  elif (($1 == 2)); then
    warn "$MP is '${top:-unreadable}', not root:root with read and enter alone for group and others (755), and archive-preflight was not ready; see its output above"
  else
    die "$MP is '${top:-unreadable}', not root:root with read and enter alone for group and others (755); run this step without --verify"
  fi
}

# The install tier (PLAN §9c): the drive is mounted, wired and writable. Nothing
# about a writer or an update, and nothing here stops or starts a service, so it
# can never end a recording session.
verify() {
  find_device

  local fm src fstype opts kname procopts
  log "findmnt --mountpoint $MP (raw output follows)"
  findmnt --mountpoint "$MP" 2>&1 || true
  echo "----"
  fm=$(findmnt -nr -o SOURCE,FSTYPE,OPTIONS --mountpoint "$MP" | tail -n1) || true
  [[ -n $fm ]] || die "nothing is mounted at $MP; check: systemctl status '$MOUNT_UNIT'"
  read -r src fstype opts <<<"$fm"
  [[ $(realpath -- "$src") == "$(realpath -- "$DEV")" ]] \
    || die "$MP is mounted from $src, not from $DEV (label $LABEL)"
  [[ $fstype == ext4 ]] || die "$MP is $fstype, not ext4"
  [[ ,$opts, == *,rw,* ]] \
    || die "$MP is mounted read-only. errors=remount-ro trips on a filesystem error: check dmesg, then fsck the drive"
  [[ ,$opts, == *,noatime,* ]] \
    || die "$MP is mounted without noatime. If $UNIT_DIR/$MOUNT_UNIT has it, the live mount is stale: unmount and start the unit, or reboot"
  [[ ,$opts, != *,nobarrier,* ]] \
    || die "$MP is mounted nobarrier; the design needs barriers on (PLAN §9m). Remove it from the mount options"
  # nosuid, nodev, noexec, as the live mount has them. A rig whose drive was
  # mounted before the unit carried them keeps the old flags until it is
  # remounted: install_units never restarts a mounted unit (PLAN §9m) and
  # records the reboot instead. That one case warns, so an update does not roll
  # back for want of a reboot it cannot do; any other lack fails.
  local o lack=()
  for o in "${NOEXEC_OPTS[@]}"; do
    [[ ,$opts, == *,"$o",* ]] || lack+=("$o")
  done
  if ((${#lack[@]} == 0)); then
    pass "$MP is mounted ${NOEXEC_OPTS[*]}"
  elif grep -qxF -- "the archive mount unit $MOUNT_UNIT changed while mounted" "$ADSB_REBOOT_FLAG" 2>/dev/null \
       && grep -qE '^Options=(.*,)?nosuid(,.*)?$' "$UNIT_DIR/$MOUNT_UNIT" \
       && grep -qE '^Options=(.*,)?nodev(,.*)?$' "$UNIT_DIR/$MOUNT_UNIT" \
       && grep -qE '^Options=(.*,)?noexec(,.*)?$' "$UNIT_DIR/$MOUNT_UNIT"; then
    warn "$MP is mounted without ${lack[*]}. $UNIT_DIR/$MOUNT_UNIT carries them, and $ADSB_REBOOT_FLAG records that the unit changed while mounted, so the next mount, after the reboot, should take them"
  else
    die "$MP is mounted without ${lack[*]}. If $UNIT_DIR/$MOUNT_UNIT has them, the live mount is stale: unmount and start the unit, or reboot; otherwise run this step without --verify"
  fi

  # The labeled filesystem mounted anywhere else too, for instance a desktop
  # auto-mount under /media. Pi OS Lite was seen not to auto-mount the drive
  # (PLAN §9m); the check stays for an image or a desktop that does.
  local targets others
  targets=$(findmnt -nr -o TARGET --source "$DEV") || true
  log "findmnt --source $DEV: every mount of the drive (raw output follows)"
  printf '%s\n' "${targets:-(none)}"
  echo "----"
  others=$(grep -vxF -- "$MP" <<<"$targets") || true
  [[ -z $others ]] \
    || die "$DEV is also mounted at: $others. Unmount it there, and stop whatever mounted it (a desktop auto-mounter?)"

  # errors=remount-ro is checked as the kernel's mount option, the effect. ℹ️ It
  # is believed that ext4 lists errors= in findmnt only when it differs from the
  # superblock's default, and that /proc/fs/ext4/<dev>/options lists every
  # option in force, one per line. Either one counts.
  kname=$(basename "$(realpath -- "$DEV")")
  procopts=$(cat "/proc/fs/ext4/$kname/options" 2>/dev/null) || true
  if [[ -n $procopts ]]; then
    log "/proc/fs/ext4/$kname/options (raw output follows)"
    printf '%s\n' "$procopts"
    echo "----"
  fi
  if [[ ,$opts, == *,errors=remount-ro,* ]] || grep -qx 'errors=remount-ro' <<<"$procopts"; then
    pass "$MP is mounted from $DEV, ext4, rw, errors=remount-ro"
  else
    die "$MP is not mounted errors=remount-ro. Check Options= in $UNIT_DIR/$MOUNT_UNIT; if it is there, the live mount is stale: unmount and start the unit, or reboot"
  fi

  local en ac
  en=$(systemctl is-enabled "$MOUNT_UNIT" 2>&1) || true
  ac=$(systemctl is-active "$MOUNT_UNIT" 2>&1) || true
  log "systemctl is-enabled / is-active $MOUNT_UNIT (raw output follows)"
  printf '%s\n%s\n' "$en" "$ac"
  echo "----"
  [[ $en == enabled ]] || die "$MOUNT_UNIT is not enabled; run this step without --verify"
  [[ $ac == active ]] || die "$MOUNT_UNIT is not active; check: systemctl status '$MOUNT_UNIT'"
  pass "$MOUNT_UNIT is enabled and active"

  # ⚠️ PLAN §9m lists "tune2fs -l showing errors=remount-ro". The format
  #    commands do not set the superblock's error behavior, so that line is
  #    printed here and not judged; the mount option above is the effect.
  local t2 vol maxc
  t2=$(tune2fs -l "$DEV" 2>&1) || die "tune2fs -l $DEV failed: $t2"
  log "tune2fs -l $DEV (selected lines, raw)"
  grep -E '^(Filesystem volume name|Filesystem features|Maximum mount count|Errors behavior|Journal features|Journal checksum[^:]*):' <<<"$t2" || true
  echo "----"
  # PLAN §9m wants journal checksums. Judged as the kernel's mount option in
  # /proc/fs/ext4/<dev>/options (printed above), the effect, as errors= is.
  # tune2fs's "Journal features:" line, printed above, is not judged: on the
  # Pi, 2026-10-04, it read "none" while the kernel listed journal_checksum on a
  # metadata_csum filesystem. A warning, not a failure: it is a format choice.
  if [[ -z $procopts ]]; then
    warn "/proc/fs/ext4/$kname/options is unreadable, so journal checksums cannot be judged"
  elif ! grep -qx 'journal_checksum' <<<"$procopts"; then
    warn "the mount has no journal_checksum in /proc/fs/ext4/$kname/options; PLAN §9m wants journal checksums"
  fi
  vol=$(sed -nE 's/^Filesystem volume name:[[:space:]]*//p' <<<"$t2")
  maxc=$(sed -nE 's/^Maximum mount count:[[:space:]]*//p' <<<"$t2")
  [[ $vol == "$LABEL" ]] || die "the volume name is '$vol', not '$LABEL'"
  [[ $maxc == 1 ]] || die "Maximum mount count is $maxc, not 1. Run by hand: sudo tune2fs -c 1 $DEV (an fsck on every mount)"
  pass "tune2fs: volume name $LABEL, an fsck on every mount"

  check_transport "$kname"
  check_trim

  local d out
  log "stat beast/ spool/ (raw output follows)"
  stat -c '%U:%G %a %F %n' "$MP/beast" "$MP/spool" 2>&1 || true
  echo "----"
  for d in beast spool; do
    [[ ! -L $MP/$d ]] || die "$MP/$d is a symbolic link; it must be a real directory on the drive. Remove the link (sudo rm $MP/$d), then run this step without --verify"
    out=$(stat -c '%U:%G %a' "$MP/$d" 2>/dev/null) || true
    [[ $out == "$USER_NAME:$GROUP_NAME 2770" ]] \
      || die "$MP/$d is '${out:-missing}', not $USER_NAME:$GROUP_NAME 2770; run this step without --verify"
  done
  pass "beast/ and spool/ are $USER_NAME:$GROUP_NAME 2770"

  # The readiness tier: 0 and 2 pass the install tier, 1 fails it (PLAN §9c, §9i).
  local rc=0
  [[ -x $PREFLIGHT ]] || die "$PREFLIGHT is not installed; run this step without --verify"
  log "$PREFLIGHT (raw output follows)"
  "$PREFLIGHT" || rc=$?
  echo "----"
  case $rc in
    0) pass "archive-preflight: ready (exit 0)" ;;
    2) warn "archive-preflight: not ready, for a reason outside the rig (exit 2); see its output above"
       pass "archive-preflight ran (exit 2 passes the install tier, PLAN §9c)" ;;
    *) die "archive-preflight could not run its check (exit $rc); see its output above" ;;
  esac
  # After the preflight, which repairs it.
  check_top_dir "$rc"

  log "journalctl -b -u 'systemd-fsck@*' --no-pager (raw output follows)"
  journalctl -b -u 'systemd-fsck@*' --no-pager 2>&1 || true
  echo "----"
  local fsck_log
  fsck_log=$(journalctl -b -q -u "$FSCK_UNIT" --no-pager 2>/dev/null) || true
  if [[ -n $fsck_log ]]; then
    pass "$FSCK_UNIT ran this boot"
  else
    warn "no run of $FSCK_UNIT in this boot's journal. That is the unverified fsck wiring in this file's header; check after a reboot"
  fi

  log "df -h $MP (raw output follows); archive.min_free_gb is $MIN_FREE_GB"
  df -h "$MP" 2>&1 || true
  echo "----"
  pass "the archive drive is installed"
}

if ((VERIFY_ONLY == 0)); then
  install_step
fi
verify
