#!/usr/bin/env bash
# create-pool.sh — build the Library ZFS mirror after YXG65T3K has finished
# reformatting from 520-byte to 512-byte sectors.
#
# Usage: sudo ./create-pool.sh
#
# Creates:
#   pool    Library                      mounted at /Library
#   dataset Library/thumper-hynix        raw image of the SK hynix SSD
#   dataset Library/thumper-hdd          files salvaged from Thumper hard disks
#
# Properties chosen so there are no lazy / deferred writes:
#   -O sync=always     every application write is committed through the ZIL
#                      before it completes (no delayed TXG-only writeback)
#   -O logbias=latency prefer low-latency ZIL flushes over throughput
# Disk hardware write cache is left as-is; ZFS issues SYNCHRONIZE CACHE /
# FLUSH so sync=always still reaches stable storage.
#
# Do not run this until sg_format on serial YXG65T3K has completed and
# both disks report 512-byte logical blocks via sg_readcap.

set -euo pipefail

SERIAL_A=YXG6YMXK          # already 512-byte (former SASTEST)
SERIAL_B=YXG65T3K          # was 520-byte; must be reformatted first
MODEL=HUS72303CLAR3000
WWN_A=wwn-0x5000cca0460ca600
WWN_B=wwn-0x5000cca0460b3fa8
DEV_A=/dev/disk/by-id/${WWN_A}
DEV_B=/dev/disk/by-id/${WWN_B}
POOL=Library
MOUNT=/Library
OWNER=user
GROUP=user

if [ "${EUID}" -ne 0 ]; then
  echo "error: run as root (sudo $0)" >&2
  exit 1
fi

resolve_by_serial() {
  local want="$1" name ser sg
  for blk in /sys/block/sd*; do
    name=$(basename "$blk")
    ser=$(udevadm info --query=property --name="/dev/${name}" 2>/dev/null | sed -n 's/^ID_SCSI_SERIAL=//p')
    if [ "${ser}" = "${want}" ]; then
      sg=$(basename "$(echo "${blk}"/device/scsi_generic/sg*)")
      printf '%s %s\n' "/dev/${name}" "/dev/${sg}"
      return 0
    fi
  done
  return 1
}

logical_block_size() {
  local sg="$1"
  sg_readcap "${sg}" 2>/dev/null | awk -F= '/Logical block length=/{gsub(/ bytes/,"",$2); print $2; exit}'
}

assert_safe_block() {
  local blk="$1" serial="$2"
  local base model
  base=$(basename "${blk}")
  case "${base}" in
    sda|sdb|sdc)
      echo "error: refusing to touch protected disk ${blk} (sda/sdb/sdc are off limits)" >&2
      exit 1
      ;;
  esac
  model=$(udevadm info --query=property --name="${blk}" | sed -n 's/^ID_MODEL=//p')
  if [ "${model}" != "${MODEL}" ]; then
    echo "error: ${blk} model is '${model}', expected ${MODEL}" >&2
    exit 1
  fi
  local inq
  inq=$(sg_inq -p 0x80 "$3" 2>/dev/null | tr -d '\0' | grep -o "${serial}" || true)
  if [ "${inq}" != "${serial}" ]; then
    echo "error: sg_inq serial on $3 does not match ${serial}" >&2
    exit 1
  fi
}

if [ -e /run/systemd/transient/sg-format-YXG65T3K.service ] || systemctl is-active --quiet sg-format-YXG65T3K.service 2>/dev/null; then
  echo "error: sg-format-YXG65T3K.service is still active; wait for the 520-to-512 format to finish" >&2
  systemctl status sg-format-YXG65T3K.service --no-pager >&2 || true
  exit 1
fi

if ! map_a=$(resolve_by_serial "${SERIAL_A}"); then
  echo "error: could not find disk with SCSI serial ${SERIAL_A}" >&2
  exit 1
fi
if ! map_b=$(resolve_by_serial "${SERIAL_B}"); then
  echo "error: could not find disk with SCSI serial ${SERIAL_B}" >&2
  exit 1
fi

BLK_A=${map_a% *}; SG_A=${map_a#* }
BLK_B=${map_b% *}; SG_B=${map_b#* }

assert_safe_block "${BLK_A}" "${SERIAL_A}" "${SG_A}"
assert_safe_block "${BLK_B}" "${SERIAL_B}" "${SG_B}"

if [ "$(readlink -f "${DEV_A}")" != "${BLK_A}" ]; then
  echo "error: ${DEV_A} points at $(readlink -f "${DEV_A}"), not ${BLK_A} (${SERIAL_A})" >&2
  exit 1
fi
if [ "$(readlink -f "${DEV_B}")" != "${BLK_B}" ]; then
  echo "error: ${DEV_B} points at $(readlink -f "${DEV_B}"), not ${BLK_B} (${SERIAL_B})" >&2
  exit 1
fi

LBA_A=$(logical_block_size "${SG_A}")
LBA_B=$(logical_block_size "${SG_B}")
echo "${SERIAL_A} (${BLK_A}, ${SG_A}) logical block length=${LBA_A}"
echo "${SERIAL_B} (${BLK_B}, ${SG_B}) logical block length=${LBA_B}"
if [ "${LBA_A}" != "512" ] || [ "${LBA_B}" != "512" ]; then
  echo "error: both disks must report 512-byte logical blocks before the pool is created" >&2
  echo "       If ${SERIAL_B} still shows 520, the format is not finished." >&2
  exit 1
fi

# Bail out if a FORMAT UNIT is still in progress (progress line present).
for sg in "${SG_A}" "${SG_B}"; do
  prog=$(sg_requests --progress "${sg}" 2>&1 || true)
  if echo "${prog}" | grep -qi 'progress indication'; then
    echo "error: ${sg} is still formatting:" >&2
    echo "${prog}" >&2
    exit 1
  fi
done

if zpool list -H -o name 2>/dev/null | grep -qx "${POOL}"; then
  echo "error: pool '${POOL}' already exists" >&2
  zpool status "${POOL}" >&2
  exit 1
fi

for dev in "${DEV_A}" "${DEV_B}"; do
  if findmnt --source "$(readlink -f "${dev}")" >/dev/null 2>&1; then
    echo "error: $(readlink -f "${dev}") is mounted; unmount it first" >&2
    exit 1
  fi
done

echo "Creating pool ${POOL} as a mirror of ${DEV_A} (${SERIAL_A}) and ${DEV_B} (${SERIAL_B})"
zpool create \
  -o ashift=12 \
  -O compression=zstd \
  -O atime=off \
  -O xattr=sa \
  -O acltype=posixacl \
  -O sync=always \
  -O logbias=latency \
  -m "${MOUNT}" \
  "${POOL}" \
  mirror \
  "${DEV_A}" \
  "${DEV_B}"

zfs create "${POOL}/thumper-hynix"
zfs create "${POOL}/thumper-hdd"
chown "${OWNER}:${GROUP}" "${MOUNT}/thumper-hynix" "${MOUNT}/thumper-hdd"

zpool sync "${POOL}"
echo "--- zfs get sync,logbias ${POOL} ---"
zfs get sync,logbias "${POOL}"
echo "--- zpool status ${POOL} ---"
zpool status "${POOL}"
echo "Pool ${POOL} is ready at ${MOUNT}."
