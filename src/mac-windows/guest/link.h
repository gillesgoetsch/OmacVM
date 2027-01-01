// The connection to the Mac helper: a command that has it on its stdin and stdout.
#pragma once
#include <stdbool.h>
#include <stddef.h>
#include "wire.h"

extern int link_in, link_notes; // to poll: the stream, and what the command says. -1: none

void link_open(char **command);
// Hands each whole message that came to `take`. False at the end of the stream.
bool link_read(void (*take)(uint32_t type, const uint8_t *body, size_t length));
// Passes on what the command wrote to stderr. Returns our helper's last line in it, or NULL.
const char *link_note(void);
void link_send(enum from_guest type, const void *body, size_t length);
// Stops the command, and link_read then sees the end of the stream.
void link_drop(void);
// Returns the command's exit status once it ended, and 255 when it had to be stopped.
int link_close(void);
