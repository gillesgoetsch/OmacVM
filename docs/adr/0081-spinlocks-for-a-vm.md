# 0081: Spinlocks for a VM in the memory-optimized kernel

Status: proposed, built (`vm-spinlock`). On in the memory-optimized kernel,
`nopvspin` on the kernel's command line turns it off.

## Context

When other programs filled the Mac's cores, work in the VM did not get a bit
slower, it crawled. With 8 busy threads on an 18-core Mac, a small kernel build
in a VM with 18 vCPUs took 22 s to over a minute instead of 9 to 11 s.

Linux's queued spinlocks hand the lock over in strict order. A vCPU is a
thread of macOS, which can take the core away at any time. When that happens
to the vCPU that is next in line, the lock is free, nobody may take it and
every vCPU behind it waits. With as many vCPUs as cores it happened on a calm
Mac too.

x86 and LoongArch have a fallback for this, `virt_spin_lock()`. In a VM a
contended lock goes to whichever vCPU takes it first (test-and-set). The hook
is in Linux's generic code, but arm64 leaves it empty.

## Decision

- **`src/kernel/linux-arm64-virt-spinlock.patch`** gives arm64 the fallback
  of x86. A waiter sleeps in WFE until the lock changes, as everywhere on
  arm64. It is on the slow path only, behind a static key, so a lock that
  nobody else wants costs what it did.
