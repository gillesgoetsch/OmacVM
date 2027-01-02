# 0083: The VM's timers on time (the vCPU threads in latency tier 0)

Status: accepted, built (`vcpu-timers`).

## Context

macOS ends the timed wait of an ordinary thread late, so that it can wake
several threads at once. For a vCPU thread that is up to a quarter of the wait
and 5 ms at most. While nobody uses the Mac macOS doubles both.

A vCPU that sleeps waits inside `hv_vcpu_run` until its guest's next timer is
due, so every timer of the guest can be that late. Linux's virtio-gpu makes its
vblank with such a timer. It stamps each frame with the time it planned, so
tools in the VM report perfect frames.

How late macOS 27.3.1 ends a wait of one frame, p50, p99 and worst in ms, with a
user at the Mac. With nobody there each row but the last is about twice as late.

| Thread | 120 Hz | 60 Hz |
|---|---|---|
| a vCPU before | 1.4 / 2.1 / 2.1 | 1.4 / 4.2 / 4.2 |
| latency tier 0 | 0.9 / 1.0 / 1.0 | 0.7 / 1.1 / 1.2 |
| QoS user-initiated | 1.3 / 2.1 / 2.1 | 1.9 / 4.2 / 4.2 |
| the clock saver's group (ADR 0073) | 1.8 / 2.1 / 2.1 | 3.1 / 4.2 / 4.2 |
| the clock saver's group, latency tier 0 | 1.0 / 1.0 / 2.3 | 1.0 / 1.1 / 1.2 |
| real time | 0.01 / 0.01 / 0.02 | 0.01 / 0.01 / 0.02 |

## Options

1. Latency tier 0 for every vCPU thread, set once at its start. The priority
   stays, so there is nothing to take back.
2. Real time for a vCPU thread while it mostly sleeps, taken back when it works.
3. A priority above the Mac's ordinary threads.

## Decision

Option 1. `qemu-hvf-vcpu-timers.patch` sets `THREAD_LATENCY_QOS_POLICY` to
tier 0 on each vCPU thread before it counts as created.

Real time is exact, but it can stall the Mac. All vCPUs can hold it at once when
they start to work, and with a load that works for 60 of every 200 ms an app's
main thread on the Mac waited 9.9 ms for a core and its input 18 ms. With tier 0
it was 0.04 ms for both.

A higher priority does nothing for the timers, as the table shows. A build on all
vCPUs at user-initiated made the Mac's threads of the default class wait up to
129 ms.

## Numbers

Measured on 2027-01-01 with the memory-optimized kernel 7.4 and the spinlocks for a
VM of #928, a vCPU for each core of the Mac, and the VM's window on a virtual
display with 5120x2880 pixels at 120 Hz. A frame is repeated when the display's
tick finds no new one.

The time between two ticks of the guest's vblank, p1 to p99, was 6.6 to 10.3 ms
before and 7.4 to 9.3 ms with tier 0.

Repeated frames, each number the mean of one start of the VM:

| | before | latency tier 0 |
|---|---|---|
| a light animation (eglgears), run 1 | 0.8, 2.0, 2.2, 6.3, 6.3, 9.9 % | 0.1, 0.1, 0.3, 1.6, 1.6, 1.7 % |
| the same, run 2 | 0.2, 0.2, 2.6 % | 0.2, 0.4, 0.4, 0.8 % |
| scrolling in Chromium | 0.5, 0.7, 0.8, 0.8, 1.0, 1.6 % | 0.3, 0.3, 0.5, 0.5, 0.5, 0.7 % |

With the light animation the starts differ because each one meets the display's
ticks at another moment. Run 2 had one more start before, with 24 %. It isn't in the table,
as its frames came up to 50 ms apart and a late timer can't cause that.

Scrolling together with a kernel build in the VM and 8 busy threads on the Mac
repeats 12 to 18 % of the frames in both variants.

The cost, medians in one start with both variants in turns:

| | before | latency tier 0 |
|---|---|---|
| idle desktop, QEMU's power | 6.9 mW | 5.1 mW |
| idle desktop, QEMU's wakeups | 228/s | 207/s |
| light animation, power | 161 mW | 161 mW |
| light animation, wakeups | 5280/s | 5380/s |

Right after each of the 12 starts of run 1 the idle desktop took 28 to 39 mW before
and 30 to 36 mW with tier 0. So no cost of tier 0 shows when the VM is idle.

## Consequences

- macOS allows itself 1 ms for a vCPU's timer instead of 5, and 2 ms instead of
  10 while nobody uses the Mac. This holds for all timers of the guest, not only
  for vblank. It is no guarantee, and a busy Mac can still be later.
- Light animations repeat fewer frames. Scrolling gains about one frame in two
  seconds, and a VM under load gains nothing.
- The clock saver (ADR 0073) keeps the tier when a vCPU joins its group and
  when it leaves (`test-vcpu-timers.c`).
- Not measured: sleep and wake of the Mac, a Mac with fewer cores, a real 120 Hz
  display and macOS 26.
