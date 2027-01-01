#define _GNU_SOURCE
#include "link.h"
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/prctl.h>
#include <sys/wait.h>
#include <unistd.h>

#define PATIENCE_MS 2000

int link_in = -1, link_notes = -1;
static int out = -1;
static pid_t child;
static uint8_t *buffer;
static size_t have, room;

void link_open(char **command) {
    int to[2], from[2], notes[2];
    if (pipe2(to, O_CLOEXEC | O_NONBLOCK) || pipe2(from, O_CLOEXEC | O_NONBLOCK) || pipe2(notes, O_CLOEXEC | O_NONBLOCK) || (child = fork()) < 0) {
        perror("omacvm-mac-window");
        exit(1);
    }
    if (!child) {
        prctl(PR_SET_PDEATHSIG, SIGTERM);
        int mine[3] = { to[0], from[1], notes[1] };
        for (int i = 0; i < 3; i++) {
            fcntl(mine[i], F_SETFL, fcntl(mine[i], F_GETFL) & ~O_NONBLOCK);
            dup2(mine[i], i);
        }
        execvp(command[0], command);
        perror(command[0]);
        _exit(127);
    }
    close(to[0]);
    close(from[1]);
    close(notes[1]);
    fcntl(from[0], F_SETPIPE_SZ, 1 << 20);
    out = to[1];
    link_in = from[0];
    link_notes = notes[0];
    have = 0;
}

bool link_read(void (*take)(uint32_t type, const uint8_t *body, size_t length)) {
    if (room - have < 1 << 20 && !(buffer = realloc(buffer, room = have + (2 << 20)))) exit(1);
    ssize_t n = read(link_in, buffer + have, room - have);
    if (n <= 0) return n < 0 && (errno == EAGAIN || errno == EINTR);
    have += (size_t)n;
    size_t at = 0;
    for (struct wire_head head; have - at >= sizeof head; at += sizeof head + head.length) {
        memcpy(&head, buffer + at, sizeof head);
        if (head.length > LONGEST_MESSAGE) return false;
        if (have - at - sizeof head < head.length) break;
        take(head.type, buffer + at + sizeof head, head.length);
    }
    memmove(buffer, buffer + at, have -= at);
    return true;
}

const char *link_note(void) {
    static const char mark[] = "mac-windows: ";
    static char line[1024], last[1024];
    static size_t length;
    bool found = false;
    char c;
    ssize_t n;
    while ((n = read(link_notes, &c, 1)) > 0) {
        fputc(c, stderr);
        if (c != '\n') { if (length < sizeof line - 1) line[length++] = c; continue; }
        line[length] = 0;
        length = 0;
        if (strncmp(line, mark, sizeof mark - 1)) continue;
        strcpy(last, line + sizeof mark - 1);
        found = true;
    }
    if (!n) { close(link_notes); link_notes = -1; }
    return found ? last : NULL;
}

void link_drop(void) { kill(child, SIGKILL); }

void link_send(enum from_guest type, const void *body, size_t length) {
    struct wire_head head = { type, (uint32_t)length };
    size_t size = sizeof head + length;
    char *message = malloc(size);
    if (!message) exit(1);
    memcpy(message, &head, sizeof head);
    if (length) memcpy(message + sizeof head, body, length);
    for (size_t at = 0; at < size && out >= 0;) {
        ssize_t n = write(out, message + at, size - at);
        struct pollfd ready = { out, POLLOUT, 0 };
        if (n >= 0) at += (size_t)n;
        else if (errno != EINTR && (errno != EAGAIN || poll(&ready, 1, PATIENCE_MS) <= 0)) {
            link_drop();
            close(out);
            out = -1;
        }
    }
    free(message);
}

int link_close(void) {
    int status = 0;
    if (out >= 0) close(out);
    out = -1;
    for (int waited = 0; !waitpid(child, &status, WNOHANG); waited += 10) {
        if (waited == PATIENCE_MS) link_drop();
        usleep(10000);
    }
    close(link_in);
    link_in = -1;
    return WIFEXITED(status) ? WEXITSTATUS(status) : 255;
}
