# Chapter 19 — System changes log

One entry per change, newest first. Scripts live in `scripts/system/` (and `scripts/storage/`). They need root, so David runs them with `sudo`; the status line records whether the result has been checked.

## 2026-12-06 — Library pool, fio benches, storage scripts (Tower5810)

- **Machine:** Tower5810. Two Hitachi HUS72303CLAR3000 3 TB SAS disks were wiped (YXG65T3K low-level reformatted 520→512-byte sectors with `sg_format`, 17:05–23:44 EST; YXG6YMXK empty SASTEST signatures erased) and built as a ZFS mirror, originally named `salvage`, later renamed `Library` and mounted at `/Library`.
- **Properties:** `ashift=12`, `compression=zstd`, `sync=always`, `logbias=latency`, `acltype=posixacl`. Datasets `Library/thumper-hynix` and `Library/thumper-hdd`. Disk write caches are off (WCE=0). The PERC H710 is in IT mode, so its cache and battery are unused.
- **Access:** group `library` (gid 1001, member `user`), directories mode 2775 (setgid), default POSIX ACLs `g:library:rwx`. The pool is also mounted at `/home/user/Library`. New accounts get `~/Library -> /Library` from `/etc/skel`.
- **Benchmarks:** fio 3.41 of the empty Library pool (then still named `salvage`) and of live `rpool` are in Chapter 20. Raw logs: `~/Documents/Grok_Automation/sas-format/bench-2026-12-06/` and `bench-rpool-2026-12-06/`.
- **Scripts added:** `scripts/storage/create-pool.sh`, `scripts/storage/image-hynix.sh`, `scripts/storage/progress-logger.sh`.
- **Status:** pool online, benches completed, test datasets destroyed, documented in Chapter 20.


## 2026-11-27 — `scripts/system/mount-apple-sd.sh` (Tower5810)

- **Machine:** Tower5810. Read-only mount (and unmount) of the 256 GB FileVault 2 Apple SD card, or of the raw image written by `dump-apple-sd-to-pictor.sh`.
- **Card fingerprint:** same as the dump script (GPT `fa5defd9-fc78-4677-8601-0d51d2abc741`, 500824064 sectors, 200M EFI + 238.5G `cs_fvault2` Documents + 128M `hfsplus` Boot OS X). Internal SATA disks are refused. `--image` verifies size and that GPT layout in the file without needing root.
- **What it does:** with sudo, optionally attaches the image with `losetup --partscan --read-only`, mounts Boot OS X read-only just long enough to copy `EncryptedRoot.plist.wipekey` if present, runs `fvdemount -o 209735680` (password prompt on the terminal; `--recovery` uses `-r`), then mounts the decrypted `fvde1` node as HFS+ read-only at `/mnt/apple-sd` (override with `--mountpoint`) with `uid`/`gid` of the invoking user. Options used for HFS+ were checked against this kernel's `hfsplus.ko` (`ro`, `uid`, `gid`). `norecovery`/`noload` are not hfsplus options and are not used. `--unmount` reverses the mounts, detaches loop devices, and removes `/run/mount-apple-sd` state. Never writes to the card or the image.
- **fvdemount caveat:** Ubuntu 26.04's `libfvde-utils` 20240502 `fvdemount` cannot mount. It was built with libfuse3, but 20240502's tools only compile the FUSE path under `HAVE_LIBFUSE` (not `HAVE_LIBFUSE3`), so they fail with "No sub system to mount FVDE format." `sudo apt install libfvde-utils` is therefore not sufficient. A working `fvdemount` was built on Tower5810 from libfvde **20260923** (which has the FUSE3 ifdefs), statically linked with libfuse3, prefix `~/Documents/Grok_Automation/libfvde-fuse`. The script prefers `$HOME/Documents/Grok_Automation/libfvde-fuse/bin/fvdemount`. Rebuild: `cd ~/Documents/Grok_Automation/libfvde-fuse-src/libfvde-20260923 && ./configure --prefix=$HOME/Documents/Grok_Automation/libfvde-fuse --disable-python --enable-static-executables && make -j$(nproc) && make install`. `libfuse3-dev`, `gcc`, and `make` were already present; no sudo was required for the build.
- **HFS+:** the `hfsplus` kernel module is present on Tower5810 (`7.0.0-44-generic`) and is loaded with `modprobe` if needed. `hfsprogs` is not required for a read-only mount.
- **Password:** by default `fvdemount` prompts interactively for the FileVault user password (`fvdetools_prompt_for_password`). Do not pass `-p` on the command line. `--recovery` prompts in the script and passes `-r`, which is briefly visible in the process list.
- **Run:** `sudo bash ~/Documents/IndianaDell/scripts/system/mount-apple-sd.sh` (physical card) or `sudo bash ~/Documents/IndianaDell/scripts/system/mount-apple-sd.sh --image` (default image path `~/Pictures/Pictor/incoming/apple-256g-sd-2026-11-27/apple-256g-sd-2026-11-27.img`). Unmount: `sudo bash ~/Documents/IndianaDell/scripts/system/mount-apple-sd.sh --unmount`.
- **Test without root:** `bash ~/Documents/IndianaDell/scripts/system/mount-apple-sd.sh --help` and `--dry-run`.
- **Undo:** the unmount command above. Nothing is written to the card or image.
- **Status:** written, `--help` and `--dry-run` tested, not yet run for a real mount.


