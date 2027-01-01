# 0079: What a Vulkan draw costs on the Mac

Status: accepted, built (`kosmickrisp-draw-upload`).

## Context

A Vulkan app in the VM has one thread on the Mac that takes each of its calls
from a ring, checks it and makes it in KosmicKrisp. In an app with many draws
that thread sets the frame rate. WebGL Aquarium with 30,000 fish (Chromium on
Vulkan in a VM with 15 CPUs and 14 GB, 2560x1440, on an Apple silicon Mac with
macOS 27.3.1) ran at 45 fps, and the thread worked 18 ms on each frame.

A profile showed two costs that have nothing to do with the app's drawing:

1. KosmicKrisp copied 2240 bytes to the GPU for every draw with a changed push
   constant or descriptor set. Nearly half of it was room for dynamic buffers
   that no shader had.
2. It kept 33 recording buffers per command pool, so a frame with more draws
   made new Metal heaps every time.

## Options

1. Take Mesa main (102f3da1866) and patch it. A draw costs the same there as at
   our pin, and the code to change is the same. main also brings geometry
   shaders and new barriers. The first is more for guests to reach that vkr has
   no checks for. The second changes how passes are split, which vkr's cap on
   Metal passes counts on (`virgl-venus-encoder-cap.patch`).
2. Patch the pinned Mesa.

## Decision

Option 2, `mesa-kosmickrisp-draw-upload.patch`. A newer Mesa is a change of its
own.

- A draw uploads the dynamic buffers up to the last one that a shader bound so
  far in the command buffer has in its layouts.
- A command pool keeps up to 128 MB of recording buffers (4 MB before) and once
  a second frees half of those that no recording needed.

## Consequences

WebGL Aquarium in the VM (30,000 fish, no frame limit, window hidden, medians of
3 runs each in turns, the Mac's load 13 to 31 before each run). "Busy" is a busy
loop per core of the Mac:

| | quiet | busy | the ring's thread, quiet |
|---|---|---|---|
| before | 45 fps | 32 fps | 18.1 ms a frame |
| draw upload | 86 fps | 64 fps | 8.2 ms |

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
- Not measured: a Mac with fewer CPU or GPU cores, macOS 26 and a VM window in
  front.
