# 0080: On the memory-optimized kernel the VM joins its scattered free memory every 5 minutes

Status: accepted, built (`memory-cold-cache`), no setting. Only for VMs with
the memory-optimized kernel (MGLRU), beside the give-backs of ADR 0059, which
stay as they are. Sizes are binary (1 GB = 1024 MB).

## Context

Free page reporting takes blocks of 256 KiB and up. After a browser with 16
tabs closed, 1.5 to 2.4 GB of free memory was in smaller blocks, which stay on
the Mac. A compaction joins them (ADR 0059), but it waited for a quiet VM with
little outside QEMU's resident memory. Graphics count there, so on a 24 GB Mac
with a 5K desktop (3.5 to 5.5 GB of graphics) it hardly ever ran.

## Decision

- **A compaction every 5 minutes** (`giveback.sh working`), asked by the app's
  existing 5 s look, also while someone works. It is due when 1/32 of the VM
  more (448 MB of 14 GB, 1.5 GB of 48) is in small blocks than the last one
  left. It has to be relative, because a compaction can leave more than the
  256 MB that start one elsewhere, and a fixed limit would compact every time.
- **It waits** while the VM waits for memory (PSI), while macOS's pressure is
  above normal, and until macOS has compressed less than 256 MB in the last
  minute, of any process, because macOS would have to decompress what moves.
  What it compressed earlier doesn't count. We first left the compaction out
  from 2 GB of the VM on. On a Mac with 1.5 to 2 times the VM's memory, macOS
  held that much at every step of an hour of work, so none ran. One that we
  started by hand there, with 6.3 GB of the VM compressed, took 0.8 s and
  joined 4.8 GB in small blocks to 2.5 GB.
- **It stops after 2 s**, since someone may be working. One that joined 256 MB
  or more by then goes on 5 minutes later while 1/32 of the VM or more is still
  in small blocks.
- **macOS's memory warning goes first.** The app looks for one before it starts
  a give-back and again when one is done.
- **A stock kernel** answers `act=stock`, as we measured none. It is asked
  again every 2 hours, because the VM may restart with another one.
- **What shows**: a line in qemu.log for each one that joined 256 MB or more,
  `working=` and `working_mb=` in `logs/memory-giveback`, and `omacvm check`'s
  "VM memory" line.

## Measured

On 2027-01-01 on an Apple silicon Mac, in VMs with 18 vCPUs and a home disk on
xfs. Each run was 20 minutes of browser tabs, kernel builds and file copies,
with a program that takes 5 GB and the browser closed in between. The runs used
an earlier version of the step. On 7.4 that one also took files out of the cache
(Rejected), on 7.3.10 it only compacted.

| | in small blocks, 1st time | took | 2nd time | took |
|---|---|---|---|---|
| Linux 7.3.10, 16 GB | 4.2 to 1.4 GB | 0.7 s | 3.6 to 3.1 GB | 0.2 s |
| Linux 7.3.10, 24 GB | 5.0 to 1.9 GB | 0.6 s | 4.5 to 4.2 GB | 0.4 s |
| Linux 7.4, 24 GB | 4.9 to 2.6 GB | 0.5 s | 4.7 to 4.3 GB | 0.3 s |

- **Hitches.** A timer and a small program in the VM were never held up for
  5 ms around any of them.
- **What it's worth.** It helps after something big closed. The average over a
  run was the same with and without it, because the next build or browser took
  the memory again.
- **How much it joins varies.** In a 16 GB VM on Linux 7.4, with 4 to 7 GB in
  which 16 KB in use and 16 KB free took turns, nine compactions joined 1.8 of
  2.7 GB on average, between 0.3 and 2.6 GB. The kernel ends one early at a
  large folio that it finds no free block for (`mm_compaction_end` says
  `contended`). Two and three in a row joined 1.85 and 1.9 GB, which is within
  the spread, so a step runs one.
- **What it can't join** lies beside pages of the kernel that can't move, about
  half of what was left in a 14 GB VM.

Not measured: a VM with 48 GB, where a compaction has more memory to go
through, and huge pages at `always`.

## Rejected

- **Files that nobody read for a while.** We built a step that also took those
  from the cache every 5 minutes and dropped it, because Linux can't say which
  files they are. MGLRU's generations show when a generation was opened, and a
  page just read goes into the oldest or the second oldest. So the step noted
  how many pages the oldest one had and took that many 5 minutes later. That
  counts on the order within it, which two things break:
  - Up to Linux 7.3, `inc_min_seq` turns the order around whenever it folds the
    oldest generation into the next. Linux 7.4 keeps it ("mm/mglru: move folios
    from oldest gen to second-oldest gen from head to tail").
  - From Linux 7.4 on, a cgroup that ends puts its files at the old end of the
    parent's list (`__lru_gen_reparent_memcg`). Omarchy starts apps in a scope
    of their own, so each app that closes does this. We read files of 500 MB
    with a step every 24 s. With a scope for each, the file just read was gone
    after the next step, and one of the oldest stayed to the end. In a cgroup
    that went on, the order was right.

  It gave back 0.7 GB once in 20 minutes of work.
- **`vm.compaction_proactiveness`.** It aims at huge pages. At 90 it took
  1500 MB in small blocks to 1316 MB in 24 s. One compaction then took 1460 MB
  to 597 MB in 0.3 s.
- **Compacting right when an app closes.** The next one comes at most 5 minutes
  later.
