// The window's connection (guest/link.c) and keys (guest/keys.c), without a window
// and without a Mac. The program is its own Mac: "client-test mac PART" plays one.
#include <poll.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
#include "keys.h"
#include "link.h"

static int failed, hellos;
static char note[256];

static void expect(const char *what, bool right) {
    printf("%s %s\n", right ? "ok  " : "FAIL", what);
    failed |= !right;
}

static int mac(const char *part) {
    struct { struct wire_head head; struct hello hello; } __attribute__((packed)) first = { { G_HELLO, sizeof(struct hello) }, { 1206, 2622, 3 } };
    if (!strcmp(part, "text")) { // the greeting of a login
        for (;;) if (puts("Welcome to this Mac") < 0) return 1;
    }
    fputs("Warning: something of ssh\nmac-windows: Starting Demo…\n", stderr);
    for (size_t i = 0; i < sizeof first; i++) { // in the smallest pieces
        fputc(((char *)&first)[i], stdout);
        fflush(stdout);
    }
    if (!strcmp(part, "stuck")) for (;;) pause();
    return 255;
}

static void take(uint32_t type, const uint8_t *body, size_t length) {
    struct hello hello;
    if (type != G_HELLO || length != sizeof hello) return;
    memcpy(&hello, body, length);
    hellos += hello.width == 1206 && hello.height == 2622;
}

// Listens until the stream ends, or for that time. True at the end.
static bool listen_for(int ms) {
    for (; ms > 0; ms -= 10) {
        struct pollfd fds[] = { { link_in, POLLIN, 0 }, { link_notes, POLLIN, 0 } };
        poll(fds, 2, 10);
        const char *line = fds[1].revents ? link_note() : NULL;
        if (line) snprintf(note, sizeof note, "%s", line);
        if (fds[0].revents && !link_read(take)) return true;
    }
    return false;
}

static bool types(uint32_t character, int count, uint8_t usage, uint8_t mods) {
    struct stroke s[2] = { 0 };
    return keys_for(xkb_utf32_to_keysym(character), s) == count && (!count || (s[count - 1].usage == usage && s[count - 1].mods == mods));
}

int main(int argc, char **argv) {
    if (argc == 3) return mac(argv[2]);

    link_open((char *[]){ argv[0], "mac", "lost", NULL });
    expect("the stream ends with the command", listen_for(5000));
    expect("a lost connection is exit status 255", link_close() == 255);
    expect("a message that came in pieces is whole", hellos == 1);
    expect("the window gets our notes and nothing else of ssh", !strcmp(note, "Starting Demo…"));

    link_open((char *[]){ argv[0], "mac", "stuck", NULL });
    expect("a Mac that says nothing more keeps the connection", !listen_for(500) && hellos == 2);
    static char much[1 << 18]; // more than a pipe holds
    time_t before = time(NULL);
    link_send(M_CLIPBOARD, much, sizeof much);
    expect("one that takes nothing more loses it, and the window goes on", time(NULL) - before < 4 && listen_for(1000) && link_close() == 255);

    link_open((char *[]){ argv[0], "mac", "text", NULL });
    expect("something that isn't our stream ends", listen_for(1000));
    link_drop();
    link_close();

    expect("a is the key a", types('a', 1, 0x04, 0));
    expect("Z is shift and the key z, on any layout of the VM", types('Z', 1, 0x1D, MOD_SHIFT));
    expect("ö is option u and then o", types(0xF6, 2, 0x12, 0));
    expect("€ is option, shift and 2", types(0x20AC, 1, 0x1F, MOD_ALT | MOD_SHIFT));
    expect("¿ is option, shift and the key /", types(0xBF, 1, 0x38, MOD_ALT | MOD_SHIFT));
    expect("an emoji has no keys", types(0x1F600, 0, 0, 0));
    return failed;
}
