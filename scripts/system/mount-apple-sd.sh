#!/bin/bash
# mount-apple-sd.sh — read-only mount or unmount of the 256 GB FileVault 2
# Apple SD card, or of a raw image written by dump-apple-sd-to-pictor.sh.
#
# Usage:
#   sudo bash mount-apple-sd.sh
#   sudo bash mount-apple-sd.sh --image [PATH]
#   sudo bash mount-apple-sd.sh --unmount
#   bash mount-apple-sd.sh --dry-run
#   bash mount-apple-sd.sh --help
#
# Identifies the card by GPT UUID + size + the three Apple partitions, the
# same fingerprint as dump-apple-sd-to-pictor.sh. Internal disks are refused.
# Never writes to the card or the image (read-only losetup and mounts).
#
# Ubuntu 26.04's libfvde-utils (20240502) fvdemount cannot mount: it was
# built with libfuse3 but the tools were compiled without HAVE_LIBFUSE3, so
# they hit "No sub system to mount FVDE format." This script prefers the
# working local build:
#   ~/Documents/Grok_Automation/libfvde-fuse/bin/fvdemount
# (libfvde 20260923, statically linked with libfuse3), already built on
# Tower5810.
set -euo pipefail

die() { echo "ERROR: $*" >&2; exit 1; }
log() { echo "$*"; }

STEM=apple-256g-sd-2026-11-27
EXPECTED_BYTES=256421920768
EXPECTED_SECTORS=500824064
EXPECTED_PTUUID=fa5defd9-fc78-4677-8601-0d51d2abc741
FVDE_OFFSET=$((409640 * 512))
DEFAULT_MOUNTPOINT=/mnt/apple-sd
RUN_DIR=/run/mount-apple-sd
STATE=$RUN_DIR/state
LOCAL_FVDEMOUNT_REL=Documents/Grok_Automation/libfvde-fuse/bin/fvdemount

usage() {
  cat <<EOF
Usage:
  sudo bash $0
  sudo bash $0 --image [PATH]
  sudo bash $0 --unmount
  bash $0 --dry-run
  bash $0 --help

Read-only mount of the 256 GB FileVault 2 Apple SD card (or a raw image of
it). Unlocks the Core Storage volume with fvdemount, then mounts the inner
HFS+ filesystem for $RUN_AS_HINT at the mountpoint. Never writes to the
card or the image.

Options:
  --image [PATH]   mount a raw image instead of the physical card.
                   Default PATH: ~/Pictures/Pictor/incoming/${STEM}/${STEM}.img
  --device DEV     physical card path (must still match the fingerprint)
  --mountpoint DIR inner HFS+ mountpoint (default ${DEFAULT_MOUNTPOINT})
  --wipekey FILE   EncryptedRoot.plist.wipekey (otherwise found on Boot OS X)
  --recovery       prompt for the FileVault recovery password instead of the
                   user password (passed as fvdemount -r; briefly visible in
                   the process list)
  --unmount        unmount and clean up (also accepted as: unmount, umount)
  --dry-run        identify the card or image and print the plan; change nothing
  --help           show this help

fvdemount: Ubuntu's libfvde-utils 20240502 package cannot mount (FUSE3
build gap). Use the local 20260923 build if present, or rebuild it:
  cd ~/Documents/Grok_Automation/libfvde-fuse-src/libfvde-20260923
  ./configure --prefix=\$HOME/Documents/Grok_Automation/libfvde-fuse --disable-python --enable-static-executables
  make -j\$(nproc) && make install
EOF
}

# filled after we know SUDO_USER; used only in --help if already set
RUN_AS_HINT=user

if [ -n "${SUDO_USER:-}" ] && [ "$SUDO_USER" != root ]; then
  USER_HOME=$(getent passwd "$SUDO_USER" | cut -d: -f6)
  RUN_AS=$SUDO_USER
  RUN_UID=$(id -u "$SUDO_USER")
  RUN_GID=$(id -g "$SUDO_USER")
else
  USER_HOME=${HOME:-/home/user}
  RUN_AS=$(id -un)
  RUN_UID=$(id -u)
  RUN_GID=$(id -g)
