// Test for qemu-mac-mic.patch: a made-up microphone for QEMU that starts
// slowly, fails, goes away or changes, so the VM's behaviour can be checked
// without a microphone.
//
// The Mac's default input becomes a tone at SLOWMIC_RATE Hz (default 48000)
// whose AudioDeviceStart takes SLOWMIC_MS milliseconds (default 400). The first
// character of the file SLOWMIC_STATE changes it while the VM runs:
//   1  the first microphone (also without the file)
//   2  a second, louder one is the default input
//   f  the first microphone is the default input and fails to start
//   g  the same, and the IO of the second one stops
//   0  the Mac has no microphone, and one that records is gone
//   s  the IO of a running microphone stops, and nobody is told; from "1" on,
//      the next start works again
//
// mac-mic-qemu.py does this without a VM (test-mac-mic-qemu.sh). By hand:
//
//   clang -dynamiclib -o slowmic.dylib slow-capture-start.c \
//     -framework CoreAudio -framework CoreFoundation
//   codesign -s - -f slowmic.dylib
//
// Load it into the development runtime (runtime/.build, ad hoc and without
// the hardened runtime, so dyld takes DYLD_INSERT_LIBRARIES): a folder with
// runtime/.build/firmware (a link to the real one) and
// runtime/.build/qemu-gpu-runtime/bin/qemu-system-aarch64, a script that
// exports DYLD_INSERT_LIBRARIES=<path>/slowmic.dylib and execs the real QEMU.
// Then start a VM with that folder:
//
//   open -n --env OMACVM_RESOURCES=<folder> --env SLOWMIC_MS=7000 \
//     dist/OmacVM.app --args --start --vm "<test VM>"
//
// The app starts QEMU without a recording device while macOS does not let the
// app use the microphone. A QEMU started by hand with the same -audiodev and
// in.voices left out needs no permission.
//
// Expected: record-gap.py in the VM finds no gap in the playback. A recording
// is silent until the microphone runs, and again while it is gone; after "0"
// the sound comes back within about a second of "1", after "f" with QEMU's next
// start (1, 2, 4, 8, then 16 s after the last one), and after "s" about two
// seconds after it stopped, or five later if "1" came after QEMU's new start.
// With SLOWMIC_MS=7000 qemu.log says "did not start within 5
// seconds", then "started late".
#include "fake-mic.h"
#include <math.h>
#include <stdio.h>
#include <stdlib.h>

static int state(void)
{
    const char *path = getenv("SLOWMIC_STATE");
    FILE *file = path ? fopen(path, "r") : NULL;
    int c = file ? fgetc(file) : '1';

    if (file) {
        fclose(file);
    }
    return c;
}

static int fake_mic_default(void)
{
    int c = state();

    return c == '0' ? FAKE_MIC_NONE : c == '2' ? 1 : 0;
}

static OSStatus fake_mic_start(int n)
{
    const char *ms = getenv("SLOWMIC_MS");

    fprintf(stderr, "slowmic: microphone %d starts\n", n + 1);
    usleep((useconds_t)(ms ? atoi(ms) : 400) * 1000);
    return n == 0 && (state() == 'f' || state() == 'g') ?
           kAudioHardwareNotRunningError : noErr;
}

__attribute__((constructor)) static void rate(void)
{
    const char *hz = getenv("SLOWMIC_RATE");

    fake_mic_rate = hz ? atoi(hz) : fake_mic_rate;
    fprintf(stderr, "slowmic: loaded\n");
}

// 1 kHz, with an offset so that no sample is 0 for long.
static bool fake_mic_sound(int n, float *sound, int frames)
{
    static unsigned long at[FAKE_MICS];
    int c = state();

    for (int i = 0; i < frames; i++, at[n]++) {
        sound[2 * i] = sound[2 * i + 1] = 0.05f + (n ? 0.7f : 0.3f) *
            (float)cos(2 * M_PI * 1000 * at[n] / fake_mic_rate);
    }
    return c != 's' && c != '0' && !(c == 'g' && n == 1);
}
