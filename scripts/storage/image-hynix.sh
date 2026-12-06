#!/usr/bin/env bash
# image-hynix.sh — read-only compressed image of the SK hynix SSD after
# David moves it into Tower5810.
#
# Usage: sudo ./image-hynix.sh
#
# Locates the disk by SCSI/ATA serial ending in EI49N15181060A75D
# (~256 GB), refuses to run if any of its partitions are mounted or if
# any of its vdevs are already in an imported pool, sets the block
# device read-only, and never writes to it. It never runs zpool import:
# the SSD's bpool/rpool names would clash with Tower5810's own pools.
#
# Output (on the Library pool):
#   /Library/thumper-hynix/sk-hynix-<serial>-<date>.img.zst
#   /Library/thumper-hynix/sk-hynix-<serial>-<date>.img.zst.sha256
#   /Library/thumper-hynix/sk-hynix-<serial>-<date>.raw.sha256
#   /Library/thumper-hynix/sk-hynix-<serial>-<date>.sfdisk
#   /Library/thumper-hynix/sk-hynix-<serial>-<date>.lsblk
#
# After the image is written, this script runs `sync; zpool sync Library`
# so the compressed file is on stable storage before its checksum is
# computed. The disk write cache is left as-is; ZFS flushes it.
#
# Inspect the image later without risking a name clash:
#
#   zstd -d -k sk-hynix-<serial>-<date>.img.zst
#   sudo losetup --find --show --read-only --partscan sk-hynix-<serial>-<date>.img
#   # suppose that printed /dev/loop12
#   sudo zdb -l /dev/loop12pN          # read labels; note the pool GUID
#   sudo mkdir -p /mnt/hynix-ro
#   sudo zpool import -o readonly=on -R /mnt/hynix-ro -d /dev/loop12 <guid> newname
#   # ...look around under /mnt/hynix-ro...
#   sudo zpool export newname
#   sudo losetup -d /dev/loop12
#
# Use a new name (not bpool or rpool) and readonly=on. The -d argument
# is the loop device; import by GUID so the original pool names are not
# used.

set -euo pipefail

SERIAL_SUFFIX=EI49N15181060A75D
OUT_DIR=/Library/thumper-hynix
POOL=Library
DATE_STAMP=$(date +%Y%m%d)

if [ "${EUID}" -ne 0 ]; then
  echo "error: run as root (sudo $0)" >&2
  exit 1
fi

if ! zpool list -H -o name 2>/dev/null | grep -qx "${POOL}"; then
  echo "error: pool '${POOL}' is not imported; create it with create-pool.sh first" >&2
  exit 1
fi
if [ ! -d "${OUT_DIR}" ]; then
  echo "error: ${OUT_DIR} does not exist" >&2
  exit 1
fi

# Locate the SK hynix SSD by serial suffix. Check both ID_SERIAL and
# ID_SCSI_SERIAL / ID_SERIAL_SHORT; USB/SAS/SATA udev keys vary.
FOUND_BLK=""
FOUND_SERIAL=""
for blk in /sys/block/sd*; do
  name=$(basename "$blk")
  props=$(udevadm info --query=property --name="/dev/${name}" 2>/dev/null || true)
  for key in ID_SERIAL_SHORT ID_SCSI_SERIAL ID_SERIAL; do
    val=$(printf '%s\n' "${props}" | sed -n "s/^${key}=//p")
    case "${val}" in
      *"${SERIAL_SUFFIX}"*)
        FOUND_BLK="/dev/${name}"
        FOUND_SERIAL="${val}"
        break 2
        ;;
    esac
  done
done

if [ -z "${FOUND_BLK}" ]; then
  echo "error: no disk whose serial ends with ${SERIAL_SUFFIX} is present" >&2
  echo "       Move the SK hynix SSD into Tower5810 and run this script again." >&2
  exit 1
fi

base=$(basename "${FOUND_BLK}")
case "${base}" in
  sda|sdb|sdc)
    echo "error: refusing to touch protected disk ${FOUND_BLK} (sda/sdb/sdc are off limits)" >&2
    exit 1
    ;;
esac

