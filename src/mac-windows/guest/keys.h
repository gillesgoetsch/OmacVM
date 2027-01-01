// What to press on a US keyboard for a key of any layout.
#pragma once
#include <stdint.h>
#include <xkbcommon/xkbcommon.h>

struct stroke { uint8_t usage, mods; };

// Up to two strokes: a dead key first for a letter with an accent. Returns how
// many, or 0 when a US keyboard has no such character.
int keys_for(xkb_keysym_t sym, struct stroke out[2]);