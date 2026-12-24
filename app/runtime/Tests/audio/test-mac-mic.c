/*
 * QEMU's recorder for the Mac's microphone: audio/omacvm-mac-mic.h from
 * qemu-mac-mic-logic.patch, against a made-up device (no microphone, no
 * permission dialog) and macOS's own AudioConverter. Built and run by
 * test-mac-mic.sh.
 */
#include <AudioToolbox/AudioToolbox.h>
#include <CoreAudio/CoreAudio.h>
#include <math.h>
#include <stdio.h>

enum { SYSTEM = kAudioObjectSystemObject, MIC_A = 10, MIC_B = 20, SPEAKER = 30 };

static AudioObjectID default_input;
static bool alive, two_streams;
static AudioStreamBasicDescription format;
static OSStatus start_error;
static int start_cycles, stops, destroys;
static AudioDeviceIOProc io;
static void *io_opaque;
static unsigned long fed;

/*
 * One IO cycle: a 200 Hz tone, each channel louder than the one before. Two
 * streams have one channel each.
 */
static void cycle(AudioObjectID device, UInt32 frames)
{
    static float sound[512 * 8];
    UInt32 channels = two_streams ? 2 : format.mChannelsPerFrame;
    UInt32 bytes = frames * format.mBytesPerFrame;
    struct {
        AudioBufferList first;
        AudioBuffer second;
    } list = {
        { two_streams ? 2 : 1, { { format.mChannelsPerFrame, bytes, sound } } },
        { 1, bytes, sound + frames }
    };
    AudioTimeStamp now = { 0 };

    for (UInt32 i = 0; i < frames; i++, fed++) {
        for (UInt32 c = 0; c < channels; c++) {
            sound[two_streams ? c * frames + i : i * channels + c] =
                (c + 1) * 0.1f *
                (float)sin(2 * M_PI * 200 * fed / format.mSampleRate);
        }
    }
    io(device, &now, &list.first, &now, &list.first, &now, io_opaque);
}

static OSStatus fake_get(AudioObjectID object,
                         const AudioObjectPropertyAddress *address,
                         UInt32 qualifier_size, const void *qualifier,
                         UInt32 *size, void *value)
{
    const AudioObjectID devices[] = { SPEAKER, MIC_A, MIC_B };

    (void)qualifier_size;
    (void)qualifier;
    switch (address->mSelector) {
    case kAudioHardwarePropertyDefaultInputDevice:
        *(AudioObjectID *)value = default_input;
        return noErr;
    case kAudioHardwarePropertyDevices:
        memcpy(value, devices, sizeof(devices));
        *size = sizeof(devices);
        return noErr;
    case kAudioObjectPropertyName:
        /* The display's speaker and its microphone have the same name. */
        *(CFStringRef *)value = CFStringCreateCopy(NULL,
            object == MIC_A ? CFSTR("Built-in") : CFSTR("Display"));
        return noErr;
    case kAudioDevicePropertyStreams:
        ((AudioObjectID *)value)[0] = object + 1;
        ((AudioObjectID *)value)[1] = object + 2;
        *size = object == SPEAKER ? 0 :
                (two_streams ? 2 : 1) * sizeof(AudioObjectID);
        return noErr;
    case kAudioDevicePropertyDeviceIsAlive:
        *(UInt32 *)value = alive;
        return noErr;
    case kAudioStreamPropertyVirtualFormat:
        memcpy(value, &format, sizeof(format));
        return noErr;
    }
    return kAudioHardwareUnknownPropertyError;
}

static OSStatus fake_create(AudioObjectID device, AudioDeviceIOProc proc,
                            void *opaque, AudioDeviceIOProcID *id)
{
    (void)device;
    io = proc;
    io_opaque = opaque;
    *id = proc;
    return noErr;
}

/* A device can deliver before its start returns. */
static OSStatus fake_start(AudioObjectID device, AudioDeviceIOProcID id)
{
    (void)id;
    for (int i = 0; !start_error && i < start_cycles; i++) {
        cycle(device, 512);
    }
    return start_error;
}

static OSStatus fake_stop(AudioObjectID device, AudioDeviceIOProcID id)
{
    (void)device;
    (void)id;
    stops++;
    return noErr;
}

static OSStatus fake_destroy(AudioObjectID device, AudioDeviceIOProcID id)
{
    (void)device;
    (void)id;
    destroys++;
    return noErr;
}

#define AudioObjectGetPropertyData fake_get
#define AudioDeviceCreateIOProcID fake_create
#define AudioDeviceStart fake_start
#define AudioDeviceStop fake_stop
#define AudioDeviceDestroyIOProcID fake_destroy
#include "omacvm-mac-mic.h"

static int failures;
static int16_t heard[2 * 48000];
static size_t heard_frames;

static void expect(bool ok, const char *what)
{
    printf("%s %s\n", ok ? "ok  " : "FAIL", what);
    failures += !ok;
}