fi
[ -n "$USER_HOME" ] && [ -d "$USER_HOME" ] || die "cannot resolve home directory"
RUN_AS_HINT=$RUN_AS

DEFAULT_IMAGE=$USER_HOME/Pictures/Pictor/incoming/$STEM/$STEM.img

MODE=mount
IMAGE_MODE=0
IMAGE_ARG=
DEVICE_ARG=
MOUNTPOINT=$DEFAULT_MOUNTPOINT
WIPEKEY_ARG=
RECOVERY=0
DRY_RUN=0

while [ $# -gt 0 ]; do
  case "$1" in
    --help|-h) usage; exit 0 ;;
    --dry-run) DRY_RUN=1; shift ;;
    --unmount|unmount|umount) MODE=unmount; shift ;;
    --image)
      IMAGE_MODE=1
      if [ $# -ge 2 ] && [ "${2#-}" = "$2" ]; then
        IMAGE_ARG=$2
        shift 2
      else
        shift
      fi
      ;;
    --device)
      [ $# -ge 2 ] || die "--device needs a path"
      DEVICE_ARG=$2; shift 2 ;;
    --mountpoint)
      [ $# -ge 2 ] || die "--mountpoint needs a directory"
      MOUNTPOINT=$2; shift 2 ;;
    --wipekey)
      [ $# -ge 2 ] || die "--wipekey needs a file"
      WIPEKEY_ARG=$2; shift 2 ;;
    --recovery) RECOVERY=1; shift ;;
    --)
      shift; break ;;
    -*)
      die "unknown option: $1 (try --help)" ;;
    *)
      die "unexpected argument: $1 (try --help)" ;;
  esac
