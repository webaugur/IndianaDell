# Thumper LLM server ISO

Unattended Ubuntu Server 24.04 installer for **Thumper** (Dell Precision T5610, TITAN Xp) as a
dedicated llama.cpp inference box. One `make iso` builds a USB-bootable ISO; duplicates are one
config file each. Full write-up: IndianaDell `docs/thumper-llm-server.md`.

| Piece | Choice |
|---|---|
| Base | `ubuntu-24.04.5-live-server-amd64.iso` (SHA256SUMS + GPG verified), remastered with xorriso, original UEFI/BIOS boot replayed |
| Install | subiquity autoinstall (`/nocloud`), ubuntu-server-minimal, GA kernel `linux-generic` (6.8), ext4 root (curtin `direct` layout) on the disk matched by **serial/model only** |
| NVIDIA | `linux-modules-nvidia-580-server-generic` + `nvidia-headless-no-dkms-580-server` + `nvidia-utils-580-server` (prebuilt, no DKMS); `nvidia-persistenced` enabled. 580 = last branch with Pascal |
| llama.cpp | tag `b13019`, built in `nvidia/cuda:12.9.1-devel-ubuntu24.04`, `CMAKE_CUDA_ARCHITECTURES=61`, AVX+F16C only (Ivy Bridge), static ggml; cudart/cublas/cublasLt bundled in `/opt/llama/lib` |
| Service | `llama-server.service` -> `/usr/local/sbin/llama-numa-launch`: finds the GPU's `numa_node`, `numactl --cpunodebind=N --membind=N`, `-ngl 999 --jinja` on :8080 |
| Model | not on the ISO by default (`BAKE_MODEL=0`); `llama-fetch-model` on the target (default Qwen3-8B Q4_K_M, sha256-pinned) |
| Boot | GRUB timeout 1 s, multi-user.target, snapd/ModemManager/multipath purged, wait-online `--any`, first-boot `MODULES=dep` initramfs |
| RO root | `overlayroot` installed; `READONLY_ROOT=1` or `sudo thumper-readonly-root on` |

## Build (Tower5810)

```bash
cd ~/Documents/Grok_Automation/llm-asm-thumper/server-iso
make iso                                   # -> out/thumper-llm-server-24.04.5-amd64.iso (+ .sha256)
cat out/thumper/credentials.txt            # generated console password (SSH is key-only)
```

Needs: docker, xorriso, python3, openssl, curl, gpgv. First run pulls ~4 GB of CUDA image and the 3 GB
Ubuntu ISO; later runs reuse `cache/` and `out/llama-thumper.tar.gz`.

## Duplicate

```bash
cp config.env config.thumper2.env    # edit HOSTNAME, BOOT_DISK_SERIAL, NET_*
make iso CONFIG=config.thumper2.env  # -> out/thumper2-llm-server-24.04.5-amd64.iso
```
Find a disk serial on the target first: `lsblk -d -o NAME,MODEL,SERIAL,SIZE` (from any live USB).
If no disk matches, the installer stops without touching anything.

## Write to USB (manual, double-check the device!)
```bash
lsblk -d -o NAME,MODEL,SERIAL,SIZE,TRAN     # identify the USB stick
sudo dd if=out/thumper-llm-server-24.04.5-amd64.iso of=/dev/disk/by-id/usb-XXXX bs=4M conv=fsync status=progress
```
Boot Thumper from it in UEFI mode; the default GRUB entry (10 s) autoinstalls and powers off.
Installing needs internet (NVIDIA packages come from the Ubuntu archive).

## After install
```bash
ssh user@thumper.local
sudo llama-fetch-model                      # or: sudo llama-fetch-model --from /path/model.gguf
systemctl status llama-server; journalctl -u llama-server -b | grep NUMA
curl -s http://thumper.local:8080/v1/models
```

`make smoke` runs the autoinstall in QEMU (no GPU, TCG if no /dev/kvm: slow). `make clean` removes ISOs/staging.