static void sound(void *opaque, MacMic *mic, const void *buf, size_t len)
{
    (void)opaque;
    (void)mic;
    if (heard_frames * 4 + len <= sizeof(heard)) {
        memcpy(heard + heard_frames * 2, buf, len);
        heard_frames += len / 4;
    }
}

static MacMic *start(const char *name, double rate, UInt32 channels)
{
    /* What the guest's sound card records: 48 kHz, 16 bit, stereo. */
    const AudioStreamBasicDescription want = {
        48000, kAudioFormatLinearPCM,
        kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
        4, 1, 4, 2, 16, 0
    };
    const char *step;
    OSStatus err;

    format = (AudioStreamBasicDescription) {
        rate, kAudioFormatLinearPCM, kAudioFormatFlagsNativeFloatPacked,
        4 * channels, 1, 4 * channels, channels, 32, 0
    };
    fed = heard_frames = 0;
    stops = destroys = 0;
    return mac_mic_start(name, &want, sound, NULL, &step, &err);
}

/* The loudest sample of a channel, and the largest step between two. */
static int peak(int channel)
{
    int most = 0;

    for (size_t i = 0; i < heard_frames; i++) {
        most = abs(heard[2 * i + channel]) > most ?
               abs(heard[2 * i + channel]) : most;
    }
    return most;
}

static int largest_step(int channel)
{
    int most = 0;

    for (size_t i = 1; i < heard_frames; i++) {
        int step = abs(heard[2 * i + channel] - heard[2 * i - 2 + channel]);

        most = step > most ? step : most;
    }
    return most;
}

/* One lost frame doubles a step of the tone. */
static bool unbroken(void)
{
    return largest_step(0) < 1.5 * 3277 * 2 * M_PI * 200 / 48000;
}

static bool near(int value, double wanted)
{
    return fabs(value - wanted) < wanted * 0.03;
}

int main(void)
{
    MacMic *mic;

    default_input = MIC_A;
    alive = true;

    start_cycles = 3;
    mic = start(NULL, 48000, 1);
    expect(mic && mic->device == MIC_A && mic->follows_default,
           "no name: the Mac's default input");
    expect(heard_frames == 3 * 512, "sound before the start returns is kept");
    for (int i = 0; i < 20; i++) {
        cycle(MIC_A, 512);
    }
    expect(heard_frames == fed, "one channel at 48 kHz: every frame arrives");
    expect(near(peak(0), 3277) && near(peak(1), 3277),
           "one channel is heard left and right");
    expect(unbroken(), "no break in the sound");

    expect(!mac_mic_stale(mic), "nothing changed: the recording stays");
    default_input = MIC_B;
    expect(mac_mic_stale(mic), "another default input: start again");
    default_input = MIC_A;
    format.mSampleRate = 24000;
    expect(mac_mic_stale(mic), "another format: start again");
    format.mSampleRate = 48000;
    alive = false;
    expect(mac_mic_stale(mic), "the device is gone: start again");
    alive = true;
    mac_mic_stop(mic);
    expect(stops == 1 && destroys == 1, "a stop ends the device's IO");

    start_cycles = 0;
    mic = start(NULL, 24000, 1);
    for (int i = 0; i < 40; i++) {
        cycle(MIC_A, 480);
    }
    expect(heard_frames <= 2 * fed && heard_frames + 480 > 2 * fed,
           "24 kHz (AirPods): all of it but the last 10 ms");
    expect(near(peak(0), 3277) && unbroken(),
           "24 kHz: no break in the sound");
    mac_mic_stop(mic);

    mic = start("Display", 48000, 4);
    expect(mic && mic->device == MIC_B && !mic->follows_default,
           "a name: the microphone of that name, not the speaker");
    for (int i = 0; i < 20; i++) {
        cycle(MIC_B, 512);
    }
    expect(near(peak(0), 3277) && near(peak(1), 6554),
           "four channels: the first two are left and right");
    default_input = MIC_A;
    expect(!mac_mic_stale(mic), "a named one does not follow the default");
    mac_mic_stop(mic);

    two_streams = true;
    mic = start(NULL, 44100, 1);
    for (int i = 0; i < 20; i++) {
        cycle(MIC_A, 512);
    }
    expect(near(peak(0), 3277) && near(peak(1), 6554) && unbroken(),
           "two streams of one channel: left and right");
    expect(!mac_mic_stale(mic), "two streams: the recording stays");
    two_streams = false;
    expect(mac_mic_stale(mic), "the second stream is gone: start again");
    cycle(MIC_A, 512);
    mac_mic_stop(mic);

    mic = start("Gone", 48000, 1);
    expect(mic && mic->device == MIC_A && mic->follows_default,
           "a name that is gone: the Mac's default input");
    mac_mic_stop(mic);

    start_error = kAudioHardwareNotRunningError;
    expect(!start(NULL, 48000, 1) && destroys == 1, "a start that fails");
    default_input = kAudioObjectUnknown;
    expect(!start(NULL, 48000, 1) && destroys == 0, "a Mac without a microphone");

    printf("%d failed\n", failures);
    return failures != 0;
}
