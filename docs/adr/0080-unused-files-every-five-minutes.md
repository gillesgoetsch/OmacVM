# 0080: On the memory-optimized kernel the VM gives back unused files every 5 minutes

Status: accepted, built (`memory-cold-cache`), no setting. Only for VMs with
the memory-optimized kernel (MGLRU). Before Linux 7.4 the step only compacts and
no file goes. Every other VM keeps the idle give-back of ADR 0059. This record
replaces what 0059 says about that kernel.
Sizes are binary (1 GB = 1024 MB). All rows are from 2026-12-31.

## Context

Since 3.2.18 a quiet VM gives back its cold file cache and compacts its free
memory (ADR 0059). On the memory-optimized kernel that left two things on the
Mac:

- **The file cache.** MGLRU counts nearly all of it as inactive, so the idle
  step couldn't tell what was in use and left all of it (`act=mglru`). A
  14 GB VM that had unpacked the Linux source, searched it and read `/usr`
  held 12.6 GB of the Mac's memory (4.1 GB before) and kept it until macOS
  began to compress the VM, which is when 0059's other give-back runs.
- **Small free blocks.** Free page reporting takes blocks of 256 KiB and up.
  After a browser with 16 tabs closed, 1.5 to 2.4 GB of free memory was in
  smaller ones. A compaction joins them, but it waited for a quiet VM with
  little outside QEMU's resident memory. Graphics count there, so on a 24 GB
  Mac with a 5K desktop (3.5 to 5.5 GB of graphics) it hardly ever ran.

## What MGLRU's ages say

`/sys/kernel/debug/lru_gen` lists for each cgroup up to 4 generations with
their age and their file pages. The plain idea is to evict each generation
older than some age. It does the wrong thing, by the source of Linux 7.3.7 and
7.4 (`lru_gen_folio_seq`) and in a run of 7.4:

- A page just read with `read()` goes into the **oldest** generation or the
  second oldest. So a generation's age is the time since it was opened, not
  since its files were read. An eviction of everything older than 90 s took
  all of a 150 MB file that was read 1 s before.
- With a new generation every 20 s and 4 at most, none that may be evicted
  gets older than about 80 s. After its first round that eviction did nothing
  more.

Mapped files (programs, libraries) are different. Where the CPU marks used
pages by itself (`lru_gen/enabled` 0x0003 or 0x0007), opening a generation
walks the page tables and moves the used ones to the youngest. The VM we measured
shows 0x0001. There Linux looks at a mapped page when it is about to evict it
and keeps it if it was used. In the emulator a file that was mapped and touched
all the time stayed both ways. Both count only the processes of the cgroup that
the page belongs to, which is the first one that read it. A library that only
other cgroups still use goes once and then belongs to the one that reads it
back.

## Before Linux 7.4 the order is wrong

