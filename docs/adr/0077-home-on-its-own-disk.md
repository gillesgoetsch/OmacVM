# 0077: /home on its own disk, on xfs, for a VM built with a home disk

Status: accepted, built (`home-disk`, #805, 3.9.0), experimental. Off by default: only a VM built with a home
disk has it (the setup's Home disk row, `omacvm build --home-gb N`). Every
other VM starts and runs as before.

## Context

An OmacVM.app VM has one disk, disk.img: an emulated NVMe disk with one
btrfs (`@`, `@home`, `@log`; `compress=zstd:1,discard=async`). ADR 0039
measured the device and kept it; everyday work was the same on every device
option. What it did not measure is the file system.

The system needs btrfs: Omarchy's update snapshot and its GRUB entries
(snapper, config `root` only), the app's Disk › Change… (it reads btrfs'
superblock and cuts the last partition), `omacvm check` and Omarchy's
Factory Reset all rest on btrfs on `/`.

A home folder holds other work: databases, build trees, container and VM
images, caches. Files that change in place cost btrfs a copy on write each
time, and checksums and compression on every block.

## Measured

An M4 Pro Mac (internal SSD), OmacVM 3.4.5's QEMU 11.1.1 with the app's disk
options, a test VM with 8 vCPUs, Linux 7.3.3, both file systems fresh on the
same emulated NVMe disk, median of 3 boots. btrfs with the VM's mount options,
xfs with `noatime`:

| | btrfs, zstd:1 | xfs |
|---|---|---|
| 4k read, QD1, cold | 146 µs | 125 µs |
| 4k read, QD32, 4 jobs | 133k IOPS | 201k IOPS |
| 4k write + fsync, QD1 | 1,067/s | 2,870/s |
| pgbench, 8 clients | 3,635 tps (3,577 to 3,925) | 8,007 tps (7,870 to 8,264) |
| a tree of 34k files (756 MB) written | 14.1 s (2.5 to 21.8 s) | 0.62 s (0.56 to 0.63 s) |
| a 4 GiB file after 20 s of random 4k overwrites | 885,849 extents, 0.75 GB/s buffered read | 2 extents, 6.5 GB/s |

btrfs was uneven from boot to boot in the last two steps, which run after
the overwrites. In a fourth boot of the same kind it did 5,112 tps and
wrote the tree in 2.2 s, against 7,770 tps and 0.62 s on xfs: 1.5 and 3.5
times, where the medians say 2.2 and 23 times.

git clone and cargo build wait on the CPU and took the same on both. On xfs
the device options again made no difference (NVMe, virtio-blk, an iothread,
direct I/O): the file system is what holds this work back, not QEMU's disk.

Not everything is faster on xfs. In the same runs big sequential I/O was a
little slower, and direct 4k random writes that nothing syncs were half as
fast. That last number follows btrfs's data checksums, not the disk: with
them btrfs did 12,295 to 15,879 IOPS in 6 of 7 runs, with zstd and without
compression (5,443 in the seventh, on a busy Mac), and every file system
without them did 6,347 to 8,056 on the same disk: xfs, ext4, and btrfs
itself with copy on write off (`chattr +C`, 6,347 to 7,327). What btrfs
does differently with such a write was not traced; work that needs its
writes safe syncs them (the rows above).

| | btrfs, zstd:1 | xfs |
|---|---|---|
| sequential read, 1 MiB, 8 jobs, direct | 6,638 MB/s | 6,207 MB/s |
| sequential write, 1 MiB, 8 jobs, direct, one sync at the end | 3,215 MB/s | 3,025 MB/s |
| 4 GiB read back cold through the page cache, 8 jobs | 6,721 MB/s | 5,506 MB/s |
| 4k random write, QD1, direct, no sync | 15,840 IOPS | 7,026 IOPS |

The same on a VM in daily use on that Mac, with a 50 GB home in about
490,000 files: one script in the home before and after its move from `@home`
to a home disk (2 runs before, 3 after), reads from the Mac's cache both
times:

| | btrfs `@home` | xfs home disk |
|---|---|---|
| 4k write + fsync, QD1 | 855 to 1,408/s | 1,626 to 2,034/s |
| pgbench, 8 clients | 3,443 to 3,508 tps | 6,010 to 6,318 tps |
| a tree of 74,809 files (1 GB) written | 4.7 to 5.2 s | 2.1 to 2.6 s |
| a 4 GiB file after 20 s of random 4k overwrites | 812,000 to 834,000 extents | 1 extent |

The home disk itself, in a VM built with `--home-gb 16` (the same Mac,
macOS 27.2.1, 6 vCPUs, 8 GB, Omarchy 4.5, Linux 7.2.11, a build of this
branch):

- **Interrupts**: each NVMe disk takes one MSI-X vector per queue and one
  more, and Linux makes a queue per vCPU. A VM got 49 to 50 such vectors at
  most; a device that gets none falls back to an old interrupt line it
  shares with others. The VM still works, graphics included, but not as
  meant. So the home disk has at most 2 queues (`max_ioqpairs=2`). Which
  devices were without vectors of their own, every device of an app start in
  a headless VM (Mac mini M4, Omarchy 4.6, Linux 7.3.7):

  | vCPUs | no home disk | a queue per vCPU | at most 4 | at most 2 |
  |---|---|---|---|---|
  | up to 10 | none | none | none | none |
  | 14 | none | none (graphics has 2 of 3) | none | none |
  | 16 | none | graphics, 2 input | none | none |
  | 20 | none | + network, balloon | none | none |
  | 24 | none | + random numbers | graphics | none |
  | 32 | graphics, 1 input | not measured | not measured | graphics, 2 input |

  So at 32 vCPUs graphics shares its line without a home disk too: there the
  system disk's own 32 queues take the vectors.

  Fewer queues cost nothing measurable at 8 vCPUs with 8 programs at once
  (at most 2, 4 and 8 queues, medians): 69,000, 71,000 and 65,000 random
  4 KiB reads/s; 690, 550 and 550 synced 4 KiB writes/s. QEMU works all of a
  disk's queues off in one thread.
- **As it ships, against btrfs on `/` in the same VM** (a VM built with
  `--home-gb 16` on a Mac mini M4, macOS 27, 4 vCPUs, 4 GB, Omarchy 4.6,
  Linux 7.3.7, the home disk with 2 queues; 6 rounds in 2 boots, each
  measured on both in turn; median, lowest to highest):

  | | btrfs `/` | xfs home disk | a round's gain |
  |---|---|---|---|
  | 4k write in place + fsync, QD1 | 297/s (278 to 394) | 444/s (434 to 476) | 1.1 to 1.7 times |
  | 4k append + fsync, QD1 | 316/s (281 to 335) | 415/s (396 to 425) | 1.2 to 1.5 times |
  | pgbench, scale 30, 8 clients, 20 s | 897 tps (721 to 1,044) | 1,394 tps (1,297 to 1,442) | 1.4 to 1.8 times |
  | the 512 MB file after the writes in place | 13,040 and 26,651 extents | 1 extent | |

  Each sync takes longer on this Mac than on the M4 Pro above, on both file
  systems, and the home disk gains less.
- **Space back to the Mac**: 2 GiB written to `/home` took data.img from
  156 to 2204 MiB; deleted, it was back at 156 MiB within 5 s.
- **Larger**: data.img made 24 GB in the VM window; at the next start
  `systemd-growfs@home.service` grew xfs, and `df` said 24G.
- **What `discard` costs**, against the same file system mounted without
  it (3 rounds each, a tree of 94,243 files, 2.7 GB):

  | | `noatime,discard` | `noatime` |
  |---|---|---|
  | the tree deleted (`rm -rf`) | 2.2-2.6 s | 1.5-1.9 s |
  | `sync` after it | 0.83-0.88 s | 0.06 s |
  | 200 files of 4 KiB with fsync, right after | 0.49-0.63 s | 0.15-0.18 s |
  | the tree written again, with a sync | 3.7-5.8 s | 2.8-3.9 s |
  | 3000 synced 4 KiB writes, nothing deleted before | 1.3-1.9 s | 1.2-1.9 s |
  | 500 x (a file, fsync, delete) | 0.62-0.99 s | 0.56-0.87 s |

  Without discard, the 2.7 GB of the last deleted tree stayed on the Mac
  until an `fstrim`.

  Again with 3.9.0's home disk and its 2 queues, with SQLite's default
  journal, a file made and deleted with each commit (an Apple silicon Mac, macOS
  27.3.1, 12 vCPUs, Omarchy 4.6, Linux 7.3.7; the two in turns, median of 6
  rounds, 16 for the default journal, lowest to highest; a tree of 96,003
  files, 1.8 GB):

  | | `noatime,discard` | `noatime` |
  |---|---|---|
  | the tree deleted, with the `sync` after it | 2.8 s (2.5 to 3.2) | 0.95 s (0.92 to 1.03) |
  | 200 files of 4 KiB with fsync, right after | 0.29 s (0.25 to 0.67) | 0.16 s (0.15 to 0.23) |
  | 2000 synced SQLite transactions, default journal | 2.6 s (1.8 to 5.3) | 2.0 s (1.5 to 9.2) |
  | the same with a write-ahead log | 0.79 s (0.57 to 1.50) | 0.75 s (0.61 to 0.81) |

  The default journal was slower with `discard` in 12 of the 16 rounds. On
  the M4 Pro above, with 8 vCPUs, it took 2.96 s with it and 1.96 s without.

## Decision

- **Opt-in at the build**: the Home disk row of the app's setup (Off, or a
  size, under Disk), `omacvm build --home-gb N`, or its questions under
  Custom, where it asks for the disk's size. vm.env gets `HOME_GB=N`, and
  that line is what says a VM has a home disk: the app and its scripts
  attach `data.img` for it and count it as one of the VM's files. A start is
  refused when the file is missing (as with disk.img), when it is shorter
  than HOME_GB says (a copy that stopped half way), and when HOME_GB is not
  a number: the VM would only stop at boot. No HOME_GB, or 0, is no home
  disk.
