# 0084: The VM's browsers on Vulkan, without X11 and without a copy

Status: accepted, built (`browser-vulkan`). Builds on
[0035](0035-graphics-setting.md) and [0047](0047-vulkan-windows-without-a-copy.md).

## Context

Chrome in the VM draws pages and WebGL with OpenGL. Each call goes through virgl to
Apple's OpenGL. Chrome can also draw with Vulkan, through ANGLE, Venus and
KosmicKrisp on Metal, which is much faster with many draws. Up to now that needed
X11, flags and a copy of each frame through shared memory.

Chrome doesn't composite with Vulkan on Wayland, but it takes ANGLE on Vulkan as
its OpenGL there. It then makes its window buffers with the guest's GBM and
imports them into Vulkan, and it does the same with each picture of a decoded
video. On the Mac these buffers are OpenGL textures of vrend. Venus couldn't
import them, so Chrome's GPU process ended and Chrome drew on the CPU.

Apple's OpenGL can't draw into memory that Vulkan uses, except into an IOSurface
bound as a `GL_TEXTURE_RECTANGLE`. KosmicKrisp can import the pages of an
IOSurface as host memory, but it had no linear images to draw into.

## Options

1. Keep the pictures in one place, an IOSurface, with vrend on a RECTANGLE
   texture. Hyprland's shaders sample 2D textures, so vrend would need a 2D copy
   for each of them anyway.
2. Keep the texture as it is and give it an IOSurface beside it. The GPU copies
   the picture from one to the other when the other side needs it.
3. virglrenderer !1750 emulates shared memory between Venus contexts. vrend
   isn't part of it, and vrend's buffers are the ones Chrome needs.
4. Move the whole desktop to Vulkan (Zink in the guest). Zink on KosmicKrisp has
   OpenGL 2.1 only ([0064](0064-ghostty-on-the-cpu.md)'s amendment has the one
   app that gets more).

## Decision

Option 2.

- `virgl-venus-classic-import.patch`: a 2D texture that a Venus context attaches
  gets an IOSurface, laid out as KosmicKrisp lays out a linear image. vkr imports
  its pages for the one image the memory is dedicated to, after it checked the
  format, the size and the row pitch. Only textures a Venus context attaches pay
  for it.
- vrend copies the texture into the IOSurface at the end of a submit or an upload
  that wrote it. It waits for that copy on the CPU, because a fence that Apple's
  OpenGL makes in another context signals before the copy is done (20 % of 200
  uploads read the old picture, 2027-01-01). It copies the other way before it reads
  the texture. Both copies run on the GPU and keep every byte.
- `mesa-kosmickrisp-linear-attachments.patch`: KosmicKrisp draws into linear
  images (Mesa !44990, still in review). Ours also makes the input attachment views of
  an image that has only the input usage.
- A decoded picture is one image with two planes in two buffers. ANGLE binds them
  one by one, and vkr makes the image `DISJOINT` for that.
- When the Mac's driver loses a device, `virgl-venus-device-lost-backoff.patch` lets
  the VM make new ones at once the first two times in 30 minutes. It used to hold them
  for 10 seconds from the first. Chrome asks again at once, and without an answer it
  draws on the CPU until it is closed.
- The feature `browser-vulkan` puts two switches into the flags files of Chrome,
  Chromium and Brave. A unit checks before each desktop start that the app shares
  pictures (`omacvm.vkbrowser=1`) and that the VM has a Venus driver, and takes
  the switches out if not. The app leaves the marker out with OpenGL graphics,
  MoltenVK, GPU safe mode, HDR and Show frames directly.
- The second switch turns off primitive restart for lists. Metal has it for strips
  only, so KosmicKrisp would rewrite the indices of each draw in a compute pass.

## Consequences

Chrome 159 on OpenGL before this change against Chrome on Vulkan with it, in turns with a
new VM start each time, three rounds on 2027-01-02 at a load of 2 to 16. Both builds had
#929, #930 and #946, which make draws on KosmicKrisp cheaper. The VM had Linux 7.4, Mesa
26.3.1 and a hidden window of 2560x1440 at 60 Hz. Video counts the first 10 seconds, with
the start of the page in them.

| Test | OpenGL | Vulkan |
| --- | ---: | ---: |
| WebGL Aquarium, 30,000 fish, no frame limit | 55 to 59 fps | 140 to 154 fps |
| The same at the display's 60 Hz | 44 to 45 fps | 60 fps |
| Page with 150 shaders, first visit | 5.1 to 5.4 s | 4.2 to 4.9 s |
| The same page again | 5.1 to 5.5 s | 0.4 s |
| Scrolling a long page, slowest 1 % of frames | 16.8 ms | 16.8 ms |
| Video, H.264 1080p60 | 47 fps | 47 to 57 fps |
| Video, HEVC 2160p60 | 46 to 47 fps | 49 to 58 fps |
| HEVC 2160p60, dropped of about 600 frames | 3 to 9 | 10 to 18 |
| 20 tabs, time to switch, median | 33 to 34 ms | 33 to 34 ms |
| Chrome's start | 4.1 s | 4.1 s |
| QEMU's memory with 20 tabs | 5.8 to 5.9 GB | 6.1 to 6.2 GB |
| QEMU's memory with the Aquarium | 7.0 to 7.4 GB | 7.4 to 7.5 GB |

- A page whose shader never ends costs Chrome its GPU process, and WebGL works again in
  the next page. On OpenGL the Mac's GPU hung again every 10 seconds while the page was
  open.
- Each picture a browser shares takes its size once more on the Mac, 15 MB for one of
  2560x1440.
- Decoded pictures are 1088 rows high for 1080 rows of video. On OpenGL Chrome squeezes
  them into 1080 rows. On Vulkan it cuts the last 8 off, which is right.
- HDR and Show frames directly keep the browsers on OpenGL until their buffers are shared
  too.
- It works with the Venus drivers of Mesa 26.2.4 and 26.3.1 in the VM.