The step needs one more thing from the kernel. When a new generation folds the
oldest one into the next, the files must keep their order, so that the oldest
still go first. Up to 7.3 `inc_min_seq` in `mm/vmscan.c` takes them one by one
from the old end and puts each at the old end of the next generation. That turns
them around, and the newest go first from then on. Linux 7.4 moves them from the
other side and keeps the order ("mm/mglru: move folios from oldest gen to
second-oldest gen from head to tail"). Linux 7.3.10 still has the old code.

We ran the same script in QEMU's emulator on both kernels. The VM had 3 GB. It
read two files of 150 MB, waited for two steps, then read three more with a step
after each and one more. This was still in the cache at the end:

| | read 1st | 2nd | 3rd | 4th | 5th |
|---|---|---|---|---|---|
| Linux 7.4 | 0 MB | 0 MB | 58 MB | 150 MB | 150 MB |
| Linux 7.3.10 | 66 MB | 144 MB | 0 MB | 0 MB | 150 MB |

## Decision

- **One step every 5 minutes** (`giveback.sh cold`), asked by the app's
  existing 5 s look, also while someone works. In each cgroup with 1/256 of
  the VM or more in files it
  1. evicts as many file pages as the last step wrote down, less what the
     kernel took by itself since,
  2. opens a new generation, which moves everything not in use into the
     oldest one,
  3. writes down how many pages that one has now.

  Pages that come in later queue up behind those, and the kernel evicts from
  the other end. So the count taken at one step says which pages were there 5
  minutes ago. If the kernel opened a generation by itself in between, the
  count no longer fits, and that step only counts again. The kernel's own
  reclaim takes the same pages first, so the step takes off what
  `/proc/vmstat` says went since (`pgsteal_file`). After a drop of the whole
  cache nothing is left of the count.
- **Memory zones.** A VM with more than 3 GB has a lower zone (DMA, 3 GB) and
  an upper one, each with a queue of its own. The kernel empties the upper one
  first, new files too, before it takes an old one from the lower. The count
  covers both. So when new files came in, the step leaves out as many pages as
  the lower zone has files, and those wait for a step with few new ones (under
  an eighth of them). While an app reads many new files, up to 3 GB of old ones
  in its cgroup stay that way.
- **What the count can't see.** Files deleted in between leave it too high.
  The files of an app that closed go to the end of the parent cgroup's queue
  that is evicted first. The kernel moves some pages to a younger generation
  while it reclaims. In these cases as many newer pages can go early, and they
  are read from the disk once more. The kernel also passes over pages it
  protects without counting them, so the step asks for a sixteenth at a time
  (8 MB or more) and looks again.
  What the kernel reclaimed on its own is one number for the whole VM, just
  like the number of file pages in the lower memory zone that the script
  leaves out when new files came in. Because it can't tell which cgroup those
  pages belong to, the script subtracts both in full from every cgroup's
  count. That can only lower the count and can't make the script evict more.
  After the kernel reclaims on its own, a run can evict less than it could or
  nothing at all, leaving the rest for the next run 5 minutes later.
- **Before Linux 7.4 no file goes** (`act=nogens`), and only the compaction
  runs. A count can't say which files are the oldest there.
- **So a file goes 5 to 10 minutes after it came into the cache.** Mapped
  files stay while their cgroup uses them. A file that is only read with
  `read()` can go although it was read again a moment ago, because a read of a
  cached page counts up but doesn't move the page. MGLRU mostly passes over
  files that are read again and again, but it promises that for none. A file
  that went and came back is counted at the next step and can go at the one
  after, so it comes from the disk again about once in 10 minutes at most.
- **An eighth of the VM always stays as cache**, 1.8 GB of 14 and 6 GB of 48.
  While macOS compresses, ADR 0059's give-back still goes down to 1 GB.
- **A step starts no eviction after 8 s.** What it doesn't get to is still the
  oldest at the next one. In the 14 GB VM 2 GB took under 1 s, so a 48 GB VM
  with a full cache would need 2 or 3 steps.
- **Compaction in the same step**, when 1/32 of the VM more (448 MB of 14 GB,
  1.5 GB of 48) is in small blocks than the last compaction left. It has to be
  relative, because a compaction can leave more than the 256 MB that start one
  elsewhere, and a fixed limit would compact every time. Still not while the VM
  waits for memory (PSI), macOS's pressure is above normal, or macOS compressed
  256 MB or more in the last minute, of any process (`giveback.sh coldcache`).
  What it holds compressed of the VM from earlier doesn't count. We first left
  the compaction out from 2 GB on. On a 36 GB Mac macOS held that much of a VM
  with 16 or 24 GB at every step of an hour of work, so none compacted. One that
  we started by hand there, with 6.3 GB of the VM compressed, took 0.8 s and
  joined 4.8 GB in small blocks to 2.5 GB.
- **A compaction stops after 2 s**, since someone may be working. One that joined
  256 MB or more by then goes on at the next step while 1/32 of the VM or more
  is still in small blocks.
- **macOS's memory warning goes first.** The app looks for one before it starts
  a step and again when a step is done.
- **The idle give-back stops** once the VM has answered as the
  memory-optimized kernel. A stock kernel answers `act=stock`. It is asked
  again every 2 hours, as the VM may restart with another one, and keeps the
  idle give-back.
- **If the file is missing, has another format or takes no commands**, the VM
  answers `act=nogens` too. The step reads the file
  again after each eviction and stops at the first line it doesn't know.
- **What shows**: a line in qemu.log once the kernel is known and one for each
  step that gave back 256 MB or more; `cold=`, `cold_mb=`, `cold_at=` and
  `cold_act=` in `logs/memory-giveback`; and `omacvm check`'s "VM memory"
  line, which also says when no file goes.

## Why 5 minutes

Linux 7.4 in QEMU's emulator, 150 MB files in cgroups of their own, read again
at different intervals, with all times a tenth of the ones below:

| read again every | read from the disk again |
|---|---|
| 30 s, 1 minute | never |
| 2 minutes | once in 30 times |
| 4 minutes | in part, 3 of 15 times |
| 7.5 minutes | 4 of 7 times |
| 12.5 minutes | each time |

A shorter step would read files again that someone goes back to every few
minutes. A longer one holds them longer for nothing: a file nobody reads again
stays for up to twice the step. A larger VM needs no longer step, because the
eighth that stays grows with it.

## Measured

All on 2026-12-31 on an Apple silicon Mac, in a VM with 15 vCPUs and 14 GB
(Linux 7.4, `lru_gen/enabled` 0x0001, huge pages at `madvise`). Other jobs ran
on the Mac (load 4 to 30), and each column is one run.

We unpacked and searched the Linux source and read `/usr` on xfs, once with
this change and once with the previous version of the app. macOS began to
compress the VM within seconds both times. ADR 0059's give-back took 6.7 GB of
files with the change and 8.1 GB without it. The table shows how much memory
the VM held on the Mac after that.

| | without | with the change |
|---|---|---|
| 10 minutes after the start | 6.6 GB | 7.0 GB |
| 40 s later, with the change after a step | 6.6 GB | 5.7 GB |
| 3 minutes after a browser with 16 tabs closed | 7.5 GB | 6.1 GB |
| 40 s later, with the change after a step | 7.5 GB | 5.1 GB |

macOS compressed the VM a second time in both runs. Without the change, that
happened 11 minutes after the start, before we opened the browser. ADR 0059's
give-back took 1.6 GB of files, including a 400 MB file written 3 minutes
earlier. That left the VM with 5.5 GB on the Mac. With the change, the second
give-back took 2.6 GB of files while the browser was open. So the last two
rows don't compare like with like. The second give-back accounts for the 1.4
GB gap between runs 3 minutes after we closed the browser.

To see what the steps did, look at the two drops in the run with the change,
from 7.0 to 5.7 GB and from 6.1 to 5.1 GB. The first step took 1.4 GB of files
(3.6 GB to 2.3 GB) and compacted for 0.3 s. The step 5 minutes later took
another 0.4 GB of files. The step after we closed the browser compacted 2.3 GB
in small blocks to 1.1 GB in 0.5 s. At the end of the run without the change,
the VM still held 3.4 GB of files and 1.2 GB in small blocks. With the change,
it held 1.3 GB of files and 1.1 GB in small blocks.

- **Files in use.** A 400 MB file written 2 minutes before the first of these
  steps stayed whole, and half of it went at the next one (7 minutes old). In
  the 5 minutes after the first step the VM read 1 MB of files back and had 117
  major page faults, against 4 in the 5 minutes before.
- **Reading files again** that went costs a read from the disk. A search
  through the whole Linux source took 2.2 s then and 0.1 s cached.
- **Hitches.** 15 threads that wake every millisecond were 4 ms late at worst in
  the minute of the first step and 2.4 ms during the compaction of 0.5 s. In
  the 40 s around that one the worst was 13.6 ms, 3 s after it. The run without
  the change had up to 17 ms at the same places, an earlier one 38 ms. In two
  other runs a page moving at 60 Hz missed no frame during compactions of 0.2
  to 0.8 s.
- **CPU time.** A step with nothing to do takes 17 to 31 ms, so 0.2 to 0.4 s an
  hour. Evicting 2 GB took under 1 s.
- **What a compaction can't join.** Half of the 1.1 GB left lay beside pages of
  the kernel that can't move. On btrfs a step joined only 2.1 GB to 1.7 GB.

After those runs, the script got one more change so it notices new files
arriving during an eviction instead of checking only once at the start. On
2026-12-31 we ran the final script by hand on the same Mac in an 8 GB VM with
12 vCPUs and Linux 7.4, over three runs 5 minutes apart with files on btrfs.
The second run evicted 1.6 GB of a 2 GB file in 0.4 s while a 400 MB file
written in between stayed intact and the remaining 0.4 GB of the old file
waited under the lower memory zone rule. Before the third run the VM had
already given back 2 GB another way, so that run evicted nothing as described
above. The case that last change covers, new files arriving during an
eviction, has only happened in tests and the emulator so far, not in a real
VM.

Not measured: a VM with 48 GB, where a compaction has three times the memory to
go through, huge pages at `always` and the stock kernel on a real VM (both only
in the emulator or the tests), and a Mac that slept in between.

## Rejected

- **`memory.reclaim` on the root cgroup.** It takes from every cgroup by its
  size and can't spare what was read last.
- **A service in the VM.** The app already asks the VM for memory, needs no
  Update VM for it, and stops when QEMU finds the Mac keeping the pages.
- **`vm.compaction_proactiveness`.** It aims at huge pages. At 90 it took
  1500 MB in small blocks to 1316 MB in 24 s. In the next run one compaction
  took 1460 MB to 597 MB in 0.3 s.
- **Compacting right when an app closes.** The next step comes at most 5
  minutes later.