- **A build option like the disk's size, not a feature** in
  `src/features.tsv`: those switch on and off on a running VM
  (`omacvm enable`, the control centre, `off.sh`), and a home cannot move
  back and forth. Nothing of it is in `/etc/omacvm/env`.
- **Not with a prebuilt VM.** Its first boot makes the user's home from the
  image's template on the system disk, and the image has no `xfsprogs`: a
  home disk there needs new images and a first boot that makes the file
  system before the user. `--home-gb` with `--prebuilt` is refused, and the
  setup's row is off while Download is chosen.
- **On the Mac**: `data.img`, a sparse raw file beside disk.img, attached
  as a second NVMe disk with the system disk's options
  (`cache=writeback,discard=unmap`, ADR 0039; the flush barrier of ADR 0053
  covers every raw file), serial `omacvm-home`, no boot index. It is the
  last disk on QEMU's command line, after the devices every VM has, so a VM
  that gets one later keeps its other devices where they were.
- **In the VM**: xfs on the whole disk (no partition table: growing is one
  step), label `omacvm-home`, made by `src/vm/base-install.sh` before the
  user's home is created. No `@home`. fstab:
  `LABEL=omacvm-home /home xfs noatime,x-systemd.growfs 0 0`.
  `create-vm.sh` tells it that a home disk was asked for: it stops when the
  disk or that line is missing, rather than putting the home on the system
  disk.