done
[ $# -eq 0 ] || die "unexpected argument: $1"

case "$MOUNTPOINT" in
  "~/"*) MOUNTPOINT=$USER_HOME/${MOUNTPOINT#~/} ;;
esac
case "${IMAGE_ARG:-}" in
  "~/"*) IMAGE_ARG=$USER_HOME/${IMAGE_ARG#~/} ;;
esac

IMAGE=${IMAGE_ARG:-$DEFAULT_IMAGE}

sysfs_name() {
  local dev=$1 p
  p=$(readlink -f "$dev") || return 1
  p=${p#/dev/}
  if [ -e "/sys/block/$p" ]; then
    printf '%s' "$p"
    return 0
  fi
  return 1
}

fingerprint_ok() {
  local disk=$1 name p1 p2 p3 start size fstype label ptuuid tran rem
  name=$(sysfs_name "$disk") || return 1
  [ -e "/sys/block/$name" ] || return 1
  rem=$(cat "/sys/block/$name/removable")
  [ "$rem" = 1 ] || return 1
  tran=$(lsblk -dnpo TRAN "/dev/$name" 2>/dev/null | tr -d ' ')
  [ "$tran" = usb ] || return 1
  [ "$(cat "/sys/block/$name/size")" = "$EXPECTED_SECTORS" ] || return 1
  ptuuid=$(lsblk -dnpo PTUUID "/dev/$name" 2>/dev/null | tr -d ' ')
  [ "$ptuuid" = "$EXPECTED_PTUUID" ] || return 1
  p1=/sys/block/$name/${name}1
  p2=/sys/block/$name/${name}2
  p3=/sys/block/$name/${name}3
  [ -d "$p1" ] && [ -d "$p2" ] && [ -d "$p3" ] || return 1
  [ -d "/sys/block/$name/${name}4" ] && return 1
  start=$(cat "$p1/start"); size=$(cat "$p1/size")
  [ "$start" = 40 ] && [ "$size" = 409600 ] || return 1
  start=$(cat "$p2/start"); size=$(cat "$p2/size")
  [ "$start" = 409640 ] && [ "$size" = 500152240 ] || return 1
  start=$(cat "$p3/start"); size=$(cat "$p3/size")
  [ "$start" = 500561880 ] && [ "$size" = 262144 ] || return 1
  fstype=$(lsblk -dnpo FSTYPE "/dev/${name}1" 2>/dev/null | tr -d ' ')
  label=$(lsblk -dnpo LABEL "/dev/${name}1" 2>/dev/null)
  [ "$fstype" = vfat ] && [ "$label" = EFI ] || return 1
  fstype=$(lsblk -dnpo FSTYPE "/dev/${name}2" 2>/dev/null | tr -d ' ')
  [ "$fstype" = cs_fvault2 ] || return 1
  fstype=$(lsblk -dnpo FSTYPE "/dev/${name}3" 2>/dev/null | tr -d ' ')
  label=$(lsblk -dnpo LABEL "/dev/${name}3" 2>/dev/null)
  [ "$fstype" = hfsplus ] && [ "$label" = "Boot OS X" ] || return 1
  return 0
}

# Same fingerprint for a loop device (TRAN may be empty; skip USB/removable).
fingerprint_ok_loop() {
  local disk=$1 name p1 p2 p3 start size fstype label ptuuid
  name=$(sysfs_name "$disk") || return 1
  [ -e "/sys/block/$name" ] || return 1
  [ "$(cat "/sys/block/$name/size")" = "$EXPECTED_SECTORS" ] || return 1
  ptuuid=$(lsblk -dnpo PTUUID "/dev/$name" 2>/dev/null | tr -d ' ')
  [ "$ptuuid" = "$EXPECTED_PTUUID" ] || return 1
  p1=/sys/block/$name/${name}p1
  # loop partitions are namepN; fallback to nameN
  if [ ! -d "$p1" ]; then p1=/sys/block/$name/${name}1; fi
  if [ -d "/sys/block/$name/${name}p1" ]; then
    p1=/sys/block/$name/${name}p1
    p2=/sys/block/$name/${name}p2
    p3=/sys/block/$name/${name}p3
    [ -d "/sys/block/$name/${name}p4" ] && return 1
  else
    p1=/sys/block/$name/${name}1
    p2=/sys/block/$name/${name}2
    p3=/sys/block/$name/${name}3
    [ -d "/sys/block/$name/${name}4" ] && return 1
  fi
  [ -d "$p1" ] && [ -d "$p2" ] && [ -d "$p3" ] || return 1
  start=$(cat "$p1/start"); size=$(cat "$p1/size")
  [ "$start" = 40 ] && [ "$size" = 409600 ] || return 1
  start=$(cat "$p2/start"); size=$(cat "$p2/size")
  [ "$start" = 409640 ] && [ "$size" = 500152240 ] || return 1
  start=$(cat "$p3/start"); size=$(cat "$p3/size")
  [ "$start" = 500561880 ] && [ "$size" = 262144 ] || return 1
  return 0
}

loop_part() {
  local loop=$1 n=$2
  # /dev/loop0 -> /dev/loop0p1
  if [ -b "${loop}p${n}" ]; then
    printf '%s' "${loop}p${n}"
    return 0
  fi
  return 1
}

list_candidate_disks() {
  local p name
  for p in /dev/disk/by-id/usb-*; do
    case "$p" in *-part*) continue ;; esac
    [ -b "$p" ] || continue
    name=$(sysfs_name "$p") || continue
    printf '%s\n' "/dev/$name"
  done
  for p in /sys/block/sd*; do
    name=$(basename "$p")
    printf '%s\n' "/dev/$name"
  done
}

find_card() {
  local d name seen="" found=""
  if [ -n "$DEVICE_ARG" ]; then
    [ -b "$DEVICE_ARG" ] || die "$DEVICE_ARG is not a block device"
    name=$(sysfs_name "$DEVICE_ARG") || die "$DEVICE_ARG is a partition; give the whole disk"
    if fingerprint_ok "/dev/$name"; then
      printf '%s' "/dev/$name"
      return 0
    fi
    die "$DEVICE_ARG does not match the 256 GB Apple FileVault 2 SD card fingerprint (refusing to read it)"
  fi
  while read -r d; do
    name=$(sysfs_name "$d") || continue
    case " $seen " in *" $name "*) continue ;; esac
    seen+=" $name"
    if fingerprint_ok "/dev/$name"; then
      if [ -n "$found" ] && [ "$found" != "/dev/$name" ]; then
        die "more than one disk matched the card fingerprint: $found and /dev/$name"
      fi
      found=/dev/$name
    fi
  done < <(list_candidate_disks | sort -u)
  [ -n "$found" ] || die "256 GB Apple FileVault 2 SD card not found (expected GPT $EXPECTED_PTUUID, $EXPECTED_SECTORS sectors). Re-seat it in the reader and retry, or use --image."
  printf '%s' "$found"
}

