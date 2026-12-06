# Chapter 20 — Library pool and rpool storage

This chapter records the December 2026 work on Tower5810's second ZFS pool (the **Library** pool, originally created as `salvage`) and the fio benchmarks of both Library and the live root pool `rpool`. Times are America/Indianapolis (EST, UTC-5).

## The Library pool

Two Hitachi HUS72303CLAR3000 3 TB SAS disks, attached through the PERC H710 in IT mode:

- **YXG6YMXK** (`wwn-0x5000cca0460ca600`, then `/dev/sdd`): already 512-byte sectors. The empty ext4 labelled SASTEST was wiped with `wipefs -a` at about 17:05 EST on 2026-12-05.
- **YXG65T3K** (`wwn-0x5000cca0460b3fa8`, then `/dev/sde`): still 520-byte sectors (the kernel showed 0 B) until the low-level reformat below.

Device letters can change; always identify these disks by serial or WWN before any destructive command.

**Reformat of YXG65T3K.** `sg_format --long --quick --format --size=512 --timeout=86400` was started at **17:05:09 EST** on 2026-12-05 against `/dev/sg4` (systemd unit `sg-format-YXG65T3K.service`). It finished cleanly at **23:44 EST**. The drive then reported 512-byte logical blocks and 3.00 TB. Progress was logged every five minutes by `scripts/storage/progress-logger.sh`. Always identify these disks by serial or WWN before any destructive command; device letters can change.

**Pool layout.** After the reformat, the disks were built as a two-way ZFS mirror:

