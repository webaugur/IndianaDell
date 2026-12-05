#!/usr/bin/env bash
# Smoke-test the autoinstall in QEMU (no GPU). Boots the ISO's kernel with a serial console,
# installs to a scratch qcow2 whose serial matches BOOT_DISK_SERIAL, and logs to out/<host>/smoke.log.
# Uses KVM when /dev/kvm exists, else TCG (slow: expect 1-3 h). Never touches real disks.
set -euo pipefail
cd "$(dirname "$0")/.."
CONFIG=${CONFIG:-config.env}; set -a; source versions.env; source "$CONFIG"; set +a
O=out/$HOSTNAME; ISO=$(ls out/$HOSTNAME-llm-server-*.iso | head -1)
SER=${BOOT_DISK_SERIAL//\*/}; [[ -n $SER ]] || SER=SMOKETEST
mkdir -p "$O/smoke"; D=$O/smoke
xorriso -osirrox on -indev "$ISO" -extract /casper/vmlinuz "$D/vmlinuz" -extract /casper/initrd "$D/initrd" 2>/dev/null
rm -f "$D/disk.qcow2"; qemu-img create -q -f qcow2 "$D/disk.qcow2" 40G
cp /usr/share/OVMF/OVMF_VARS_4M.fd "$D/vars.fd"
ACC="-accel tcg,thread=multi -cpu max"; [[ -w /dev/kvm ]] && ACC="-accel kvm -cpu host"
timeout "${SMOKE_TIMEOUT:-14400}" qemu-system-x86_64 $ACC -m "${SMOKE_MEM:-3072}" -smp 4 -machine q35 \
  -drive if=pflash,format=raw,readonly=on,file=/usr/share/OVMF/OVMF_CODE_4M.fd \
  -drive if=pflash,format=raw,file="$D/vars.fd" \
  -device ahci,id=ahci -drive id=d0,if=none,file="$D/disk.qcow2",format=qcow2 -device ide-hd,drive=d0,bus=ahci.0,serial="$SER" \
  -drive file="$ISO",media=cdrom,if=none,id=cd0,readonly=on -device ide-cd,drive=cd0,bus=ahci.1 \
  -kernel "$D/vmlinuz" -initrd "$D/initrd" -append "autoinstall ds=nocloud;s=/cdrom/nocloud/ console=ttyS0,115200 ---" \
  -netdev user,id=n0 -device e1000e,netdev=n0 -display none -serial file:"$O/smoke.log" -no-reboot
echo "[smoke] QEMU exited; tail of $O/smoke.log:"; tail -20 "$O/smoke.log"