stable_path() {
  local name=$1 p
  p=/dev/disk/by-id/usb-Generic_STORAGE_DEVICE-0:0
  if [ -b "$p" ] && [ "$(readlink -f "$p")" = "/dev/$name" ]; then
    printf '%s' "$p"
    return 0
  fi
  for p in /dev/disk/by-id/usb-*; do
    case "$p" in *-part*) continue ;; esac
    [ -b "$p" ] || continue
    if [ "$(readlink -f "$p")" = "/dev/$name" ]; then
      printf '%s' "$p"
      return 0
    fi
  done
  printf '%s' "/dev/$name"
}

refuse_if_internal() {
  local name=$1
  case "$name" in
    sda|sdb|sdc) die "/dev/$name is an internal disk; refusing" ;;
  esac
}

# Verify a raw image's size and GPT without root.
image_fingerprint_ok() {
  local img=$1
  python3 - "$img" "$EXPECTED_BYTES" "$EXPECTED_PTUUID" <<'PY'
import sys, struct, uuid
from pathlib import Path

path, expected_bytes, expected_ptuuid = sys.argv[1], int(sys.argv[2]), sys.argv[3]
p = Path(path)
if not p.is_file():
    sys.stderr.write(f"ERROR: image not found: {path}\n")
    sys.exit(1)
size = p.stat().st_size
if size != expected_bytes:
    sys.stderr.write(
        f"ERROR: {path} is {size} bytes, expected {expected_bytes} "
        f"(incomplete dump? finish dump-apple-sd-to-pictor.sh first)\n"
    )
    sys.exit(1)

def gpt_guid(b):
    # GPT GUIDs are mixed-endian (first three fields little-endian).
    return str(uuid.UUID(bytes_le=b))

with open(path, "rb") as f:
    f.seek(512)
    hdr = f.read(92)
if hdr[0:8] != b"EFI PART":
    sys.stderr.write("ERROR: image does not have a GPT header at LBA 1\n")
    sys.exit(1)
disk_guid = gpt_guid(hdr[56:72])
if disk_guid != expected_ptuuid:
    sys.stderr.write(f"ERROR: image GPT UUID is {disk_guid}, expected {expected_ptuuid}\n")
    sys.exit(1)
part_lba, = struct.unpack_from("<Q", hdr, 72)
num_parts, = struct.unpack_from("<I", hdr, 80)
part_size, = struct.unpack_from("<I", hdr, 84)
with open(path, "rb") as f:
    f.seek(part_lba * 512)
    entries = f.read(num_parts * part_size)

# type GUIDs
EFI = "c12a7328-f81f-11d2-ba4b-00a0c93ec93b"
CS  = "53746f72-6167-11aa-aa11-00306543ecac"
BOOT = "426f6f74-0000-11aa-aa11-00306543ecac"
used = []
for i in range(num_parts):
    e = entries[i * part_size:(i + 1) * part_size]
    typ = gpt_guid(e[0:16])
    if typ == "00000000-0000-0000-0000-000000000000":
        continue
    start, end = struct.unpack_from("<QQ", e, 32)
    used.append((i + 1, typ, start, end - start + 1))
if len(used) != 3:
    sys.stderr.write(f"ERROR: image has {len(used)} GPT partitions, expected 3\n")
    sys.exit(1)
expect = [
    (1, EFI, 40, 409600),
    (2, CS, 409640, 500152240),
    (3, BOOT, 500561880, 262144),
]
for got, exp in zip(used, expect):
    if got != exp:
        sys.stderr.write(f"ERROR: image partition {got[0]} is {got[1:]} expected {exp[1:]}\n")
        sys.exit(1)
sys.exit(0)
PY
}


