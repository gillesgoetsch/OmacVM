# 0078: On the memory-optimized kernel the VM gives back unused files every 5 minutes

Status: accepted, built (`memory-cold-cache`), no setting. Only for VMs with
the memory-optimized kernel (MGLRU). Every other VM keeps the idle give-back
of ADR 0059. This record replaces what 0059 says about that kernel.
Sizes are binary (1 GB = 1024 MB). All rows are from 2026-12-31.

## Context

Since 3.2.18 a quiet VM gives back its cold file cache and compacts its free
memory (ADR 0059). On the memory-optimized kernel that left two things on the
Mac:

- **The file cache.** MGLRU counts nearly all of it as inactive, so the idle
  step couldn't tell what was in use and left all of it (`act=mglru`). A
  14 GB VM that had unpacked the Linux source, searched it and read `/usr`
  held 12.9 GB of the Mac's memory (4.2 GB before) and kept it until macOS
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
walks the page tables and moves the used ones to the youngest. A VM on Apple
silicon shows 0x0001. There Linux looks at a mapped page when it is about to
evict it and keeps it if it was used. In the emulator a file that was mapped
and touched all the time stayed both ways. Both count only the processes of
the cgroup that the page belongs to, which is the first one that read it. A
library that only other cgroups still use goes once and then belongs to the
one that reads it back.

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
- **So a file goes 5 to 10 minutes after it came into the cache.** Mapped
  files stay while their cgroup uses them. A file that is only read with `read()` can go although it
  was read again a moment ago, because a read of a cached page counts up but
  doesn't move the page. MGLRU mostly passes over files that are read again
  and again, but it promises that for none. A file that went and came back is
  counted at the next step and can go at the one after, so it comes from the
  disk again about once in 10 minutes at most.
- **An eighth of the VM always stays as cache**, 1.8 GB of 14 and 6 GB of 48.
  While macOS compresses, ADR 0059's give-back still goes down to 1 GB.
- **A step starts no eviction after 8 s.** What it doesn't get to is still the
  oldest at the next one. A 14 GB VM never needed that long. A 48 GB VM with a full
  cache would take a few steps.
- **Compaction in the same step**, when 1/32 of the VM more (448 MB of 14 GB,
  1.5 GB of 48) is in small blocks than the last compaction left. It has to be relative, because a compaction can
  leave more than the 256 MB that start one elsewhere, and a fixed limit would
  compact every time. Still not while the VM waits for memory (PSI), macOS's
  pressure is above normal, or macOS has compressed min(2 GB, a quarter of the
  Mac) or more of the VM (`giveback.sh coldcache`). The VM's graphics no
  longer count there, as compaction doesn't move them.
- **The idle give-back stops** once the VM has answered as the
  memory-optimized kernel. A stock kernel answers `act=stock`. It is asked
  again every 2 hours, as the VM may restart with another one, and keeps the
  idle give-back.
- **If the file is missing, has another format or takes no commands**, the VM
  answers `act=nogens` and only the compaction runs. The step reads the file
  again after each eviction and stops at the first line it doesn't know.
- **What shows**: a line in qemu.log once the kernel is known and one for each
  step that gave back 256 MB or more; `cold=`, `cold_mb=`, `cold_at=` and
  `cold_act=` in `logs/memory-giveback`; and `omacvm check`'s "VM memory"
  line, which also says when the kernel doesn't show the ages.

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
stays for up to twice the step.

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