## 2026-11-27 — `scripts/system/dump-apple-sd-to-pictor.sh` (Tower5810)

- **Machine:** Tower5810. Dumps the 256 GB encrypted Apple SD card currently in the Genesys Logic microSD reader (`05e3:0751`, `/dev/disk/by-id/usb-Generic_STORAGE_DEVICE-0:0`, appeared as `/dev/sdf`).
- **Card:** 500824064 × 512-byte sectors (256421920768 bytes, 256 GB / 238.8 GiB), GPT `fa5defd9-fc78-4677-8601-0d51d2abc741`. Partitions: 200M `vfat` EFI (`sdf1`, start 40), 238.5G Apple Core Storage FileVault 2 `cs_fvault2` labelled Documents (`sdf2`, start 409640), 128M `hfsplus` "Boot OS X" (`sdf3`, start 500561880). The by-id name is the reader, not unique to this card, so the script also checks size, GPT UUID and this exact three-partition layout and refuses internal SATA disks (`sda`/`sdb`/`sdc`) and any USB disk that does not match.
- **Pictor incoming:** none existed on Tower5810 (searched home, Pictures, Documents, Applications, configs). Default destination is therefore `~/Pictures/Pictor/incoming/apple-256g-sd-2026-11-27/`. Override with a positional argument or `--dest DIR`.
- **What it does:** writes a raw whole-disk `.img` plus `sfdisk -d`, `parted`, `gdisk -l`, metadata, and a SHA-256 of the finished image. Default rate is 10 MiB/s, run under `ionice -c 3` and `nice -n 19`, so the ZFS rpool (spinning disk + TEAM SSD special vdev) is not slammed. Prefers `ddrescue` if `gddrescue` is installed (resume mapfile, `--max-read-rate`, `--idirect`, `--reopen-on-error`); otherwise a Python 3 rate-limited copier with resume and `posix_fadvise` to drop cache. Re-running continues a partial image. Source is opened read-only; the script never writes to the card. `--dry-run` identifies the card and prints the plan without writing anything and without needing root.
- **Needs:** `bash`, `python3`, `ionice`, `nice`, `sfdisk`, `parted`, `gdisk`, `sha256sum` (all present). Optional, not required: `sudo apt install gddrescue pv libfvde-utils`. `gddrescue` is the better copier if you want it; `pv` is unused by this script; `libfvde-utils` is only for later decrypt of the image.
- **Run:** leave the card in the reader, then `sudo bash ~/Documents/IndianaDell/scripts/system/dump-apple-sd-to-pictor.sh`. At 10 MiB/s a full image is about 6.6 hours. If the Genesys reader drops the card (it already went size 0 once at 13:47 Eastern on 2026-11-27 and came back a minute later), re-seat it and re-run the same command; it resumes.
- **Test without root:** `bash ~/Documents/IndianaDell/scripts/system/dump-apple-sd-to-pictor.sh --help` and `--dry-run`.
- **Later decrypt (image only, no SD card):** `sudo apt install libfvde-utils`, then `sudo fvdemount -o 209735680 -p 'PASSWORD' ~/Pictures/Pictor/incoming/apple-256g-sd-2026-11-27/apple-256g-sd-2026-11-27.img /path/to/clear` and `sudo mount -o loop,ro /path/to/clear/fvde1 /path/to/mnt`. If `fvdemount` asks for `-e EncryptedRoot.plist.wipekey`, that file is usually on the 128M Boot OS X partition in the image (loop partition 3).
- **Undo:** delete the destination folder (nothing on the host or the card is changed besides the new image files).
- **Status:** written, `--help` and `--dry-run` tested, not yet run for a real dump.


