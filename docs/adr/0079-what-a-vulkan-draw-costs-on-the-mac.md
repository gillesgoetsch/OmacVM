# 0079: What a Vulkan draw costs on the Mac

Status: accepted, built (`kosmickrisp-draw-upload`, `venus-object-cache`).

## Context

A Vulkan app in the VM has one thread on the Mac that takes each of its calls
from a ring, checks it and makes it in KosmicKrisp. In an app with many draws
that thread sets the frame rate. WebGL Aquarium with 30,000 fish (Chromium on
Vulkan in a VM with 15 CPUs and 14 GB, 2560x1440, on an Apple silicon Mac with
macOS 27.3.1) ran at 45 fps, and the thread worked 18 ms on each frame.

A profile showed three costs that have nothing to do with the app's drawing:

1. KosmicKrisp copied 2240 bytes to the GPU for every draw with a changed push
   constant or descriptor set. Nearly half of it was room for dynamic buffers
   that no shader had.
2. It kept 33 recording buffers per command pool, so a frame with more draws
   made new Metal heaps every time.
3. vkr looks up each object a command names. It took a mutex and searched a
   hash table each time, 19 to 33 % of the thread's time.

## Options

For KosmicKrisp:

1. Take Mesa main (102f3da1866) and patch it. A draw costs the same there as at
   our pin, and the code to change is the same. main also brings geometry
   shaders and new barriers. The first is more for guests to reach that vkr has
   no checks for. The second changes how passes are split, which vkr's cap on
   Metal passes counts on (`virgl-venus-encoder-cap.patch`).
2. Patch the pinned Mesa.

For the lookups:

1. A table of the objects named last, one slot per low bits of the id, behind
   the context's dispatch lock (ADR 0065's fourth amendment).
2. Keep the hash table, but with a cheaper hash and without the mutex where the
   dispatch lock is held. Nothing can go stale. Aquarium gained 7 %, the table
   17 %.

## Decision

For KosmicKrisp option 2, `mesa-kosmickrisp-draw-upload.patch`. A newer Mesa is a
change of its own.

- A draw uploads the dynamic buffers up to the last one that a shader bound so
  far in the command buffer has in its layouts.
- A command pool keeps up to 128 MB of recording buffers (4 MB before) and once
  a second frees half of those that no recording needed.

For the lookups option 1, `virgl-venus-object-cache.patch`.

- Ids leave the object table in one function, and it clears the slot too. The
  runtime's build stops when a second place takes ids out of the table.
- Only a thread that holds the dispatch lock reads or fills the slots.

## Consequences

WebGL Aquarium in the VM (30,000 fish, no frame limit, window hidden, medians of
3 runs each in turns, the Mac's load 13 to 31 before each run). "Busy" is a busy
loop per core of the Mac:

| | quiet | busy | the ring's thread, quiet |
|---|---|---|---|
| before | 45 fps | 32 fps | 18.1 ms a frame |
| draw upload | 86 fps | 64 fps | 8.2 ms |

The object slots, in an earlier session with a load of 9 to 15 before each run but
one (medians of 2 to 4 runs in turns). Its KosmicKrisp uploaded the same and kept
its recording buffers by another rule:

| | quiet | busy | the ring's thread, quiet |
|---|---|---|---|
| before | 47 fps | 38 fps | 17.1 ms a frame |
| draw upload | 87 fps | 70 fps | 8.2 ms |
| draw upload, object slots | 102 fps | 79 fps | 7.0 ms |

With both as they are now and the Venus threads at user-initiated priority the
later session gave 106 fps on a quiet Mac and 87 on a busy one, at 6.6 ms a
frame. The Mac's GPU was 58 % busy then, and 37 % at 45 fps.

The gain is the Mac's CPU time, so a smaller GPU sets the limit earlier.

- A draw natively on KosmicKrisp, with a new root table each time: 0.28 to 0.15
  us of the recording thread at 3,000 draws a frame, 0.43 to 0.14 us at 20,000
  and 0.47 to 0.14 us at 60,000 (medians of 5 runs in turns).
- Memory natively: frames of 60,000 draws hold 91 MB (149 MB before), with three
  command buffers in turn 232 MB (408 MB before). After 6 seconds of small frames
  it is 24 MB, as before. In Aquarium QEMU's GPU memory is the same as before
  (1.1 GB).
- vkr's account of host memory misses about 11 MB for 60,000 draws with a push
  constant each, until the app destroys the command pool.
- Vulkan CTS 1.4.7.0 on KosmicKrisp, 152,313 cases of descriptors, push
  constants, dynamic buffers and state, secondary command buffers, memory, draws
  and robustness: the same result for every case before and after, no failure.
- A shader reads past the upload only if the count of its dynamic buffers is
  wrong. A driver that fills the rest with 0xaa passed 48,691 of those cases the
  same way, and one that uploads an entry too few failed 791 of 1,135.
- 99.98 % of Aquarium's lookups found their object in the 1024 slots. With 4096 it
  ran at the same frame rate.
- The `t-object-cache-` cases of `Tests/virgl/test-venus-commands.c` run at every
  runtime build, on MoltenVK, and on KosmicKrisp too when the runtime has it and
  the Mac runs macOS 26 or newer.
- Not measured: a Mac with fewer CPU or GPU cores, macOS 26 and a VM window in
  front.
