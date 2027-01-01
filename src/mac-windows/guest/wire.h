// The stream between the window in the VM and the helper on the Mac; the same
// list as in mac/Wire.swift, which describes each payload.
#pragma once
#include <stdint.h>

enum to_guest { G_HELLO = 1, G_FRAME, G_CLIPBOARD, G_PONG };
enum from_guest { M_SIZE = 1, M_ACK, M_TOUCH, M_SCROLL, M_KEY, M_CLIPBOARD, M_PING, M_ACTION };
enum { MOD_SHIFT = 1, MOD_CTRL = 2, MOD_ALT = 4, MOD_CMD = 8 };

#define LONGEST_MESSAGE (64u << 20)

struct wire_head { uint32_t type, length; };
struct hello { uint32_t width, height; float scale; } __attribute__((packed));
struct size_msg { uint32_t width, height; } __attribute__((packed));
struct touch_msg { float x, y; uint8_t phase, fingers; } __attribute__((packed));
struct scroll_msg { float x, y, dx, dy; uint8_t kind; } __attribute__((packed));
struct key_msg { uint32_t usage; uint8_t mods, down; } __attribute__((packed));
