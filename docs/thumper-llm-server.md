# Thumper LLM server (headless llama.cpp on the TITAN Xp)

**Host:** `thumper.local` · Dell Precision **T5610** (8SNZK02) · 2× Xeon E5-2603 v2 · 32 GiB · NVIDIA **TITAN Xp** (GP102, sm_61, 12 GB)  
**Status:** design + ISO build ready (2026-12-05). Not yet installed on Thumper.  
**Build tree:** `scripts/thumper-llm-iso/` (this repo) · working copy on Tower5810: `~/Documents/Grok_Automation/llm-asm-thumper/server-iso/`  
**Related:** `docs/thumper-inventory.md` (disk serials, NICs), `docs/thumper-gpu.md` (thermal policy), `docs/thumper-storage.md` (ZFS data pool)

---

## Three-machine layout

| Machine | Role | Power |
|---|---|---|
| **Tower5810** | Workstation / human console; builds the Thumper ISO | always on while working |
| **Thumper** | On-demand compute: llama.cpp OpenAI API on `:8080` | off until needed |
| **Dell ultra compact** | Home Assistant (moves off Thumper's VMs) | always on, low power |

Home Assistant wakes Thumper when it needs to think, talks to `http://thumper.local:8080/v1`, and
cuts power when idle.

> Note: `AGENTS.md` / McFloater still describe Thumper as the HA master node. That changes with this plan; update `~/Documents/McFloater/docs/thumper-master-node.md` when HA actually moves.

## Why not bare-metal llm.asm or a custom kernel

- `llm.asm` 00-engine only drives Ampere (GSP) GPUs. A TITAN Xp port would take months and run at boot clocks (study: `~/Documents/Grok_Automation/llm-asm-thumper/PORT-TITANXP.md`).
- A custom kernel gains nothing for GPU-bound inference and breaks prebuilt NVIDIA modules. Stock Ubuntu LTS
  + `linux-modules-nvidia-580-server-generic` ships signed, prebuilt modules for every LTS kernel update.
- **580 is NVIDIA's last driver branch that supports Pascal**; **CUDA 12.9 is the last toolkit that compiles sm_61** (CUDA 13 dropped it).

## What the ISO installs

| Item | Detail |
|---|---|
| OS | Ubuntu Server **24.04.5** minimal, GA kernel `linux-generic` (6.8), **ext4** root (no ZFS root), swap file 4 GiB |
| Disk | Only the disk matching `BOOT_DISK_SERIAL` (default `*EI49N15181060A75D` = SK hynix SH920 256 GB). Never `/dev/sdX`. No match → install aborts, nothing written. **WD data disks (`user-data-pool`, `TVLAND1`) are not touched.** |
| NVIDIA | `nvidia-headless-no-dkms-580-server`, `nvidia-utils-580-server`, `linux-modules-nvidia-580-server-generic`, `nvidia-persistenced` enabled |
| llama.cpp | `/opt/llama` (tag `b13019`, CUDA 12.9 sm_61, AVX/F16C, no AVX2/FMA) with bundled cudart/cublas/cublasLt |
| Service | `llama-server.service` (user `llama`) → `/usr/local/sbin/llama-numa-launch` |
| Config | `/etc/llama/llama.env` (model, ctx, port, threads, NUMA policy) |
| Model | `/var/lib/llama/models/` — fetched after install with `sudo llama-fetch-model` (default **Qwen3-8B Q4_K_M**, 4.7 GiB, sha256-pinned) |
| Access | SSH key only (Tower5810 `~/.ssh/id_rsa.pub`), user `user` with passwordless sudo; console password in `out/<host>/credentials.txt` on Tower5810 |
| Network | DHCP on every wired port, all optional (one link is enough for boot), or static on one MAC |

## Build the ISO (Tower5810)

```bash
cd ~/Documents/IndianaDell/scripts/thumper-llm-iso   # or the Grok_Automation working copy
make iso
ls -l out/*.iso; cat out/*.iso.sha256
cat out/thumper/credentials.txt
```

Steps `make iso` runs (each idempotent, cached in `cache/`):

1. `scripts/fetch-iso.sh` – download Ubuntu 24.04.5 live-server, verify `SHA256SUMS` signature (gpgv) and checksum.
2. `scripts/build-llama.sh` – build llama.cpp at the pinned commit inside `nvidia/cuda:12.9.1-devel-ubuntu24.04` (docker) → `out/llama-thumper.tar.gz`.
3. `scripts/gen-autoinstall.sh` – render `out/<host>/nocloud/user-data` + `llama.env` from `config.env`.
4. `scripts/remaster.sh` – xorriso: add `/nocloud`, `/thumper` payload, default GRUB entry `autoinstall ds=nocloud;s=/cdrom/nocloud/`, replay the original boot records.

Optional: `make model` (download the GGUF into `cache/models/`), `BAKE_MODEL=1` to put it on the ISO,
`make smoke` (QEMU autoinstall test, no GPU).

## Install on Thumper

```bash
# Tower5810: write the stick (check the by-id name twice)
lsblk -d -o NAME,MODEL,SERIAL,SIZE,TRAN
sudo dd if=out/thumper-llm-server-24.04.5-amd64.iso of=/dev/disk/by-id/usb-XXXX bs=4M conv=fsync status=progress
```

1. BIOS (T5610): UEFI boot, Secure Boot off (or enroll MOK later), boot once from USB (F12).
2. The default GRUB entry autoinstalls after 10 s (needs internet for the NVIDIA packages) and powers off.
3. Remove the stick, power on, then:

```bash
ssh user@thumper.local
nvidia-smi                                   # TITAN Xp, driver 580.x
sudo llama-fetch-model                       # or --from /mnt/usb/Qwen3-8B-Q4_K_M.gguf
journalctl -u llama-server -b | grep -E 'NUMA|listening'
curl -s http://thumper.local:8080/v1/models
```

Existing data disks can be imported afterwards if wanted (`sudo apt install zfsutils-linux && sudo zpool import user-data-pool`).

## Make a duplicate

```bash
cp config.env config.thumper2.env
# edit: HOSTNAME=thumper2, BOOT_DISK_SERIAL="*<serial>", NET_MODE/NET_MAC/NET_ADDRESS
make iso CONFIG=config.thumper2.env          # out/thumper2-llm-server-24.04.5-amd64.iso
```

Get the target disk serial from any live session: `lsblk -d -o NAME,MODEL,SERIAL,SIZE`.

## NUMA pinning

The T5610 has two sockets (node 0: CPUs 0–3, node 1: CPUs 4–7). The TITAN Xp hangs off one socket's
PCIe root. `llama-numa-launch` reads `/sys/bus/pci/devices/<gpu>/numa_node` at every start and runs

```bash
numactl --cpunodebind=N --membind=N /opt/llama/bin/llama-server -m ... -ngl 999 --jinja ...
```

so host buffers and threads stay on the GPU's socket (no QPI hop). If the kernel reports `-1` it starts
unpinned. Override with `LLAMA_GPU_PCI=0000:02:00.0` or `NUMA_MEM_POLICY=preferred` in `/etc/llama/llama.env`.
Node memory is uneven (CPU1 DIMMs 1866, CPU2 1333, 16 GiB each) — `membind` limits llama to 16 GiB host RAM,
which is plenty with full GPU offload.

## Read-only root (power-cut safe)

`overlayroot` is installed but **off** by default.

```bash
sudo thumper-readonly-root on && sudo reboot    # root mounted ro, writes go to tmpfs
sudo thumper-readonly-root status
sudo overlayroot-chroot                          # make persistent changes while ON
sudo thumper-readonly-root off && sudo reboot
```

Fetch the model **before** turning it on (it lives on the root fs). With it on, smart-plug power cuts cannot
corrupt the root filesystem. Build with `READONLY_ROOT=1` to enable it at install.

## Fast boot

GRUB timeout 1 s, `multi-user.target`, snapd/ModemManager/multipath purged, `motd-news`/apport off,
`systemd-networkd-wait-online --any --timeout=20`, and a first-boot one-shot that sets `MODULES=dep` in
initramfs-tools (done on the real hardware, not in the installer chroot), then disables cloud-init.
Measure with `systemd-analyze` and `systemd-analyze blame`.

## Power / wake

- **On:** HA triggers David's **PCIe ESP power card** (shorts the front-panel power header, reads the power LED),
  or a smart plug with BIOS **AC power recovery: On**. Wake-on-LAN also works on Linux (`ethtool -s <if> wol g`
  plus BIOS WoL) if preferred.
- **Ready check:** HA polls `http://thumper.local:8080/health` until `{"status":"ok"}` (model loaded).
- **Off:** `ssh user@thumper.local sudo poweroff` from HA (shell_command), or hard cut via plug — safe for the
  OS when read-only root is ON; otherwise a clean shutdown is preferred.
- ESP card: use a x1 slot clear of the TITAN's exhaust; in S5 the slot gives only 3.3 V aux (375 mA max per PCIe spec) — verify the T5610 supplies aux in S5.

## Home Assistant hookup

HA **2026.8+**: *Settings → Devices & services → Add integration → **llama.cpp***, URL `http://thumper.local:8080/v1`,
no API key, pick the model, enable *Assist* device control. `--jinja` makes llama-server honour OpenAI `tools`,
so Assist can call HA intents. (The built-in *OpenAI* integration cannot use a custom base URL.)

## Model choice (12 GB VRAM)

| Model | Size | Notes |
|---|---|---|
| **Qwen3-8B Q4_K_M** (default) | 4.7 GiB | good tool calling, leaves room for 16K+ context |
| Qwen3-14B Q4_K_M | ~8.4 GiB | better quality; ctx ~8K to stay in 12 GB |
| Qwen3-4B Q4_K_M | ~2.4 GiB | fastest responses for voice |

Change `MODEL_FILE`/`MODEL_URL`/`MODEL_SHA256` in `config.env` (or `/etc/llama/llama.env` on the box) and run `sudo llama-fetch-model`.