## 2026-11-01 — `scripts/system/make-freedos-flash-stick.sh` (Safar, any Ubuntu)

- **Machine:** run on Safar (Ubuntu 22.04) to build a USB stick for flashing the E6410 BIOS. Works on any machine with the tools below.
- **What it does:** checks the target is a whole, removable USB disk under 128 GB that holds no mounted system filesystem, shows model and size, and asks you to type the device name. It then wipes the stick and writes an MBR with one active FAT32 partition labelled `FLASH`, plus the syslinux `mbr.bin`. Boot runs syslinux → `chain.c32 freedos=KERNEL.SYS` → FreeDOS 1.4. Files come from the FreeDOS ISO: `KERNEL.SYS`, `COMMAND.COM`, and `EDIT.EXE` and `EDIT.HLP` in `C:\FDOS\BIN`. The script writes `FDCONFIG.SYS` and an `AUTOEXEC.BAT` that sets `PATH=C:\;C:\FDOS\BIN` and lists the steps. Each BIOS .exe is copied under an 8.3 name (`E6410Ann.EXE`) and gets its own `FLASHn.BAT`, numbered in ascending revision order so A11 comes first. Each batch file says what it will do and pauses before it runs the .exe. Everything is written with mtools and the stick is never mounted. Re-running rebuilds the stick from scratch.
- **Needs:** `parted dosfstools syslinux syslinux-common mtools p7zip-full fdisk` (all present on Safar). The FreeDOS ISO must be on the machine running the script. Set `FREEDOS_ISO`, or the script uses `/run/media/user/Wiggly/FreeDOS_14.iso`, then `~/Grok_Automation/FreeDOS_14.iso`. A copy is at `~/Grok_Automation/FreeDOS_14.iso` on Safar.
- **Run:** `sudo bash ~/Documents/IndianaDell/scripts/system/make-freedos-flash-stick.sh /dev/sdX ~/Downloads/e6410/E6410A11.exe ~/Downloads/e6410/Latitude_E6410_E6410ATG_A17.exe`. If DataStore1 is locked, use `~/Grok_Automation/make-freedos-flash-stick.sh` instead. Then boot the E6410 with F12 → USB Storage Device, and run `FLASH1`, reboot, then `FLASH2`.
- **Test without root:** `bash make-freedos-flash-stick.sh --image test.img <bios files>` builds a 256 MiB disk image. Booted in qemu on Safar, it reached the FreeDOS prompt with the menu, `PATH` was correct, and `EDIT` opened.
- **Undo:** reformat the stick (for example with GNOME Disks). The script changes nothing on the host.
- **Status:** written, not yet run on a real stick. The image boot was tested in qemu only.

## 2026-11-01 — `scripts/system/remove-snapd.sh` (Tower5810)

- **Machine:** Tower5810 (Ubuntu 26.04). Safar (Ubuntu 22.04) has no snapd at all, so it does not need this.
- **Before:** snapd 2.76 with snaps `firefox`, `firmware-updater`, `snap-store`, `snapd-desktop-integration`, `prompting-client`, `desktop-security-center`, plus runtimes `core24`, `gnome-46-2404`, `mesa-2404`, `gtk-common-themes`, `bare`, `snapd` (~1.5 GB in `/var/lib/snapd`). `snap list` was broken ("cannot find publisher details: snap-declaration").
- **What it changes:** stops first if purging snapd would remove `ubuntu-desktop`, `gdm3`, `gnome-shell` or `ubuntu-standard`. Installs the `fwupd` and `gnome-software` debs as replacements, pins snapd (`/etc/apt/preferences.d/no-snapd`) and Ubuntu's Firefox stub (`/etc/apt/preferences.d/no-firefox-stub`) out of apt, removes the Firefox snap, purges `firefox`, `snapd` and the snap plugins, runs `autoremove`, then lists leftover snap folders. It deletes no folders: `~/snap` (171 MB Firefox profile) is left for David to delete.
- **Why:** David dislikes snap and Firefox; Chrome is the browser.
- **Run:** close Firefox, then `sudo bash ~/Documents/IndianaDell/scripts/system/remove-snapd.sh`
- **Undo:** `sudo rm /etc/apt/preferences.d/no-snapd /etc/apt/preferences.d/no-firefox-stub && sudo apt install snapd`, then reinstall snaps as wanted.
- **Status:** written, run by David with sudo, not yet verified.