find_fvdemount() {
  local c
  for c in \
      "$USER_HOME/$LOCAL_FVDEMOUNT_REL" \
      /home/user/Documents/Grok_Automation/libfvde-fuse/bin/fvdemount \
      "$(command -v fvdemount 2>/dev/null || true)"
  do
    [ -n "$c" ] && [ -x "$c" ] || continue
    if fvdemount_has_fuse "$c"; then
      printf '%s' "$c"
      return 0
    fi
  done
  return 1
}

fvdemount_has_fuse() {
  local bin=$1 libs
  [ -x "$bin" ] || return 1
  # Working builds are linked to libfuse/libfuse3, or a static binary that
  # contains a FUSE session (libfvde 20260923+). Avoid "cmd | grep -q" under
  # pipefail (the writer can get SIGPIPE and fail the pipeline).
  libs=$(ldd "$bin" 2>/dev/null || true)
  case "$libs" in
    *libfuse.so*|*libfuse3.so*) return 0 ;;
  esac
  grep -a -q fuse_session "$bin"
}

fvdemount_hint() {
  cat <<EOF
Ubuntu 26.04's packaged fvdemount (libfvde-utils 20240502) cannot mount:
it was built with FUSE3 but the tools lack HAVE_LIBFUSE3, so they error
with "No sub system to mount FVDE format."

A working build is expected at:
  $USER_HOME/$LOCAL_FVDEMOUNT_REL
Rebuild (libfuse3-dev is already installed on Tower5810):
  cd \$HOME/Documents/Grok_Automation/libfvde-fuse-src/libfvde-20260923
  ./configure --prefix=\$HOME/Documents/Grok_Automation/libfvde-fuse --disable-python --enable-static-executables
  make -j\$(nproc) && make install

\`sudo apt install libfvde-utils\` is not sufficient on this Ubuntu.
EOF
}

hfsplus_module_ok() {
  [ -e /lib/modules/$(uname -r)/kernel/fs/hfsplus/hfsplus.ko.zst ] \
    || [ -e /lib/modules/$(uname -r)/kernel/fs/hfsplus/hfsplus.ko ]
}

is_mounted() {
  local mp=$1
  findmnt -n "$mp" >/dev/null 2>&1
}

# --- unmount ---
do_unmount() {
  local data_mnt fvde_mnt boot_mnt loop_disk loop_inner
  if [ ! -f "$STATE" ]; then
    # Best-effort cleanup of the default paths.
    data_mnt=$MOUNTPOINT
    fvde_mnt=$RUN_DIR/fvde
    boot_mnt=$RUN_DIR/boot
    loop_disk=
    loop_inner=
  else
    # shellcheck disable=SC1090
    . "$STATE"
    data_mnt=${DATA_MNT:-$MOUNTPOINT}
    fvde_mnt=${FVDE_MNT:-$RUN_DIR/fvde}
    boot_mnt=${BOOT_MNT:-$RUN_DIR/boot}
    loop_disk=${LOOP_DISK:-}
    loop_inner=${LOOP_INNER:-}
  fi
  if [ "$DRY_RUN" = 1 ]; then
    log "DRY RUN unmount:"
    log "  inner HFS+: $data_mnt"
    log "  fvdemount:  $fvde_mnt"
    log "  Boot OS X:  $boot_mnt"
    [ -n "$loop_inner" ] && log "  inner loop: $loop_inner"
    [ -n "$loop_disk" ] && log "  image loop: $loop_disk"
    log "  state:      $STATE"
    exit 0
  fi
  [ "$(id -u)" -eq 0 ] || die "run unmount with sudo"
  # Unmount in reverse order. Ignore "not mounted".
  if is_mounted "$data_mnt"; then
    umount -d "$data_mnt" 2>/dev/null || umount "$data_mnt" || die "could not unmount $data_mnt"
    log "Unmounted $data_mnt"
  fi
  if is_mounted "$fvde_mnt"; then
    if command -v fusermount3 >/dev/null 2>&1; then
      fusermount3 -u "$fvde_mnt" 2>/dev/null || umount "$fvde_mnt" || die "could not unmount $fvde_mnt"
    else
      umount "$fvde_mnt" || die "could not unmount $fvde_mnt"
    fi
    log "Unmounted $fvde_mnt"
  fi
  if is_mounted "$boot_mnt"; then
    umount "$boot_mnt" || die "could not unmount $boot_mnt"
    log "Unmounted $boot_mnt"
  fi
  if [ -n "$loop_inner" ] && [ -b "$loop_inner" ]; then
    losetup --detach "$loop_inner" 2>/dev/null || true
  fi
  if [ -n "$loop_disk" ] && [ -b "$loop_disk" ]; then
    losetup --detach "$loop_disk" || die "could not detach $loop_disk"
    log "Detached $loop_disk"
  fi
  rm -f "$STATE" "$RUN_DIR/EncryptedRoot.plist.wipekey"
  rmdir "$fvde_mnt" "$boot_mnt" "$data_mnt" 2>/dev/null || true
  rmdir "$RUN_DIR" 2>/dev/null || true
  log "Unmount complete."
}

write_state() {
  umask 077
  cat > "$STATE" <<EOF
DATA_MNT=$DATA_MNT
FVDE_MNT=$FVDE_MNT
BOOT_MNT=$BOOT_MNT
LOOP_DISK=${LOOP_DISK:-}
LOOP_INNER=${LOOP_INNER:-}
SOURCE=$SOURCE
MODE_SRC=$MODE_SRC
RUN_AS=$RUN_AS
EOF
}

ensure_hfsplus() {
  if grep -qw hfsplus /proc/filesystems; then
    return 0
  fi
  if [ "$(id -u)" -eq 0 ]; then
    modprobe hfsplus || die "could not load the hfsplus kernel module"
  else
    die "hfsplus filesystem is not loaded (module is present; the real mount will modprobe it)"
  fi
}

mount_hfsplus_ro() {
  local src=$1 dest=$2
  mkdir -p "$dest"
  # Options verified from this kernel's hfsplus.ko (opt_uid, opt_gid, and
  # the ",umask=%o,uid=%u,gid=%u" banner). Not using norecovery/noload
  # (those are not hfsplus options) or force (that is for write access to
  # a journaled volume; the driver already leaves journaled volumes ro).
  mount -t hfsplus -o "ro,uid=$RUN_UID,gid=$RUN_GID" "$src" "$dest"
}

find_wipekey_in() {
  local root=$1
  # Usual place: Boot OS X / Recovery cache.
  find "$root" -xdev -type f -name 'EncryptedRoot.plist.wipekey' 2>/dev/null | head -1
}


# --- unmount takes precedence ---
if [ "$MODE" = unmount ]; then
  do_unmount
  exit 0
fi

# --- locate fvdemount (also for dry-run, so the plan is honest) ---
FVDEMOUNT=
if FVDEMOUNT=$(find_fvdemount); then
  :
else
  FVDEMOUNT=
fi

# --- identify source ---
LOOP_DISK=
LOOP_INNER=
SOURCE=
MODE_SRC=
BOOT_DEV=
WHOLE_DEV=
NAME=

if [ "$IMAGE_MODE" = 1 ]; then
  MODE_SRC=image
  [ -e "$IMAGE" ] || die "image not found: $IMAGE"
  [ -f "$IMAGE" ] || die "$IMAGE is not a regular file"
  image_fingerprint_ok "$IMAGE" || exit 1
  SOURCE=$IMAGE
else
  MODE_SRC=device
  WHOLE_DEV=$(find_card)
  NAME=$(sysfs_name "$WHOLE_DEV")
  refuse_if_internal "$NAME"
  SOURCE=$(stable_path "$NAME")
fi

DATA_MNT=$MOUNTPOINT
FVDE_MNT=$RUN_DIR/fvde
BOOT_MNT=$RUN_DIR/boot

log "Source: $SOURCE ($MODE_SRC)"
if [ "$MODE_SRC" = device ]; then
  log "  $SOURCE -> /dev/$NAME  GPT $EXPECTED_PTUUID  $EXPECTED_BYTES bytes"
  lsblk -o NAME,SIZE,TYPE,FSTYPE,LABEL,PARTLABEL,UUID,TRAN,RM "/dev/$NAME"
else
  log "  image size $EXPECTED_BYTES, GPT $EXPECTED_PTUUID"
fi
log "Mountpoint: $DATA_MNT (inner HFS+, read-only, uid=$RUN_UID gid=$RUN_GID for $RUN_AS)"
log "FileVault 2 offset: $FVDE_OFFSET bytes (sector 409640)"
if [ -n "$FVDEMOUNT" ]; then
  log "fvdemount: $FVDEMOUNT ($($FVDEMOUNT -V 2>&1 | head -1))"
else
  log "fvdemount: not found (or Ubuntu package that cannot mount)"
  fvdemount_hint
fi
if hfsplus_module_ok; then
  log "hfsplus: kernel module present ($(uname -r))"
else
  log "WARNING: hfsplus kernel module not found for $(uname -r)"
fi
if grep -qw hfsplus /proc/filesystems; then
  log "hfsplus: already loaded"
else
  log "hfsplus: not loaded yet (will modprobe on the real mount)"
fi

if [ "$DRY_RUN" = 1 ]; then
  log "DRY RUN: no mounts, no loop devices, card/image not unlocked."
  if [ "$(id -u)" -ne 0 ]; then
    log "Note: the real mount needs sudo (losetup, mount, and the FileVault password prompt)."
  fi
  if [ -z "$FVDEMOUNT" ]; then
    exit 1
  fi
  exit 0
fi

[ "$(id -u)" -eq 0 ] || die "run with sudo (or use --dry-run / --help)"
[ -n "$FVDEMOUNT" ] || { fvdemount_hint; exit 1; }

if [ -f "$STATE" ] || is_mounted "$DATA_MNT" || is_mounted "$FVDE_MNT"; then
  die "already mounted (or leftover state in $STATE). First: sudo bash $0 --unmount"
fi

ensure_hfsplus
mkdir -p "$RUN_DIR" "$FVDE_MNT" "$BOOT_MNT" "$DATA_MNT"
chmod 0755 "$RUN_DIR" "$DATA_MNT"

# Attach a read-only loop for an image so partitions are visible.
if [ "$MODE_SRC" = image ]; then
  LOOP_DISK=$(losetup --partscan --read-only --find --show "$SOURCE") \
    || die "losetup failed for $SOURCE"
  log "Loop: $LOOP_DISK (read-only, partscan)"
  # udev may need a moment to create partition nodes
  sleep 0.5
  if [ ! -b "${LOOP_DISK}p1" ]; then
    partx --update "$LOOP_DISK" 2>/dev/null || true
    sleep 0.5
  fi
  fingerprint_ok_loop "$LOOP_DISK" || { losetup --detach "$LOOP_DISK"; die "loop $LOOP_DISK did not match the card fingerprint; refusing"; }
  WHOLE_DEV=$LOOP_DISK
  BOOT_DEV=$(loop_part "$LOOP_DISK" 3) || { losetup --detach "$LOOP_DISK"; die "no partition 3 on $LOOP_DISK"; }
else
  [ "$(cat "/sys/block/$NAME/size")" = "$EXPECTED_SECTORS" ] || die "card size changed (reader may have dropped it); refusing"
  BOOT_DEV=/dev/${NAME}3
  [ -b "$BOOT_DEV" ] || die "missing $BOOT_DEV"
fi

# Record enough state that --unmount can clean up even if we fail later.
write_state

cleanup_on_error() {
  log "Mount did not finish; cleaning up."
  MODE=unmount
  DRY_RUN=0
  do_unmount || true
}

# --- Boot OS X (wipekey) ---
WIPEKEY=
if [ -n "$WIPEKEY_ARG" ]; then
  [ -f "$WIPEKEY_ARG" ] || die "--wipekey file not found: $WIPEKEY_ARG"
  WIPEKEY=$WIPEKEY_ARG
else
  mount_hfsplus_ro "$BOOT_DEV" "$BOOT_MNT" || { cleanup_on_error; die "could not mount Boot OS X ($BOOT_DEV) read-only"; }
  found=$(find_wipekey_in "$BOOT_MNT")
  if [ -n "$found" ]; then
    cp -a "$found" "$RUN_DIR/EncryptedRoot.plist.wipekey"
    chmod 0600 "$RUN_DIR/EncryptedRoot.plist.wipekey"
    WIPEKEY=$RUN_DIR/EncryptedRoot.plist.wipekey
    log "Found wipekey: $found"
  else
    log "No EncryptedRoot.plist.wipekey on Boot OS X; fvdemount will be tried without -e."
  fi
  umount "$BOOT_MNT" || true
fi

# --- fvdemount ---
FV_ARGS=()
FV_ARGS+=(-o "$FVDE_OFFSET")
if [ -n "$WIPEKEY" ]; then
  FV_ARGS+=(-e "$WIPEKEY")
fi

# Do not pass -p: fvdemount prompts "Password" on the terminal (verified on
# the 20260923 binary: fvdetools_prompt_for_password). -u would disable that.
# --recovery uses -r; the value is briefly visible in the process list.
if [ "$RECOVERY" = 1 ]; then
  printf 'FileVault recovery password: ' >&2
  # shellcheck disable=SC2162
  read -rs RECOVERY_PW
  printf '\n' >&2
  [ -n "$RECOVERY_PW" ] || { cleanup_on_error; die "empty recovery password"; }
  FV_ARGS+=(-r "$RECOVERY_PW")
fi

log "Unlocking with $FVDEMOUNT (you will be prompted for the FileVault password unless --recovery was used)..."
set +e
"$FVDEMOUNT" "${FV_ARGS[@]}" "$SOURCE" "$FVDE_MNT"
fv_rc=$?
set -e
# Drop the recovery password from this shell as soon as fvdemount returns.
unset RECOVERY_PW || true

if [ "$fv_rc" -ne 0 ]; then
  cleanup_on_error
  die "fvdemount failed (exit $fv_rc)"
fi
if ! is_mounted "$FVDE_MNT"; then
  cleanup_on_error
  die "fvdemount exited 0 but $FVDE_MNT is not mounted"
fi

# Discover the decrypted volume node (libyal names it fvde1, fvde2, ...).
FVDE_NODE=
for p in "$FVDE_MNT"/fvde[0-9]* "$FVDE_MNT"/*; do
  [ -e "$p" ] || continue
  case "$p" in
    "$FVDE_MNT"/fvde[0-9]*) FVDE_NODE=$p; break ;;
  esac
done
if [ -z "$FVDE_NODE" ]; then
  log "Contents of $FVDE_MNT:"
  ls -la "$FVDE_MNT" || true
  cleanup_on_error
  die "no fvdeN node under $FVDE_MNT"
fi
log "Decrypted volume: $FVDE_NODE"

# --- inner HFS+ ---
# Prefer a direct hfsplus mount of the FUSE file. If the kernel rejects a
# FUSE-backed loop, set up an explicit read-only loop and try that.
if ! mount_hfsplus_ro "$FVDE_NODE" "$DATA_MNT" 2>/tmp/mount-apple-sd.mnt.err; then
  if ! LOOP_INNER=$(losetup --read-only --find --show "$FVDE_NODE"); then
    cat /tmp/mount-apple-sd.mnt.err >&2 || true
    cleanup_on_error
    die "could not mount $FVDE_NODE as hfsplus and losetup also failed"
  fi
  write_state
  if ! mount_hfsplus_ro "$LOOP_INNER" "$DATA_MNT" 2>>/tmp/mount-apple-sd.mnt.err; then
    cat /tmp/mount-apple-sd.mnt.err >&2 || true
    cleanup_on_error
    die "could not mount inner filesystem as hfsplus (see errors above)"
  fi
fi
rm -f /tmp/mount-apple-sd.mnt.err
write_state

if [ -n "${SUDO_USER:-}" ] && [ "$SUDO_USER" != root ]; then
  # The mountpoint directory itself should be traversable by David.
  chown "$SUDO_USER:" "$DATA_MNT" 2>/dev/null || true
fi

log "Mounted read-only at $DATA_MNT"
log "When finished: sudo bash $0 --unmount"