- **It is on when QEMU made the machine**, which QEMU writes into the ACPI
  tables (FADT, Hypervisor Vendor Identity). The exception level cannot tell.
  Laptops with a Snapdragon X start Linux at EL1 under a hypervisor of their
  own ([lkml, May 2025](https://lkml.iu.edu/2505.0/00567.html)), and nested
  virtualization starts a guest at EL2. Linux decides it before it starts the
  second CPU, and `dmesg` says `arm-pv: test-and-set spinlocks`.
- **`nopvspin`** turns it off, the name that a KVM guest on x86 has for it.
- **When the patch no longer fits, the kernel is built without it.**
  `thp-pkgbuild.py` adds it to Arch Linux ARM's package. `prepare()` applies
  it and compiles the two files it changes before the long build starts. When
  it doesn't fit a new Linux or doesn't compile, `prepare()` leaves it out and
  the kernel is built as before. The build says which of the two it was, and
  `omacvm check` has a "VM spinlocks" line.
- **No kernel build only for this.** A VM gets it with its next one.

## Measured

On 2026-12-31, on an Apple silicon Mac with 18 cores and macOS 27.3.1. The VM
had 18 vCPUs, 12 GB and a hidden window, Omarchy 4.6 and
Linux 7.4 from the same package with and without the patch, MGLRU on. "Busy"
is 8 threads of ordinary priority that spin on the Mac. Other jobs on that Mac
used 0.3 to 13 cores beside the test. Median with the lowest and highest, 3
runs without and 5 with the patch, in turns.

Huge pages "always", as this kernel sets them:

| | calm, before | calm, after | busy, before | busy, after |
|---|---|---|---|---|
| a small kernel build, `make -j18` | 9.6 s (8.9 to 10.7) | 9.6 s (8.7 to 10.8) | 30.1 s (21.6 to 30.8) | 11.4 s (11.0 to 11.6) |
| every vCPU touches 256 MB in 4 KiB pages | 0.79 s (0.47 to 12.9) | 0.19 s (0.18 to 0.23) | 16.9 s (7.4 to 22.7) | 0.23 s (0.23 to 0.47) |
| the same in huge pages | 20 ms (18 to 22) | 18 ms (18 to 22) | 21 ms (20 to 21) | 20 ms (18 to 35) |
| a 1 GB file mapped and read by all vCPUs | 0.23 s (0.19 to 5.2) | 0.04 s (0.03 to 0.04) | 8.4 s (7.4 to 14.9) | 0.04 s (0.04 to 0.11) |
| a small program every 2 ms during the build, p99 | | | 120 ms (4 to 126) | 2.7 ms (2.6 to 3.2) |
| its longest round | | | 270 ms (244 to 571) | 22 ms (12 to 37) |
| small files made, renamed and deleted on btrfs | 25,700/s | 25,700/s | 20,400/s | 22,100/s |
| the same on xfs (one run before) | 52,900/s | 61,400/s | 46,400/s | 50,300/s |
| Speedometer 3.1 in Chrome | 47 (46 to 48) | 49 (35 to 51) | 38 (34 to 39) | 39 (38 to 40) |

The build with huge pages on "madvise", which Omarchy 4.6 sets at boot, took
11.0 and 16.5 s before and 9.7 and 14.2 s after on the calm Mac. On the busy
one it was stopped after 50 s twice before and took 14.5 and 16.3 s after.
These runs used one kernel with a switch between the two locks.

One spinlock that all 18 vCPUs take over and over, held for 0.3 µs with about
0.6 µs between two takes (huge pages "always"):

| | calm, before | calm, after | busy, before | busy, after |
|---|---|---|---|---|
| takes a second | 71,000 (13,000 to 140,000) | 1.8 million | 1,030 (1,010 to 1,150) | 1.5 million |
| wait, p99 | 6.1 ms (3.8 to 17.7) | 0.03 ms | 66 ms (49 to 71) | 0.02 ms (0.02 to 0.03) |
| longest wait | 36 ms (11 to 154) | 57 ms (32 to 98) | 94 ms (66 to 103) | 111 ms (57 to 129) |

Lock torture (`locktorture`, 36 writers, for `rw_lock_irq` also 36 readers) on
the same VM:
`spin_lock_irq` for 3 minutes calm, then `spin_lock_irq` for 4,
`rw_lock_irq` for 2.5 and `raw_spin_lock_irq` for 2.5 minutes with the 8
busy threads. No failure, no stall and no lockup in 12 minutes.

## Consequences

- The lock is no longer fair, and in theory a vCPU can wait without limit. The
  longest waits stayed about as long as with the queue. There a waiter waits
  for every vCPU in front of it, here until it wins the lock.
- Code that asks if someone waits for a spinlock (`spin_is_contended()`,
  `cond_resched_lock()`) always hears no, so a long loop under a lock doesn't
  step aside early. It is the same in the VMs on x86 that use the fallback.
- Mutexes and rwsems still spin in a queue of their own (`osq_lock`). They
  leave it early when the scheduler wants the vCPU for another task, or when
  the hypervisor says that the vCPU in front isn't running, which HVF doesn't.
- BPF's resilient spinlocks (`bpf_res_spin_lock`) keep the queue. They have a
  timeout and a hook of their own.
- When Linux changes these files, the patch stops fitting and new kernels are
  back to the queue until someone updates it. Only the end of the build and
  `omacvm check` say so.

## Rejected

- **A paravirtual lock**, which Linux has for KVM on x86. HVF and QEMU have no
  call to wait for another vCPU or to wake it, but a guest can do both itself
  with WFI and an interrupt. That was built and measured in the same kernel.
  Builds, page faults, files and Speedometer were the same as with the
  fallback. The longest wait was shorter, 25 ms against 138 ms on the busy
  Mac. It is about 100 lines more. It must not sleep in an interrupt handler,
  as the interrupt that wakes it can't arrive there, and the first version
  hung at boot because of that. arm64 has none, and its maintainer didn't
  want the interface for KVM
  ([lkml, January 2020](https://lkml.rescloud.iu.edu/2001.1/08045.html)).
- **CNA**, a queue that prefers waiters of the same NUMA node. It was never
  merged, needs NUMA and still waits for a vCPU that doesn't run.
- **`vcpu_is_preempted()`**. The hypervisor has to say which vCPUs run, and HVF
  doesn't. The plain queue wouldn't ask either.
- **Fewer vCPUs.** Without the patch, 15 vCPUs on these 18 cores still crawled
  (a build in 43 s to over a minute), and 12 cost speed on a calm Mac. With it
  16 did no better than 18: 9.4 and 9.5 s calm, 11.6 and 11.9 s busy.
- **A higher priority for the vCPU threads.** With 18 vCPUs and no patch, builds
  on the busy Mac still took 33 and 51 s.
- **`cpu_relax()` instead of WFE** in the wait, as x86 has it. It was as fast.
  WFE lets a waiting core rest.

## Not measured

- The VM's window in front, a VM with more than 12 GB and Macs with fewer
  cores.
- PREEMPT_RT, where only `raw_spinlock_t` would have the fallback. Arch Linux
  ARM's kernel doesn't set it.
