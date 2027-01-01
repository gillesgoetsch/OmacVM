// The Mac and the simulator read key positions of a US keyboard. The VM may have
// any layout (Neo, German, ...), so the client looks at what a key types here and
// presses what types the same there.
#include "keys.h"
#include "wire.h"

static const struct { xkb_keysym_t sym; uint8_t usage; } named[] = {
    { XKB_KEY_Return, 0x28 }, { XKB_KEY_KP_Enter, 0x28 }, { XKB_KEY_Escape, 0x29 }, { XKB_KEY_BackSpace, 0x2A },
    { XKB_KEY_Tab, 0x2B }, { XKB_KEY_ISO_Left_Tab, 0x2B }, { XKB_KEY_Delete, 0x4C }, { XKB_KEY_KP_Delete, 0x4C },
    { XKB_KEY_Home, 0x4A }, { XKB_KEY_KP_Home, 0x4A }, { XKB_KEY_End, 0x4D }, { XKB_KEY_KP_End, 0x4D },
    { XKB_KEY_Page_Up, 0x4B }, { XKB_KEY_KP_Page_Up, 0x4B }, { XKB_KEY_Page_Down, 0x4E }, { XKB_KEY_KP_Page_Down, 0x4E },
    { XKB_KEY_Right, 0x4F }, { XKB_KEY_KP_Right, 0x4F }, { XKB_KEY_Left, 0x50 }, { XKB_KEY_KP_Left, 0x50 },
    { XKB_KEY_Down, 0x51 }, { XKB_KEY_KP_Down, 0x51 }, { XKB_KEY_Up, 0x52 }, { XKB_KEY_KP_Up, 0x52 },
};

// The characters of the keys 0x2D to 0x38, and of the digits, plain and with shift.
static const char plain[] = "-=[]\\#;'`,./";
static const char shifted[] = "_+{}|~:\"~<>?";
static const char digits[] = "1234567890";
static const char symbols[] = "!@#$%^&*()";

static int ascii(uint32_t c, struct stroke *out) {
    if (c >= 'a' && c <= 'z') { *out = (struct stroke){ (uint8_t)(0x04 + c - 'a'), 0 }; return 1; }
    if (c >= 'A' && c <= 'Z') { *out = (struct stroke){ (uint8_t)(0x04 + c - 'A'), MOD_SHIFT }; return 1; }
    if (c == ' ' || c == 0xA0) { *out = (struct stroke){ 0x2C, 0 }; return 1; }
    for (int i = 0; i < 10; i++) {
        if (c == (uint32_t)digits[i]) { *out = (struct stroke){ (uint8_t)(0x1E + i), 0 }; return 1; }
        if (c == (uint32_t)symbols[i]) { *out = (struct stroke){ (uint8_t)(0x1E + i), MOD_SHIFT }; return 1; }
    }
    for (int i = 0; plain[i]; i++) {
        if (i == 5) continue; // 0x32 is a key of other keyboards
        if (c == (uint32_t)plain[i]) { *out = (struct stroke){ (uint8_t)(0x2D + i), 0 }; return 1; }
        if (c == (uint32_t)shifted[i]) { *out = (struct stroke){ (uint8_t)(0x2D + i), MOD_SHIFT }; return 1; }
    }
    return 0;
}

// Letters with an accent, as the dead key with option and then the letter.
static const struct { uint8_t dead; const char *letters; uint16_t accented[12]; } accents[] = {
    { 'u', "aeiouyAEIOU", { 0xE4, 0xEB, 0xEF, 0xF6, 0xFC, 0xFF, 0xC4, 0xCB, 0xCF, 0xD6, 0xDC } },
    { 'e', "aeiouAEIOU", { 0xE1, 0xE9, 0xED, 0xF3, 0xFA, 0xC1, 0xC9, 0xCD, 0xD3, 0xDA } },
    { '`', "aeiouAEIOU", { 0xE0, 0xE8, 0xEC, 0xF2, 0xF9, 0xC0, 0xC8, 0xCC, 0xD2, 0xD9 } },
    { 'i', "aeiouAEIOU", { 0xE2, 0xEA, 0xEE, 0xF4, 0xFB, 0xC2, 0xCA, 0xCE, 0xD4, 0xDB } },
    { 'n', "anoANO", { 0xE3, 0xF1, 0xF5, 0xC3, 0xD1, 0xD5 } },
};

// Characters that option types with one key.
static const struct { uint16_t c; char key; uint8_t shift; } options[] = {
    { 0xDF, 's', 0 }, { 0xE7, 'c', 0 }, { 0xC7, 'c', 1 }, { 0xE5, 'a', 0 }, { 0xC5, 'a', 1 }, { 0xE6, '\'', 0 }, { 0xC6, '\'', 1 },
    { 0xF8, 'o', 0 }, { 0xD8, 'o', 1 }, { 0x20AC, '2', 1 }, { 0xA3, '3', 0 }, { 0xA5, 'y', 0 }, { 0xA7, '6', 0 }, { 0xB0, '8', 1 },
    { 0xB5, 'm', 0 }, { 0x2013, '-', 0 }, { 0x2014, '-', 1 }, { 0x2026, ';', 0 }, { 0x2022, '8', 0 }, { 0xAB, '\\', 0 }, { 0xBB, '\\', 1 },
    { 0x201E, 'w', 1 }, { 0x201C, '[', 0 }, { 0x201D, '[', 1 }, { 0x2018, ']', 0 }, { 0x2019, ']', 1 }, { 0xA9, 'g', 0 }, { 0xAE, 'r', 0 },
    { 0x153, 'q', 0 }, { 0x152, 'q', 1 }, { 0xA1, '1', 0 }, { 0xBF, '/', 1 },
};

int keys_for(xkb_keysym_t sym, struct stroke out[2]) {
    for (unsigned i = 0; i < sizeof named / sizeof *named; i++)
        if (named[i].sym == sym) { out[0] = (struct stroke){ named[i].usage, sym == XKB_KEY_ISO_Left_Tab ? MOD_SHIFT : 0 }; return 1; }
    if (sym >= XKB_KEY_F1 && sym <= XKB_KEY_F12) { out[0] = (struct stroke){ (uint8_t)(0x3A + sym - XKB_KEY_F1), 0 }; return 1; }

    uint32_t c = xkb_keysym_to_utf32(sym);
    if (!c) return 0;
    if (ascii(c, &out[0])) return 1;
    for (unsigned i = 0; i < sizeof options / sizeof *options; i++)
        if (options[i].c == c) {
            ascii((uint32_t)options[i].key, &out[0]);
            out[0].mods = (uint8_t)(MOD_ALT | (options[i].shift ? MOD_SHIFT : 0));
            return 1;
        }
    for (unsigned i = 0; i < sizeof accents / sizeof *accents; i++)
        for (int j = 0; accents[i].letters[j]; j++)
            if (accents[i].accented[j] == c) {
                ascii(accents[i].dead, &out[0]);
                out[0].mods = MOD_ALT;
                ascii((uint32_t)accents[i].letters[j], &out[1]);
                return 2;
            }
    return 0;
}