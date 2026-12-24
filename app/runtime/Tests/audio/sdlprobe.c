// sdlprobe.dylib: what QEMU's SDL audio backend really hands CoreAudio.
// For the sound-crackle measurements only (README.md here); never shipped.
//
// Injected with DYLD_INSERT_LIBRARIES into a TEST COPY of the runtime whose
// qemu-system-aarch64 is re-signed with the test identity plus
// com.apple.security.cs.allow-dyld-environment-variables and
// disable-library-validation. Interposes SDL2's open for playback and, for the
// loopback, CoreAudio's recording (fake-mic.h):
//   SDLPROBE_PCM=FILE    the playback stream as given to SDL, raw S16 stereo
//                        (truncate it to start a measurement; it is appended)
//   SDLPROBE_STATS=FILE  one line a second: callbacks, callbacks that ran dry
//                        after sound (QEMU had too little), silent frames,
//                        longest gap between callbacks
//   SDLPROBE_LOOPBACK=1  the recording device is fake and hears what playback
//                        played, about one 11.6 ms block later (round trip
//                        in the guest without a microphone)
//   SDLPROBE_MUTE=1      with the loopback: the Mac's speakers stay silent
//
// Build: cc -dynamiclib -O2 -o sdlprobe.dylib sdlprobe.c RUNTIME/lib/libSDL2-2.0.0.dylib -framework CoreAudio
// Threads: playback callback on SDL's audio thread; the fake recording
// device's own thread.
#include "fake-mic.h"
#include <mach/mach_time.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

typedef void (*cb_t)(void *, uint8_t *, int);
typedef struct {
    int freq; uint16_t format; uint8_t channels; uint8_t silence;
    uint16_t samples; uint16_t padding; uint32_t size; cb_t callback; void *userdata;
} Spec;   // SDL2's SDL_AudioSpec
extern uint32_t SDL_OpenAudioDevice(const char *, int, const Spec *, Spec *, int);

static mach_timebase_info_data_t tb;
static uint64_t now_ns(void) { return mach_absolute_time() * tb.numer / tb.denom; }

// ---- playback: record and count ----
static cb_t play_cb;
static FILE *pcm, *stats;
static uint64_t last, sec_start, maxgap, ncb, nunder, nsilent;
static int had_sound;

#define RING (1 << 18)
static int16_t ring[RING * 2];
static volatile uint64_t ring_w, ring_r;
static int mute;

static void play(void *ud, uint8_t *buf, int len) {
    play_cb(ud, buf, len);
    uint64_t t = now_ns() / 1000;
    if (last && t - last > maxgap) maxgap = t - last;
    last = t; ncb++;
    if (pcm) fwrite(buf, 1, len, pcm);
    // QEMU fills what it could not give with silence, at the end
    int16_t *s = (int16_t *)buf;
    int n = len / 4, z = 0;
    while (z < n && s[2 * (n - 1 - z)] == 0 && s[2 * (n - 1 - z) + 1] == 0) z++;
    if (had_sound && (z == n || z >= 8)) { nunder++; nsilent += z; }
    if (z < n) had_sound = 1;
    if (fake_mics_running) {
        for (int i = 0; i < n; i++, ring_w++) {
            ring[2 * (ring_w % RING)] = s[2 * i];
            ring[2 * (ring_w % RING) + 1] = s[2 * i + 1];
        }
        if (ring_w - ring_r > RING / 2) ring_r = ring_w - 4096;
        if (mute) memset(buf, 0, len);
    }
    if (!sec_start) sec_start = t;
    if (t - sec_start >= 1000000) {
        if (stats) {
            fprintf(stats, "%ld cb=%llu under=%llu silent_frames=%llu maxgap_us=%llu\n", (long)time(NULL),
                    (unsigned long long)ncb, (unsigned long long)nunder,
                    (unsigned long long)nsilent, (unsigned long long)maxgap);
            fflush(stats);
        }
        if (pcm) fflush(pcm);
        sec_start = t; ncb = nunder = nsilent = maxgap = 0;
    }
}

// ---- the fake recording device (SDLPROBE_LOOPBACK) ----
static int fake_mic_default(void) { return getenv("SDLPROBE_LOOPBACK") ? 0 : FAKE_MIC_REAL; }
static OSStatus fake_mic_start(int n) {
    (void)n;
    mute = getenv("SDLPROBE_MUTE") != NULL;
    ring_r = ring_w;
    return noErr;
}
static bool fake_mic_sound(int n, float *sound, int frames) {
    (void)n;
    for (int i = 0; i < 2 * frames; i += 2) {
        int some = ring_r < ring_w;
        sound[i] = some ? ring[2 * (ring_r % RING)] / 32768.0f : 0;
        sound[i + 1] = some ? ring[2 * (ring_r % RING) + 1] / 32768.0f : 0;
        ring_r += some;
    }
    return true;
}

static uint32_t my_open(const char *dev, int rec, const Spec *want, Spec *have, int allow) {
    if (!tb.denom) mach_timebase_info(&tb);
    if (rec || !want || !want->callback) return SDL_OpenAudioDevice(dev, rec, want, have, allow);
    const char *p = getenv("SDLPROBE_PCM"), *st = getenv("SDLPROBE_STATS");
    if (p && !pcm) pcm = fopen(p, "ab");
    if (st && !stats) stats = fopen(st, "a");
    Spec w = *want;
    play_cb = want->callback;
    w.callback = play;
    uint32_t id = SDL_OpenAudioDevice(dev, rec, &w, have, allow);
    if (id && have) fake_mic_rate = have->freq;   // the loopback records at the rate that it plays
    if (stats && have) {
        fprintf(stats, "open freq=%d fmt=0x%x ch=%u samples=%u\n", have->freq, have->format,
                have->channels, have->samples);
        fflush(stats);
    }
    return id;
}

__attribute__((used, section("__DATA,__interpose")))
static const struct { const void *with, *what; } interpose[] = {
    { (const void *)my_open, (const void *)SDL_OpenAudioDevice },
};