# Prefer a stable by-id path for the report and for dd.
BYID=""
for id in /dev/disk/by-id/*; do
  [ -e "${id}" ] || continue
  case "${id}" in
    *-part*) continue ;;
  esac
  if [ "$(readlink -f "${id}")" = "${FOUND_BLK}" ]; then
    BYID="${id}"
    break
  fi
done
if [ -z "${BYID}" ]; then
  BYID="${FOUND_BLK}"
fi

# Strip any bus prefix so the filename uses the short serial.
SHORT_SERIAL=${FOUND_SERIAL##*_}
if [[ "${SHORT_SERIAL}" != *"${SERIAL_SUFFIX}"* ]]; then
  SHORT_SERIAL=${FOUND_SERIAL}
fi

size_bytes=$(blockdev --getsize64 "${FOUND_BLK}")
# ~256 GB; allow a generous window (200–320 GB) so a slightly different
# reported capacity still matches this stick, but a 3 TB SAS disk cannot.
if [ "${size_bytes}" -lt $((200 * 1024 * 1024 * 1024)) ] || [ "${size_bytes}" -gt $((320 * 1024 * 1024 * 1024)) ]; then
  echo "error: ${FOUND_BLK} serial looks right but size is ${size_bytes} bytes, expected ~256 GB" >&2
  exit 1
fi

echo "Found SK hynix SSD:"
echo "  block:  ${FOUND_BLK}"
echo "  by-id:  ${BYID}"
echo "  serial: ${FOUND_SERIAL}"
echo "  size:   ${size_bytes} bytes"

# Refuse if any partition or the whole disk is mounted.
mounted=0
while IFS= read -r line; do
  echo "error: mounted: ${line}" >&2
  mounted=1
done < <(lsblk -nr -o NAME,MOUNTPOINT "${FOUND_BLK}" | awk '$2 != ""')
if [ "${mounted}" -ne 0 ]; then
  echo "error: unmount every partition of ${FOUND_BLK} before imaging" >&2
  exit 1
fi
if findmnt --source "${FOUND_BLK}" >/dev/null 2>&1; then
  echo "error: ${FOUND_BLK} itself is mounted" >&2
  exit 1
fi

# Refuse if this disk (or a partition) is part of an already-imported pool.
# Do not run `zpool import` — listing imported pools is all we need.
imported=0
pool_devs=$(zpool status -P 2>/dev/null || true)
for node in $(lsblk -nr -o PATH "${FOUND_BLK}"); do
  real=$(readlink -f "${node}")
  if printf '%s\n' "${pool_devs}" | grep -Fq "${node}" || printf '%s\n' "${pool_devs}" | grep -Fq "${real}"; then
    echo "error: ${node} appears in an imported zpool; export it before imaging" >&2
    imported=1
  fi
  # Also match by-id names used in the pool config.
  for id in /dev/disk/by-id/*; do
    [ -e "${id}" ] || continue
    if [ "$(readlink -f "${id}")" = "${real}" ] && printf '%s\n' "${pool_devs}" | grep -Fq "${id}"; then
      echo "error: ${id} appears in an imported zpool; export it before imaging" >&2
      imported=1
    fi
  done
done
if [ "${imported}" -ne 0 ]; then
  zpool status -P >&2
  exit 1
fi

# Read-only for the rest of the run. Never write to this device.
blockdev --setro "${FOUND_BLK}"
ro=$(blockdev --getro "${FOUND_BLK}")
if [ "${ro}" != "1" ]; then
  echo "error: blockdev --setro ${FOUND_BLK} did not take (getro=${ro})" >&2
  exit 1
fi
echo "Set ${FOUND_BLK} read-only."

STEM="${OUT_DIR}/sk-hynix-${SHORT_SERIAL}-${DATE_STAMP}"
IMG="${STEM}.img.zst"
if [ -e "${IMG}" ]; then
  echo "error: ${IMG} already exists; not overwriting" >&2
  exit 1
fi

echo "Writing partition table and lsblk metadata..."
sfdisk -d "${FOUND_BLK}" > "${STEM}.sfdisk"
lsblk -o NAME,PATH,SIZE,TYPE,FSTYPE,LABEL,UUID,MOUNTPOINT,SERIAL,MODEL,PHY-SEC,LOG-SEC "${FOUND_BLK}" > "${STEM}.lsblk"

echo "Imaging ${BYID} -> ${IMG} (dd bs=4M | zstd -T0)..."
# conv= none on purpose: a read error should fail the script, not pad zeros.
# iflag=direct avoids polluting page cache with 256 GB of one-time data.
dd if="${BYID}" bs=4M status=progress iflag=fullblock,direct | zstd -T0 > "${IMG}"

# Flush the Library pool to stable storage *before* checksumming the
# compressed file, so the hash matches what is actually on disk.
sync
zpool sync "${POOL}"

echo "Computing SHA-256 of the compressed image (after zpool sync)..."
sha256sum "${IMG}" | tee "${IMG}.sha256"

echo "Computing SHA-256 of the raw disk (read-only, second pass)..."
# Hash via the kernel name after --setro so we only read, never write.
sha256sum "${FOUND_BLK}" | tee "${STEM}.raw.sha256"

chown user:user "${IMG}" "${IMG}.sha256" "${STEM}.raw.sha256" "${STEM}.sfdisk" "${STEM}.lsblk"

echo
echo "Done."
echo "  image:        ${IMG}"
echo "  image sha256: ${IMG}.sha256"
echo "  raw sha256:   ${STEM}.raw.sha256"
echo "  partition:    ${STEM}.sfdisk"
echo "  lsblk:        ${STEM}.lsblk"
echo "The source disk ${FOUND_BLK} was not written to and was not imported."