## 2026-11-01 — `scripts/system/setup-installer-group.sh` (machine with DataStore1, Safar)

- **What it changes:** creates system group `installer` with David's user and `_apt` as members; creates `/media/<user>/DataStore1/installers` owned `root:installer`, mode `2775` (group-writable, setgid); adds ACL `g:installer:x` on `/media/<user>` and the DataStore1 mount point (installs `acl` if missing).
- **Why:** so `apt install ./file.deb` from that folder stops warning "Download is performed unsandboxed as root as file ... couldn't be accessed by user '_apt'".
- **Run:** with DataStore1 mounted, `sudo bash ~/Documents/IndianaDell/scripts/system/setup-installer-group.sh`, then log out and in.
- **Undo:** `sudo setfacl -x g:installer /media/$USER /media/$USER/DataStore1; sudo gpasswd -d $USER installer; sudo gpasswd -d _apt installer; sudo groupdel installer` (the `installers` folder can stay).
- **Status:** written, run by David with sudo, not yet verified.

## 2026-11-01 — `scripts/system/chrome-no-ai.sh` (Safar and Tower5810)

- **What it changes:** writes Chrome managed policy `/etc/opt/chrome/policies/managed/indianadell-no-ai.json` with `GenAiDefaultSettings=2` (disable covered AI features), `AIModeSettings=1` (block AI Mode; only 0 and 1 are valid, 2 is rejected), `GeminiSettings=1` (disable Gemini). "Ask Google about this page" is deliberately left on (it requires David to ask).
- **Why:** David does not want Chrome's generative-AI features.
- **Run:** `sudo bash ~/Documents/IndianaDell/scripts/system/chrome-no-ai.sh`, fully quit Chrome, reopen, check `chrome://policy`. Chrome then shows "Managed by your organization" — expected.
- **Undo:** `sudo rm /etc/opt/chrome/policies/managed/indianadell-no-ai.json` and restart Chrome.
- **Status:** written, run by David with sudo, not yet verified.

## 2026-11-01 — Safar hardware and setup facts (no script)

- **Machine:** Dell Latitude E6410, service tag **836M0M1** (from `~/dmi.txt`, 2023; confirm on the sticker).
- **BIOS:** A09 (2011). Planned upgrade to **A17** with `~/Downloads/e6410/Latitude_E6410_E6410ATG_A17.exe`: copy it to a FAT32 USB stick, AC adapter in, F12 at boot, "BIOS Flash Update". Do not extract the .exe. `~/Documents/dell-flash-unlock` is cloned but not needed for this, and not built or run.
- **RAM:** maxed at 2×4 GB DDR3 (Dell service manual: 1/2/4 GB SODIMMs, max 8 GB). No 16 GB upgrade.
- **GPU:** NVIDIA NVS 3100M (GT218) on proprietary `nvidia-340` 340.108 from a PPA, X11 only. **Warning:** `nouveau` may freeze on this chip, and the 340 driver is not expected to build on Ubuntu 26.04, so **26.04 is not recommended on Safar**; stay on 22.04.
- **gpu-manager:** masked by hand with `sudo systemctl mask gpu-manager.service` (undo: `sudo systemctl unmask gpu-manager.service`). Also added to `bin/apply-tuning` as the `gpu-manager` step (single-GPU machines only; see Chapter 18).
- **Chrome AI policy:** `chrome-no-ai.sh` above.
- **TimeWarp:** 1.5.0 installed with `uv tool install --python 3.12 --editable ~/Documents/TimeWarp` into `~/.local` (Safar has Python 3.10; uv fetched 3.12 under home). A daily routine (~10:00 Eastern) syncs Safar's TimeWarp to Tower5810's commit.
- **Documents:** project folders rsynced from Tower5810 via `10.0.0.113`. Safar → Tower5810 SSH works; Tower5810 → Safar failed host-key verification, so copies are pulled from Safar.
- **`~/Grok_Automation`:** created on Safar for agent worktrees and builds.