- name: originally `salvage`, renamed to **`Library`** on 2026-12-06 at 05:13 EST (`zpool export` / `zpool import`)
- mountpoint: `/Library`
- `ashift=12`
- `compression=zstd`
- `sync=always` (every application write is committed through the ZIL before it completes; no delayed TXG-only writeback)
- `logbias=latency`
- `atime=off`, `xattr=sa`, `acltype=posixacl`
- datasets: `Library/thumper-hynix` (raw image of Thumper's SK hynix SSD) and `Library/thumper-hdd` (files salvaged from Thumper hard disks)

Disk write caches were left as-is and are already off: `sdparm --get=WCE` reports **WCE=0** (changeable, default 0, saved 0) on both HUS72303CLAR3000 drives. The H710's IT firmware makes it a plain HBA, so its 512 MB cache and battery are unused. ZFS issues `SYNCHRONIZE CACHE` / FLUSH itself and gets honest answers from the disks.

**Rename and access (2026-12-06).** The pool was renamed from `salvage` to `Library` and mounted at `/Library`. A group named `library` (gid 1001, member `user`) owns the tree. Directories are mode **2775** (setgid), with POSIX ACLs and default ACLs `g:library:rwx` so new files inherit the group. The same dataset is also mounted at `/home/user/Library` (same inode as `/Library`). New human accounts get `~/Library -> /Library` from `/etc/skel/Library`. `create-pool.sh` and `image-hynix.sh` use `POOL=Library`. The fio numbers below were taken while the pool was still named `salvage`; the rename does not change them.

The Library tree also holds the existing media-library folders (`LibraryRadio`, `Projects`, and so on) alongside the two Thumper datasets.

## Log device (optional)

`sync=always` on a two-disk spinning mirror with no separate log device writes the ZIL onto the same platters, so each user write is stored twice. That is why Library sequential writes run at about half the `sync=standard` rate. A small slog would move the intent log off the HDD pair and should bring synchronous writes close to the buffered rates.

The TEAM T253X6256G SSD cannot be shared as a log device: its whole 238 GB partition is `rpool`'s special vdev, and carving a ZVOL out of `rpool` for a log is a known deadlock risk. The T5810 has no M.2 slot, so an Optane slog would use a passive M.2-to-PCIe adapter (even an x1 slot is enough; the log device never has to boot).

- **Optane P1600X, 58 or 118 GB** — preferred. Four PCIe lanes, about 1 GB/s writes, power-loss protection, enterprise endurance.
- **Optane Memory M10, 16 or 32 GB** — budget pick. About 145–290 MB/s on two lanes, still faster than the mirror can absorb. Like all Optane, it has no volatile cache to lose on power loss.
- **Optane 800P, 58 or 118 GB** — a middle option if one turns up cheap.
- **Avoid Optane H10 / H20** (QLC flash hybrids; Linux handles them poorly).

A 16 GB stick is plenty: the intent log only holds a few seconds of writes. For a one-time 256 GB Hynix image, a slog is unnecessary; plan on about 70–80 minutes at the measured 63 MB/s `sync=always` rate.

An eMMC module is a poor slog (needs an adapter, writes slower than the mirror, wears quickly, no power-loss protection).

## fio method

Both suites used **fio 3.41** with `refill_buffers=1`, `runtime=60`, `time_based=1`, `end_fsync=1` on writes. Sequential and queue-depth-1 jobs used `ioengine=psync`. Queue-depth-16 jobs used `ioengine=libaio`, `iodepth=16`, `direct=1`. The test dataset had `compression=off` and `primarycache=metadata`; pool-level properties were not changed. Test datasets were destroyed afterwards.

| | Library (then `salvage`) | rpool |
|--|--|--|
| When | 2026-12-06, 02:30:29–02:43:20 EST | 2026-12-06, 05:11:36–05:32:48 EST |
| File size | 16 GiB | 8 GiB (live root pool; smaller files and 45 s pauses so Tower does not stall) |
| First suite | inherited `sync=always` | inherited `sync=standard` |
| Write re-run | `sync=standard` on the bench dataset only | `sync=always` on the bench dataset only |
| Logs | `~/Documents/Grok_Automation/sas-format/bench-2026-12-06/` | `~/Documents/Grok_Automation/sas-format/bench-rpool-2026-12-06/` |

Bandwidth below is decimal MB/s (bytes/s ÷ 1e6). Latency is fio completion latency, shown as mean / p99 in milliseconds.

## Library benchmark

Empty two-disk SAS mirror, WCE=0, no special vdev, no slog.

| Test | sync=always | sync=standard |
|------|-------------|---------------|
| Sequential write 1M | 29.8 MB/s, 28.4 IOPS, 34.72 / 74.97 ms | 132.7 MB/s, 126.6 IOPS, 7.51 / 0.66 ms |
| Sequential read 1M | 235.1 MB/s, 224.2 IOPS, 4.46 / 40.11 ms | (reads ignore sync=) |
| Random write 4K QD1 | 0.21 MB/s, 51.9 IOPS, 19.27 / 74.97 ms | 0.48 MB/s, 117.7 IOPS, 8.48 / 41.68 ms |
| Random write 4K QD16 | 0.26 MB/s, 62.7 IOPS, 238.82 / 767.56 ms | 0.60 MB/s, 146.2 IOPS, 102.48 / 346.03 ms |
| Random read 4K QD16 | 0.66 MB/s, 161.9 IOPS, 92.56 / 141.56 ms | (reads ignore sync=) |
| Streaming write 4M | 63.1 MB/s, 15.0 IOPS, 64.60 / 114.82 ms | 132.0 MB/s, 31.5 IOPS, 30.16 / 2332.03 ms |

`zpool iostat -v` during the 1M `sync=always` sequential write showed both leaves at 29.1 MB/s after ramp-up (0.00% difference). Pool-level write bandwidth was about 58 MB/s, twice the fio rate, because the ZIL is written to the same mirror. The imaging-like 4M stream under `sync=always` is **2.09× slower** than `sync=standard` (48% of the buffered rate), which is the number to use for a Hynix image: about **68 minutes** for 256 GB decimal, or **70–80 minutes** wall time including `zstd` and checksums.

## rpool benchmark

Live root/home pool: Hitachi HDS723015BLA642 1.5 TB data vdev (`wwn-0x5000cca368c13273-part4`, serial MN1120F102MMPD) plus TEAM T253X6256G 238.5 GB special vdev (`ata-TEAM_T253X6256G_TPBF2112170051000007`). Pool properties, left unchanged: `compression=lz4`, `sync=standard`, `recordsize=128K`, **`special_small_blocks=32K`** (local on `rpool`, inherited by `rpool/ROOT`, `rpool/USERDATA`, and the temporary bench dataset), `logbias=latency`. Fragmentation was 11%; about 500 GB of 1.58 TB was allocated. `feature@allocation_classes` is active.

HDD write cache (read-only, not changed): **WCE=1** (`sdparm --get=WCE` and `hdparm -W` both report on; default 1). The TEAM SSD is also WCE=1.

| Test | sync=standard (rpool normal) | sync=always (bench only) |
|------|------------------------------|--------------------------|
| Sequential write 1M | 50.6 MB/s, 48.2 IOPS, 20.51 / 0.54 ms | 70.7 MB/s, 67.5 IOPS, 14.35 / 119.01 ms |
| Sequential read 1M | 37.3 MB/s, 35.6 IOPS, 28.07 / 187.70 ms | (reads ignore sync=) |
| Random write 4K QD1 | 0.30 MB/s, 75.6 IOPS, 13.22 / 102.24 ms | 0.15 MB/s, 38.1 IOPS, 26.22 / 181.40 ms |
| Random write 4K QD16 | 0.39 MB/s, 100.9 IOPS, 148.59 / 583.01 ms | 0.32 MB/s, 82.6 IOPS, 181.35 / 1132.46 ms |
| Random read 4K QD16 | 0.51 MB/s, 131.4 IOPS, 114.04 / 333.45 ms | (reads ignore sync=) |
| Streaming write 4M | 61.6 MB/s, 14.7 IOPS, 41.88 / 48.50 ms | 69.3 MB/s, 16.5 IOPS, 58.68 / 488.64 ms |

### What the special vdev actually did

`zpool iostat -v rpool 5` during two `sync=standard` runs (steady averages, first 5 s interval skipped):

| Workload | HDD write | SSD write | SSD share of bandwidth | SSD share of ops |
|----------|-----------|-----------|------------------------|------------------|
| Sequential write 1M | 49.43 MB/s, 54.1 wops | 0.52 MB/s, 29.5 wops | 1.0% | 35.3% |
| Random write 4K QD16 | 13.40 MB/s, 14.7 wops (and ~12 MB/s reads) | 1.56 MB/s, 44.5 wops | 10.4% | 75.2% |

The TEAM SSD is doing metadata, not the bulk of this fio workload. 1M and 4M writes use 128K records, which are larger than `special_small_blocks=32K`, so user data goes to the HDD. 4K overwrites of a file laid out at 128K become read-modify-write of 128K records and also land on the HDD; the SSD still takes most of the operation count (metadata and other small allocations) but only about a tenth of the write bytes.

## Side-by-side comparison

Cells are **MB/s / IOPS**. Latency is in the per-pool tables above.

| Test | Library always | Library standard | rpool always | rpool standard |
|------|----------------|------------------|--------------|----------------|
| Seq write 1M | 29.8 / 28.4 | 132.7 / 126.6 | 70.7 / 67.5 | 50.6 / 48.2 |
| Seq read 1M | 235.1 / 224.2 | (same) | 37.3 / 35.6 | (same) |
| Rand write 4K QD1 | 0.21 / 51.9 | 0.48 / 117.7 | 0.15 / 38.1 | 0.30 / 75.6 |
| Rand write 4K QD16 | 0.26 / 62.7 | 0.60 / 146.2 | 0.32 / 82.6 | 0.39 / 100.9 |
| Rand read 4K QD16 | 0.66 / 161.9 | (same) | 0.51 / 131.4 | (same) |
| Stream write 4M | 63.1 / 15.0 | 132.0 / 31.5 | 69.3 / 16.5 | 61.6 / 14.7 |

**Notable findings.**

- Sequential read on live, 11%-fragmented rpool was only 37.3 MB/s, versus 235 MB/s on the empty Library mirror — the largest gap in the comparison.
- Sequential writes on rpool were also well below Library's empty-pool standard rate (50–62 MB/s vs 132–133 MB/s). Prefill of the 8 GiB rpool file itself only reached 75.8 MB/s. That is the cost of a live, fragmented root pool versus a fresh mirror.
- `sync=always` did **not** halve rpool sequential writes the way it did on Library. Two reasons stand out: the Hitachi HDD already has write cache on (WCE=1), so FLUSH is cheaper than on the Library SAS disks (WCE=0); and the rpool `sync=standard` runs paid for large TXG flushes and a long `end_fsync` (the 4M standard job ran about 96 s). Treat that as live-pool variance, not a reason to switch rpool to `sync=always`. Random writes on rpool still slowed under `always` (75.6 → 38.1 IOPS at QD1; 100.9 → 82.6 IOPS at QD16).
- Load on Tower spiked to about 9–10 during the rpool 4M writes' `end_fsync`. The pool stayed ONLINE with no errors. That is why the rpool run used smaller files and pauses.

## Scripts

These live in `scripts/storage/` (copied from `~/Documents/Grok_Automation/sas-format/`):

| Script | Purpose |
|--------|---------|
| `create-pool.sh` | After both disks report 512-byte sectors, create the Library mirror with the properties above, the two Thumper datasets, `zpool sync`, and `zfs get sync,logbias Library`. Identifies disks by SCSI serial and refuses to touch `sda`/`sdb`/`sdc`. |
| `image-hynix.sh` | After the SK hynix SSD (serial ending `EI49N15181060A75D`) is moved into Tower, locate it by serial, set the device read-only, refuse if anything is mounted or imported, and image with `dd bs=4M status=progress \| zstd -T0` to `/Library/thumper-hynix/`. Runs `sync; zpool sync Library` before hashing the compressed file. Never runs `zpool import` (the SSD's `bpool`/`rpool` names would clash with Tower's). |
| `progress-logger.sh` | Appends a timestamped `sg_format` progress line every five minutes until the format unit finishes. |

## Reproducing the benches

Do **not** run the rpool suite while using the machine heavily. Use a temporary dataset, then destroy it.

Library (pool properties stay `sync=always`; only the bench dataset is toggled for the standard write re-run):

```bash
sudo zfs create -o compression=off -o primarycache=metadata Library/bench
sudo chown "$USER:$USER" /Library/bench
# prefill 16GiB, then fio jobs as in ~/Documents/Grok_Automation/sas-format/bench-2026-12-06/
# after the always suite:
sudo zfs set sync=standard Library/bench   # write tests only
sudo zfs inherit sync Library/bench
sudo zfs destroy Library/bench
```

rpool (leave `special_small_blocks` inherited; never change pool-level properties):

```bash
sudo zfs create -o compression=off -o primarycache=metadata rpool/bench
# mountpoint will be /bench because rpool is mounted at /
sudo chown "$USER:$USER" /bench
# 8 GiB file, 45 s pauses between 60 s jobs; see
# ~/Documents/Grok_Automation/sas-format/bench-rpool-2026-12-06/run-rpool-suite.sh
sudo zfs destroy rpool/bench
```

Record write cache read-only with `sudo sdparm --get=WCE /dev/disk/by-id/<wwn>` (and `sudo hdparm -W` on the SATA HDD). Capture `zpool iostat -v <pool> 5` during one sequential write and, on rpool, one 4K random write so the special vdev's share is visible.
