#!/bin/bash
# dump-apple-sd-to-pictor.sh — slow, resume-able raw image of the 256 GB
# FileVault 2 Apple SD card, written into Pictor incoming for later sorting.
#
# Usage:
#   sudo bash dump-apple-sd-to-pictor.sh [DESTDIR]
#   bash dump-apple-sd-to-pictor.sh --dry-run [DESTDIR]
#   bash dump-apple-sd-to-pictor.sh --help
#
# Options:
#   --dest DIR      destination directory (or pass DIR as the first argument)
#   --device DEV    source device (still must match the card fingerprint)
#   --rate RATE     max transfer rate, default 10M (10 MiB/s). Also RATE=10M.
#   --dry-run       identify the card, print the plan, write nothing
#   --help          show this help
#
# This machine had no existing Pictor incoming folder, so the default dest is:
#   ~/Pictures/Pictor/incoming/apple-256g-sd-2026-11-27
# Override with --dest or a positional directory.
#
# Identifies the card by GPT UUID + size + the three Apple partitions, not by
# /dev/sdX (the letter moves). The by-id path
# /dev/disk/by-id/usb-Generic_STORAGE_DEVICE-0:0 is the Genesys Logic
# microSD reader (05e3:0751), not unique to this card, so the fingerprint is
# required and internal disks are refused.
#
# Never writes to the SD card (source is opened read-only). Prefers
# ddrescue if installed (gddrescue), otherwise a Python 3 rate-limited
# copier. Both resume after an interrupt. ionice idle + nice 19, 10 MiB/s
# default, so the ZFS rpool / spinning disk + special vdev stay usable.
set -euo pipefail

die() { echo "ERROR: $*" >&2; exit 1; }
log() { echo "$*"; }

STEM=apple-256g-sd-2026-11-27
EXPECTED_BYTES=256421920768
EXPECTED_SECTORS=500824064
EXPECTED_PTUUID=fa5defd9-fc78-4677-8601-0d51d2abc741
# sdf2 (cs_fvault2 "Documents") starts at sector 409640.
FVDE_OFFSET=$((409640 * 512))
RATE_DEFAULT=10M

usage() {
  cat <<EOF
Usage:
  sudo bash $0 [DESTDIR]
  bash $0 --dry-run [DESTDIR]
  bash $0 --help

Slow, low-priority raw dump of the 256 GB FileVault 2 Apple SD card into a
Pictor incoming folder for later sorting. Resumes if interrupted. Never
writes to the card.

Options:
  --dest DIR     destination directory
  --device DEV   source device (must still match this card's fingerprint)
  --rate RATE    max rate (default ${RATE_DEFAULT} = 10 MiB/s)
  --dry-run      identify the card and print the plan; write nothing
  --help         show this help

Default destination (no Pictor incoming folder was found on Tower5810):
  ~/Pictures/Pictor/incoming/${STEM}

Optional packages (not required):
  sudo apt install gddrescue pv libfvde-utils
  gddrescue is preferred if present (mapfile + reopen-on-error). pv is
  unused when the Python copier or ddrescue is in use. libfvde-utils is
  for later decrypt of the image, not for the dump.
EOF
}

parse_rate() {
  # 10M / 10MiB / 10m -> 10485760; 10MB -> 10000000; bare digits are bytes.
  local s=$1 n unit
  [[ "$s" =~ ^[0-9]+([KkMmGg]i?[Bb]?)?$ ]] || die "bad rate: $s"
  n=${s%%[^0-9]*}
  unit=$(printf '%s' "$s" | sed "s/^[0-9]*//")
  case "$unit" in
    "" ) printf '%s' "$n" ;;
    k|K|ki|Ki|kib|KiB|kB) printf '%s' $((n * 1024)) ;;
    m|M|mi|Mi|mib|MiB) printf '%s' $((n * 1024 * 1024)) ;;
    g|G|gi|Gi|gib|GiB) printf '%s' $((n * 1024 * 1024 * 1024)) ;;
    kb|KB) printf '%s' $((n * 1000)) ;;
    mb|MB) printf '%s' $((n * 1000 * 1000)) ;;
    gb|GB) printf '%s' $((n * 1000 * 1000 * 1000)) ;;
    *) die "bad rate unit: $s" ;;
  esac
}

DRY_RUN=0
DEST_ARG=
DEVICE_ARG=
RATE_ARG=${RATE:-$RATE_DEFAULT}

