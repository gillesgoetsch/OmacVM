// A made-up microphone for the test libraries in this folder: QEMU records from
// it (qemu-mac-mic.patch) as from the Mac's default input, without a microphone
// and without macOS's permission. Interposes the CoreAudio calls that QEMU
// makes; the Mac's real devices keep working.
//
// The file that includes it says what the microphones (0 to FAKE_MICS - 1) do:
//   fake_mic_default()  the default input: one of them, FAKE_MIC_NONE, or
//                       FAKE_MIC_REAL for the Mac's own
//   fake_mic_start(n)   blocks for as long as the start takes; an error fails it
//   fake_mic_sound(n, sound, frames)  fills the next FAKE_MIC_FRAMES frames,
//                       stereo; on a thread of the recording's own. False:
//                       this recording's IO stops, and nobody is told
// It may change fake_mic_rate, 48 kHz, before a recording starts.
#include <CoreAudio/CoreAudio.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <time.h>
#include <unistd.h>

enum { FAKE_MIC_REAL = -2, FAKE_MIC_NONE = -1, FAKE_MICS = 2,
       FAKE_MIC_FRAMES = 512,
       FAKE_MIC_DEVICE = 990001, FAKE_MIC_STREAM = 990011 };

static int fake_mic_rate = 48000;

static int fake_mic_default(void);
static OSStatus fake_mic_start(int n);
static bool fake_mic_sound(int n, float *sound, int frames);

/* An IOProc. A microphone can have two, while one recording follows another. */
struct fake_mic {
    int n;
    AudioDeviceIOProc io;
    void *opaque;
    pthread_t thread;
    atomic_bool running;
};
static atomic_int fake_mics_running;

static bool fake_mic_is(AudioObjectID device)
{
    return device >= FAKE_MIC_DEVICE && device < FAKE_MIC_DEVICE + FAKE_MICS;
}

static void *fake_mic_run(void *opaque)
{
    struct fake_mic *mic = opaque;
    float sound[FAKE_MIC_FRAMES * 2];
    AudioBufferList list = { 1, { { 2, sizeof(sound), sound } } };
    AudioTimeStamp time = { 0 };
    uint64_t next = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);

    while (mic->running) {
        uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);

        next += FAKE_MIC_FRAMES * NSEC_PER_SEC / fake_mic_rate;
        if (next > now) {
            usleep((useconds_t)((next - now) / 1000));
        }
        if (!fake_mic_sound(mic->n, sound, FAKE_MIC_FRAMES)) {
            break;
        }
        mic->io(FAKE_MIC_DEVICE + mic->n, &time, &list, &time, &list, &time,
                mic->opaque);
    }
    fake_mics_running--;
    return NULL;
}

static OSStatus fake_mic_get(AudioObjectID object,
                             const AudioObjectPropertyAddress *address,
                             UInt32 qualifier_size, const void *qualifier,
                             UInt32 *size, void *value)
{
    AudioObjectPropertySelector what = address->mSelector;

    if (object == kAudioObjectSystemObject &&
        what == kAudioHardwarePropertyDefaultInputDevice) {
        int n = fake_mic_default();

        if (n != FAKE_MIC_REAL) {
            *(AudioObjectID *)value = n == FAKE_MIC_NONE ?
                kAudioObjectUnknown : FAKE_MIC_DEVICE + (AudioObjectID)n;
            return noErr;
        }
    }
    if (fake_mic_is(object) && what == kAudioDevicePropertyDeviceIsAlive) {
        *(UInt32 *)value = fake_mic_default() != FAKE_MIC_NONE;
        return noErr;
    }
    if (fake_mic_is(object) && what == kAudioDevicePropertyDeviceIsRunning) {
        *(UInt32 *)value = fake_mics_running > 0;
        return noErr;
    }
    if (fake_mic_is(object) && what == kAudioDevicePropertyStreams) {
        *(AudioObjectID *)value = FAKE_MIC_STREAM;
        *size = sizeof(AudioObjectID);
        return noErr;
    }
    if (object == FAKE_MIC_STREAM &&
        what == kAudioStreamPropertyVirtualFormat) {
        *(AudioStreamBasicDescription *)value = (AudioStreamBasicDescription) {
            fake_mic_rate, kAudioFormatLinearPCM,
            kAudioFormatFlagsNativeFloatPacked,
            2 * sizeof(float), 1, 2 * sizeof(float), 2, 32, 0
        };
        return noErr;
    }
    return AudioObjectGetPropertyData(object, address, qualifier_size,
                                      qualifier, size, value);
}

static OSStatus fake_mic_create(AudioObjectID device, AudioDeviceIOProc io,
                                void *opaque, AudioDeviceIOProcID *id)
{
    struct fake_mic *mic;

    if (!fake_mic_is(device)) {
        return AudioDeviceCreateIOProcID(device, io, opaque, id);
    }
    mic = calloc(1, sizeof(*mic));
    mic->n = (int)(device - FAKE_MIC_DEVICE);
    mic->io = io;
    mic->opaque = opaque;
    *id = (AudioDeviceIOProcID)mic;
    return noErr;
}

static OSStatus fake_mic_device_start(AudioObjectID device,
                                      AudioDeviceIOProcID id)
{
    struct fake_mic *mic = (struct fake_mic *)id;
    OSStatus err;

    if (!fake_mic_is(device)) {
        return AudioDeviceStart(device, id);
    }
    err = fake_mic_start(mic->n);
    if (err) {
        return err;
    }
    mic->running = true;
    fake_mics_running++;
    pthread_create(&mic->thread, NULL, fake_mic_run, mic);
    return noErr;
}

static OSStatus fake_mic_device_stop(AudioObjectID device,
                                     AudioDeviceIOProcID id)
{
    struct fake_mic *mic = (struct fake_mic *)id;

    if (!fake_mic_is(device)) {
        return AudioDeviceStop(device, id);
    }
    if (atomic_exchange(&mic->running, false)) {
        pthread_join(mic->thread, NULL);
        fprintf(stderr, "fake mic: microphone %d stopped\n", mic->n + 1);
    }
    return noErr;
}

static OSStatus fake_mic_destroy(AudioObjectID device, AudioDeviceIOProcID id)
{
    struct fake_mic *mic = (struct fake_mic *)id;

    if (!fake_mic_is(device)) {
        return AudioDeviceDestroyIOProcID(device, id);
    }
    free(mic);
    return noErr;
}

__attribute__((used)) static const struct {
    const void *replacement, *original;
} fake_mic_interposers[] __attribute__((section("__DATA,__interpose"))) = {
    { (const void *)fake_mic_get, (const void *)AudioObjectGetPropertyData },
    { (const void *)fake_mic_create, (const void *)AudioDeviceCreateIOProcID },
    { (const void *)fake_mic_device_start, (const void *)AudioDeviceStart },
    { (const void *)fake_mic_device_stop, (const void *)AudioDeviceStop },
    { (const void *)fake_mic_destroy, (const void *)AudioDeviceDestroyIOProcID },
};
