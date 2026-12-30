// Offline test of macOS's natural scrolling switched while a VM is connected
// (test.sh). The helper reads the setting from a throwaway domain (test.sh
// names it per run and deletes it), never macOS's own; another process writes
// it, as System Settings does. What the guest gets is read back from a socket
// pair. No permissions, no device, nothing posted.
#include <CoreFoundation/CoreFoundation.h>
#ifndef SCROLL_DIRECTION_DOMAIN
#define SCROLL_DIRECTION_DOMAIN "org.omacvm.test.scroll-direction"
#endif
#define kCFPreferencesAnyApplication CFSTR(SCROLL_DIRECTION_DOMAIN)
#define main helper_main
#include "omacvm-gestures.c"
#undef main
#include <fcntl.h>

static int fail, peer;

static void check(int ok, const char *what) {
  printf("%s %s\n", ok ? "ok  " : "FAIL", what);
  fflush(stdout);
  if (!ok) fail = 1;
}

// The "O" lines the guest got since the last time: how many, and the last one's direction.
static int lines, natural;
static void hear(void) {
  char buf[4096];
  ssize_t n = read(peer, buf, sizeof buf - 1);
  buf[n > 0 ? n : 0] = 0;
  lines = 0; natural = -1;
  for (char *l = strtok(buf, "\n"); l; l = strtok(NULL, "\n"))
    if (sscanf(l, "O %d", &natural) == 1) lines++;
}
// One capture check (the helper's timer), then what the guest got.
static void look(void) { updateCapture(NULL, NULL); hear(); }

static void set(const char *value) {
  char cmd[256];
  snprintf(cmd, sizeof cmd, "/usr/bin/defaults write " SCROLL_DIRECTION_DOMAIN " com.apple.swipescrolldirection -bool %s", value);
  if (system(cmd) != 0) check(0, "defaults write");
}

static int allPerms(void) { return PERM_AX | PERM_IM | PERM_POST; }   // not this Mac's own answers

int main(void) {
  permFn = allPerms;
  int sv[2];
  if (socketpair(AF_UNIX, SOCK_STREAM, 0, sv) != 0) { perror("socketpair"); return 1; }
  peer = sv[1]; fcntl(peer, F_SETFL, O_NONBLOCK);
  for (int i = 0; i < MAX_CLIENTS; i++) clients[i].fd = -1;
  clients[0].fd = sv[0]; clients[0].net = NET_APP; clients[0].gestures = clients[0].glide = 1;
  strcpy(clients[0].ip, "127.0.0.1");

  set("true"); look();   // else this Mac's own setting shows through the empty domain
  check(lines == 0, "natural scrolling as at the connect: nothing sent");
  set("false"); look();
  check(lines == 1 && natural == 0, "natural scrolling off while connected: the guest hears it");
  look();
  check(lines == 0, "... once");
  set("true"); look();
  check(lines == 1 && natural == 1, "on again: the guest hears it");

  // Switched while no VM is connected: the next one hears it with its connection.
  clients[0].fd = -1;
  set("false"); look();
  check(lines == 0, "off with no VM connected: nobody to tell");
  addClient(sv[0], NET_APP, "127.0.0.1", 1, 1, "Omarchy");
  hear();
  check(lines == 1 && natural == 0, "... a VM that connects then: told with its connection");
  look();
  check(lines == 0, "... and not again by the next look");
  return fail;
}
