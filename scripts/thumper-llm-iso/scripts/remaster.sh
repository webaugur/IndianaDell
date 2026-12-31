#!/usr/bin/env bash
# Remaster the verified Ubuntu live-server ISO: add /nocloud (autoinstall), /thumper payload
# and a GRUB default entry that runs the autoinstall. The original El Torito/UEFI/MBR boot
# setup is replayed unchanged (xorriso -boot_image any replay).
set -euo pipefail
cd "$(dirname "$0")/.."
CONFIG=${CONFIG:-config.env}
set -a; source versions.env; source "$CONFIG"; set +a
O=out/$HOSTNAME; ISO_IN=cache/$UBUNTU_ISO; ISO_OUT=out/$HOSTNAME-llm-server-${UBUNTU_ISO#ubuntu-}
ISO_OUT=${ISO_OUT%-live-server-amd64.iso}-amd64.iso
for f in "$ISO_IN" out/llama-thumper.tar.gz "$O/nocloud/user-data" "$O/llama.env"; do [[ -f $f ]] || { echo "missing $f" >&2; exit 1; }; done
S=$O/stage; rm -rf "$S"; mkdir -p "$S/thumper/files" "$S/boot/grub"
cp out/llama-thumper.tar.gz "$O/llama.env" "$S/thumper/"
cp files/* "$S/thumper/files/"
cp versions.env "$S/thumper/"; cp "$CONFIG" "$S/thumper/config.env"
MODEL_MAP=()
if [[ ${BAKE_MODEL:-0} == 1 ]]; then
  [[ -f cache/models/$MODEL_FILE ]] || { echo "BAKE_MODEL=1 but cache/models/$MODEL_FILE missing (make model)" >&2; exit 1; }
  MODEL_MAP=(-map "$PWD/cache/models/$MODEL_FILE" "/thumper/models/$MODEL_FILE")
fi
xorriso -osirrox on -indev "$ISO_IN" -extract /boot/grub/grub.cfg "$S/boot/grub/grub.orig" 2>/dev/null
{
  echo "set timeout=10"
  echo "set default=0"
  echo
  echo "menuentry \"Install Thumper LLM server ($HOSTNAME) - AUTOINSTALL, wipes disk ${BOOT_DISK_SERIAL}${BOOT_DISK_MODEL:+ / $BOOT_DISK_MODEL}\" {"
  printf '\tset gfxpayload=keep\n\tlinux\t/casper/vmlinuz autoinstall ds=nocloud\\;s=/cdrom/nocloud/ ---\n\tinitrd\t/casper/initrd\n}\n'
  sed '/^set timeout=/d' "$S/boot/grub/grub.orig"
} > "$S/boot/grub/grub.cfg"
rm -f "$S/boot/grub/grub.orig" "$ISO_OUT"
xorriso -indev "$ISO_IN" -outdev "$ISO_OUT" \
  -compliance no_emul_toc -iso_rr_pattern off \
  -map "$PWD/$O/nocloud" /nocloud \
  -map "$PWD/$S/thumper" /thumper \
  "${MODEL_MAP[@]}" \
  -map "$PWD/$S/boot/grub/grub.cfg" /boot/grub/grub.cfg \
  -boot_image any replay 2>&1 | grep -vE '^xorriso : UPDATE' | tail -8
( cd out && sha256sum "$(basename "$ISO_OUT")" > "$(basename "$ISO_OUT").sha256" )
ls -la "$ISO_OUT"; cat "$ISO_OUT.sha256"