while [ $# -gt 0 ]; do
  case "$1" in
    --help|-h) usage; exit 0 ;;
    --dry-run) DRY_RUN=1; shift ;;
    --dest)
      [ $# -ge 2 ] || die "--dest needs a directory"
      DEST_ARG=$2; shift 2 ;;
    --device)
      [ $# -ge 2 ] || die "--device needs a path"
      DEVICE_ARG=$2; shift 2 ;;
    --rate)
      [ $# -ge 2 ] || die "--rate needs a value"
      RATE_ARG=$2; shift 2 ;;
    --)
      shift; break ;;
    -*)
      die "unknown option: $1 (try --help)" ;;
    *)
      [ -z "$DEST_ARG" ] || die "unexpected extra argument: $1"
      DEST_ARG=$1; shift ;;
  esac
done
[ $# -eq 0 ] || die "unexpected extra argument: $1"

RATE_BYTES=$(parse_rate "$RATE_ARG")
[ "$RATE_BYTES" -ge 65536 ] || die "rate $RATE_ARG is too small"
[ "$RATE_BYTES" -le $((200 * 1024 * 1024)) ] || die "rate $RATE_ARG is too large for a gentle dump"

if [ -n "${SUDO_USER:-}" ] && [ "$SUDO_USER" != root ]; then
  USER_HOME=$(getent passwd "$SUDO_USER" | cut -d: -f6)
  RUN_AS=$SUDO_USER
else
  USER_HOME=${HOME:-/home/user}
  RUN_AS=$(id -un)
fi
[ -n "$USER_HOME" ] && [ -d "$USER_HOME" ] || die "cannot resolve home directory"

DEST=${DEST_ARG:-$USER_HOME/Pictures/Pictor/incoming/$STEM}
# Expand a leading ~ only for the invoking user, not root's home.
case "$DEST" in
  "~/"*) DEST=$USER_HOME/${DEST#~/} ;;
esac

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

is_whole_disk() {
  local name=$1
  [ -e "/sys/block/$name" ]
}

device_bytes() {
  local name=$1
  # /sys/block/*/size is in 512-byte sectors.
  local sectors
  sectors=$(cat "/sys/block/$name/size")
  printf '%s' $((sectors * 512))
}

fingerprint_ok() {
  local disk=$1 name p1 p2 p3 start size fstype label ptuuid tran rem
  name=$(sysfs_name "$disk") || return 1
  is_whole_disk "$name" || return 1
  rem=$(cat "/sys/block/$name/removable")
  [ "$rem" = 1 ] || return 1
  tran=$(lsblk -dnpo TRAN "/dev/$name" 2>/dev/null | tr -d ' ')
  [ "$tran" = usb ] || return 1
  [ "$(device_bytes "$name")" = "$EXPECTED_BYTES" ] || return 1
  [ "$(cat "/sys/block/$name/size")" = "$EXPECTED_SECTORS" ] || return 1
  ptuuid=$(lsblk -dnpo PTUUID "/dev/$name" 2>/dev/null | tr -d ' ')
  [ "$ptuuid" = "$EXPECTED_PTUUID" ] || return 1

  p1=/sys/block/$name/${name}1
  p2=/sys/block/$name/${name}2
  p3=/sys/block/$name/${name}3
  [ -d "$p1" ] && [ -d "$p2" ] && [ -d "$p3" ] || return 1
  # Reject a fourth partition; this card has exactly three.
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

list_candidate_disks() {
  local p name
  for p in /dev/disk/by-id/usb-*; do
    case "$p" in *-part*) continue ;; esac
    [ -b "$p" ] || continue
    name=$(sysfs_name "$p") || continue
    printf '%s\n' "/dev/$name"
  done
  # Fallback if by-id is missing (reader just appeared).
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
  [ -n "$found" ] || die "256 GB Apple FileVault 2 SD card not found (expected GPT $EXPECTED_PTUUID, $EXPECTED_SECTORS sectors). Re-seat it in the reader and retry."
  printf '%s' "$found"
}

refuse_if_internal_or_mounted() {
  local disk=$1 name=$2 src mp
  case "$name" in
    sda|sdb|sdc) die "/dev/$name is an internal disk; refusing" ;;
  esac
  # Belt and braces: any non-usb or non-removable already failed fingerprint,
  # but also refuse if a partition is mounted on a system path.
  while read -r src mp; do
    [ -n "${mp:-}" ] || continue
    case "$mp" in
      /|/boot|/boot/*|/usr|/usr/*|/var|/var/*|/home|/home/*|/etc|/etc/*|"[SWAP]")
        die "$src is mounted at $mp; refusing"
        ;;
    esac
  done < <(lsblk -lnpo NAME,MOUNTPOINT "$disk" | awk 'NF==2')
}

# Walk up to an existing path so this can be used before DEST is created
# (dry-run must not mkdir).
dest_on_source() {
  local name=$1 dest=$2 src probe
  probe=$dest
  while [ ! -e "$probe" ] && [ "$probe" != "/" ] && [ -n "$probe" ]; do
    probe=$(dirname "$probe")
  done
  src=$(df -P "$probe" 2>/dev/null | awk 'NR==2 {print $1}')
  case "$src" in
    /dev/${name}|/dev/${name}[0-9]*|/dev/${name}p[0-9]*) return 0 ;;
  esac
  return 1
}

stable_src_path() {
  local name=$1
  stable_path "$name"
}

dump_tables() {
  local src=$1 dest=$2
  sfdisk -d "$src" > "$dest/$STEM.sfdisk"
  parted -s "$src" unit s print > "$dest/$STEM.parted.txt"
  parted -s "$src" unit MiB print >> "$dest/$STEM.parted.txt"
  # gdisk -l is read-only; it still writes a short banner to stdout.
  gdisk -l "$src" > "$dest/$STEM.gdisk.txt"
  {
    echo "dumped_at=$(date -R)"
    echo "source=$src"
    echo "by_id=$(stable_path "$(sysfs_name "$src")")"
    echo "bytes=$EXPECTED_BYTES"
    echo "sectors=$EXPECTED_SECTORS"
    echo "ptuuid=$EXPECTED_PTUUID"
    echo "fvde_offset_bytes=$FVDE_OFFSET"
    echo "reader=Genesys Logic microSD Card Reader 05e3:0751 (ID_SERIAL=Generic_STORAGE_DEVICE-0:0)"
    echo
    lsblk -o NAME,SIZE,TYPE,FSTYPE,LABEL,PARTLABEL,PARTUUID,UUID,TRAN,RM "$src"
    echo
    udevadm info --query=property --name="$src"
  } > "$dest/$STEM.metadata.txt"
}

python_copy() {
  local src=$1 img=$2 rate=$3
  ionice -c 3 nice -n 19 python3 - "$src" "$img" "$rate" "$EXPECTED_BYTES" <<'PY'
import os, sys, time

src_path, img_path, rate_s, expected_s = sys.argv[1:5]
rate = int(rate_s)
expected = int(expected_s)
bs = 1024 * 1024  # 1 MiB; the card size is an exact multiple of this
dontneed_every = 32 * 1024 * 1024

def advise_drop(fd, offset, length):
    if length <= 0:
        return
    if hasattr(os, "posix_fadvise") and hasattr(os, "POSIX_FADV_DONTNEED"):
        try:
            os.posix_fadvise(fd, offset, length, os.POSIX_FADV_DONTNEED)
        except OSError:
            pass

already = 0
if os.path.exists(img_path):
    already = os.path.getsize(img_path)
    if already > expected:
        sys.stderr.write(
            f"ERROR: {img_path} is {already} bytes, larger than the card ({expected})\n"
        )
        sys.exit(1)
    if already == expected:
        sys.stdout.write(f"Image already complete ({already} bytes); skipping copy.\n")
        sys.exit(0)
    if already % bs != 0:
        already = already - (already % bs)
        os.truncate(img_path, already)
        sys.stdout.write(
            f"Trimmed partial image to {already} bytes (1 MiB aligned) for resume.\n"
        )

# Source is read-only. Never open the card for write.
src_fd = os.open(src_path, os.O_RDONLY)
dst_fd = os.open(img_path, os.O_RDWR | os.O_CREAT, 0o644)
sys.stdout.write(f"Python copy: resume_at={already} rate={rate} B/s block={bs}\n")
sys.stdout.flush()

if already:
    os.lseek(src_fd, already, os.SEEK_SET)
    os.lseek(dst_fd, already, os.SEEK_SET)

copied = already
t0 = time.monotonic()
t_win = t0
bytes_win = 0
last_report = t0
last_drop = already
stalls = 0

def report(force=False):
    now = time.monotonic()
    if not force and now - last_report < 10:
        return None
    elapsed = max(now - t0, 1e-6)
    overall = (copied - already) / elapsed if copied >= already else 0
    pct = 100.0 * copied / expected
    remain = expected - copied
    eta = remain / overall if overall > 0 else 0
    sys.stdout.write(
        f"{copied}/{expected} bytes ({pct:.2f}%)  {overall/1024/1024:.2f} MiB/s  ETA {eta/3600:.2f} h\n"
    )
    sys.stdout.flush()
    return now

def card_sysfs_size():
    real = os.path.realpath(src_path)
    name = os.path.basename(real)
    path = f"/sys/block/{name}/size"
    try:
        with open(path, "r", encoding="ascii") as fh:
            return int(fh.read().strip())
    except (OSError, ValueError):
        return -1

try:
    while copied < expected:
        sectors = card_sysfs_size()
        if sectors == 0:
            sys.stderr.write(
                "ERROR: reader reported card size 0 mid-copy (device dropped). "
                "Re-seat the card and re-run; the dump will resume.\n"
            )
            sys.exit(2)
        want = min(bs, expected - copied)
        got = 0
        chunks = bytearray()
        while got < want:
            n = os.read(src_fd, want - got)
            if not n:
                break
            chunks.extend(n)
            got += len(n)
        if got != want:
            sys.stderr.write(
                f"ERROR: short read at offset {copied}: got {got}, wanted {want}. Re-run to resume.\n"
            )
            sys.exit(2)
        view = memoryview(chunks)
        wr = 0
        while wr < got:
            n = os.write(dst_fd, view[wr:got])
            if n == 0:
                stalls += 1
                if stalls > 10:
                    sys.stderr.write(f"ERROR: write stalled at offset {copied}\n")
                    sys.exit(2)
                time.sleep(0.05)
                continue
            stalls = 0
            wr += n
        copied += got
        bytes_win += got
        now = time.monotonic()
        elapsed_win = now - t_win
        if bytes_win >= rate:
            need = bytes_win / rate
            if need > elapsed_win:
                time.sleep(need - elapsed_win)
            t_win = time.monotonic()
            bytes_win = 0
        if copied - last_drop >= dontneed_every:
            advise_drop(src_fd, last_drop, copied - last_drop)
            advise_drop(dst_fd, last_drop, copied - last_drop)
            last_drop = copied
        reported = report()
        if reported:
            last_report = reported
    os.fsync(dst_fd)
finally:
    os.close(src_fd)
    os.close(dst_fd)
report(force=True)
sys.stdout.write("Copy finished.\n")
PY
}

ddrescue_copy() {
  local src=$1 img=$2 map=$3 rate=$4
  local args=() help
  help=$(ddrescue --help 2>&1) || die "ddrescue --help failed"
  args+=(--force)
  # Rate: prefer an IEC value if the help mentions max-read-rate.
  if printf '%s' "$help" | grep -q -- '--max-read-rate'; then
    args+=(--max-read-rate="$rate")
  else
    die "ddrescue is installed but has no --max-read-rate; install gddrescue 1.30 or omit it and use the Python copier"
  fi
  if printf '%s' "$help" | grep -q -- '--idirect'; then
    args+=(--idirect)
  fi
  if printf '%s' "$help" | grep -q -- '--reopen-on-error'; then
    args+=(--reopen-on-error)
  fi
  if printf '%s' "$help" | grep -q -- '--timeout'; then
    args+=(--timeout=30s)
  fi
  log "Using ddrescue ${args[*]}"
  ionice -c 3 nice -n 19 ddrescue "${args[@]}" "$src" "$img" "$map"
}

# --- identify ---
DISK=$(find_card)
NAME=$(sysfs_name "$DISK")
SRC=$(stable_src_path "$NAME")
refuse_if_internal_or_mounted "/dev/$NAME" "$NAME"

IMG=$DEST/$STEM.img
MAP=$DEST/$STEM.map
SHA=$DEST/$STEM.img.sha256

log "Card: $SRC -> /dev/$NAME"
log "  size: $EXPECTED_BYTES bytes ($EXPECTED_SECTORS x 512)  GPT $EXPECTED_PTUUID"
lsblk -o NAME,SIZE,TYPE,FSTYPE,LABEL,PARTLABEL,PARTUUID,UUID,TRAN,RM "/dev/$NAME"
log "Destination: $DEST"
log "  image: $IMG"
log "  rate: $RATE_ARG ($RATE_BYTES bytes/s)"
log "  throttle: ionice -c 3 (idle), nice -n 19"
if command -v ddrescue >/dev/null 2>&1; then
  log "  copier: ddrescue ($(command -v ddrescue)) with resume map $MAP"
else
  log "  copier: Python 3 rate-limited resume copy (gddrescue not installed)"
fi
log "  checksum: $SHA (after the image is complete)"
log "FileVault 2 partition offset for later fvdemount: $FVDE_OFFSET bytes (sector 409640)"

if dest_on_source "$NAME" "$DEST"; then
  die "destination would be on the SD card itself; refusing"
fi

if [ "$DRY_RUN" = 1 ]; then
  log "DRY RUN: no files written, card not read as a stream."
  if [ "$(id -u)" -ne 0 ]; then
    log "Note: the real dump needs sudo so it can read /dev/$NAME and write sfdisk/parted/gdisk tables."
  fi
  probe=$DEST
  while [ ! -e "$probe" ] && [ "$probe" != "/" ] && [ -n "$probe" ]; do
    probe=$(dirname "$probe")
  done
  avail=$(df -P -B1 "$probe" | awk 'NR==2 {print $4}')
  log "Free space on $(df -P "$probe" | awk 'NR==2 {print $6}'): $avail bytes (need $EXPECTED_BYTES plus a few MB for maps and checksums)"
  if [ "$avail" -lt "$EXPECTED_BYTES" ]; then
    log "WARNING: not enough free space for a full image."
    exit 1
  fi
  exit 0
fi

[ "$(id -u)" -eq 0 ] || die "run with sudo (or use --dry-run / --help)"
[ -b "$SRC" ] || die "$SRC is not a block device (card may have dropped; re-seat and retry)"
fingerprint_ok "$SRC" || die "fingerprint no longer matches; refusing to read $SRC"
[ "$(cat "/sys/block/$NAME/size")" = "$EXPECTED_SECTORS" ] || die "card size is no longer $EXPECTED_SECTORS sectors (reader may have dropped the card)"
[ "$(cat "/sys/block/$NAME/ro")" = 0 ] || log "Note: sysfs reports the card read-only; that is fine for a dump."

mkdir -p "$DEST"
DEST=$(readlink -f "$DEST")
IMG=$DEST/$STEM.img
MAP=$DEST/$STEM.map
SHA=$DEST/$STEM.img.sha256
if [ -n "${SUDO_USER:-}" ] && [ "$SUDO_USER" != root ]; then
  chown "$SUDO_USER:" "$DEST" 2>/dev/null || chown "$SUDO_USER" "$DEST"
fi

avail=$(df -P -B1 "$DEST" | awk 'NR==2 {print $4}')
have=0
[ -f "$IMG" ] && have=$(stat -c '%s' "$IMG")
need=$((EXPECTED_BYTES - have))
# A little headroom for metadata and the map/checksum.
[ "$avail" -gt $((need + 32 * 1024 * 1024)) ] || die "not enough free space in $DEST (have $avail, need about $need)"

dump_tables "$SRC" "$DEST"
if [ -n "${SUDO_USER:-}" ] && [ "$SUDO_USER" != root ]; then
  chown "$SUDO_USER:" "$DEST/$STEM.sfdisk" "$DEST/$STEM.parted.txt" "$DEST/$STEM.gdisk.txt" "$DEST/$STEM.metadata.txt" 2>/dev/null || true
fi
log "Wrote partition table dumps: $STEM.sfdisk $STEM.parted.txt $STEM.gdisk.txt $STEM.metadata.txt"

# Open the source read-only once here so a mistaken of= can never point at it
# in this script; the copiers also open O_RDONLY / ddrescue infile.
[ -r "$SRC" ] || die "cannot read $SRC"

if command -v ddrescue >/dev/null 2>&1; then
  ddrescue_copy "$SRC" "$IMG" "$MAP" "$RATE_BYTES"
else
  python_copy "$SRC" "$IMG" "$RATE_BYTES"
fi

[ -f "$IMG" ] || die "image was not created"
imgsz=$(stat -c '%s' "$IMG")
[ "$imgsz" = "$EXPECTED_BYTES" ] || die "image size $imgsz != card size $EXPECTED_BYTES (re-run to resume, or check the ddrescue map)"

if [ -f "$SHA" ]; then
  log "Checksum file already exists: $SHA (not overwritten)"
else
  log "Computing SHA-256 of the image (ionice idle, nice 19; not rate-limited)..."
  (
    cd "$DEST"
    ionice -c 3 nice -n 19 sha256sum -- "$STEM.img" > "$STEM.img.sha256.partial"
    mv -f "$STEM.img.sha256.partial" "$STEM.img.sha256"
  )
  log "Wrote $SHA"
  cat "$SHA"
fi

if [ -n "${SUDO_USER:-}" ] && [ "$SUDO_USER" != root ]; then
  chown -R "$SUDO_USER:" "$DEST" 2>/dev/null || chown -R "$SUDO_USER" "$DEST"
fi

log "Done. Image: $IMG"
log "Later decrypt (do not need the physical card): sudo apt install libfvde-utils, then"
log "  sudo fvdemount -o $FVDE_OFFSET -p 'PASSWORD' $IMG /path/to/clear"
log "  sudo mount -o loop,ro /path/to/clear/fvde1 /path/to/mnt"
log "The EncryptedRoot.plist.wipekey, if fvdemount asks for -e, is usually on the 128M Boot OS X partition in this image (loop partition 3)."