- **The weekly trim, no `discard`** (it was `discard` at first). xfs sends
  its discards right after each journal commit, where btrfs' `discard=async`
  collects them for a while. That costs after a large delete and also in
  steady work: a database that deletes its journal with each commit, as
  SQLite does by default, frees extents all the time (tables above).
  `fstrim.timer` and the trim at Update VM cover data.img as they cover
  disk.img (`fstrim.service` trims every file system in fstab). The price: a
  file deleted in the home keeps its space on the Mac until then, up to a
  week. `sudo fstrim /home` gives it back at once, and `discard` in the
  `/home` line of /etc/fstab gives back every delete within seconds. A home
  disk made with `discard` keeps it.
- **Larger only**: Home disk › Change… in the VM window makes data.img
  longer (the VM off) and `HOME_GB` follows; systemd grows xfs when it
  mounts it (`x-systemd.growfs`), so nothing has to run or be remembered on
  the Mac. xfs cannot shrink, and the row says so.
- **The first boots find the root by PARTUUID.** Linux numbers two NVMe
  disks in the order they answer, another one at each start (nvme0n1 was
  the system disk in the installer and the home disk at the next boot).
  Until `omacvm apply` gives the kernel its initramfs (root by UUID), GRUB
  names the root for the kernel itself, by today's device name; with a home
  disk base-install.sh sets `GRUB_DISABLE_LINUX_PARTUUID=false`. Nothing in
  OmacVM reads a disk by its name.
- **`omacvm check`** has a "home disk" line for such a VM: /home is on that
  disk, on xfs, reads, gives deleted space back (`discard`, or
  `fstrim.timer` without it), and has 5 GiB free (the "free space" line
  looks at / only).
- **An existing VM** gets none: 3.9.0 offers the home disk for new VMs
  only. Steps by hand were in the pull request and came out again: a second
  try could put an older home over the newer one, and a mistake in fstab
  leaves a VM that stops at boot, with root locked.

## What it leaves alone

- **Update snapshots**: snapper's only config is `root`, and `@home` was
  never part of a snapshot. Nothing is lost.
- **Not all on xfs**: the disk's size, `omacvm check`, Factory Reset and the
  update snapshot with its GRUB entry need btrfs on `/`.
- **Not a third partition on disk.img**: the app's resize takes the last
  partition for the btrfs root.
- **Not xfs in a file on the btrfs** (a loop device with direct I/O; one
  boot of the test VM above): 741 synced 4k writes a second and 5,808 tps
  in pgbench, under btrfs itself on the first and well under xfs on a disk
  of its own.
- **Not btrfs without copy on write for the home** (`chattr +C`; median of
  3 boots): the rewritten file stays in 1 extent and pgbench does 5,343
  tps, but synced 4k writes stay at 1,583 a second, and it holds only for
  files made after the switch, without checksums.
- **Factory Reset**: an OmacVM VM on Omarchy 4.5 has no `@factory`, so
  Omarchy's reset changes nothing there (`omacvm check` says so). Where a VM
  has one, the reset empties `@home` and `@log` and puts the installed
  system back, whose fstab has no home disk: the files on data.img stay,
  unmounted. Deleting data.img is what erases them.
- **Copies of the VM folder** (a move to another drive, a copy to another
  Mac, Storage's sizes, Time Machine's exclusion) take the folder, so
  data.img goes with it. The backup of the move to Omarchy 4.5 clones
  disk.img only: a VM with a home disk is built on 4.5 and does not need
  that move, and the move refuses one (Undo would leave the home as 4.5
  changed it).
