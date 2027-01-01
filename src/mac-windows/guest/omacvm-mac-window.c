// omacvm-mac-window: a simulator of a Mac as a window of this desktop (feature
// mac-windows). omacvm-mac starts it.
//
//   omacvm-mac-window TITLE WIDTHxHEIGHT COMMAND...
//
//   WIDTHxHEIGHT   the most that the window may take of the screen
//   COMMAND...     connects its stdin and stdout to the helper on the Mac. Exit status
//                  1 is an end that a note explains, and 255 or 2 a lost connection,
//                  after which the window tries again.
//
// The picture is decoded and drawn on the CPU, which takes a few ms, so that it
// works with every graphics setting of the VM. The window opens at once and says what
// happens until the first picture.
#define _GNU_SOURCE
#include <errno.h>
#include <libavcodec/avcodec.h>
#include <libswscale/swscale.h>
#include <linux/input-event-codes.h>
#include <math.h>
#include <pango/pangocairo.h>
#include <poll.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <time.h>
#include <unistd.h>
#include <wayland-client.h>
#include <xkbcommon/xkbcommon-compose.h>
#include "cursor-shape-v1-client-protocol.h"
#include "fractional-scale-v1-client-protocol.h"
#include "keys.h"
#include "link.h"
#include "viewporter-client-protocol.h"
#include "xdg-shell-client-protocol.h"

#define WHEEL_STEP 0.1f // of the picture, for one notch
#define SETTLE_MS 120 // a new size has to last this long before the Mac hears of it
#define SILENCE_MS 4000 // the Mac answers a ping every second
#define RETRY_MS 2000

static struct wl_display *display;
static struct wl_compositor *compositor;
static struct wl_shm *shm;
static struct wl_seat *seat;
static struct xdg_wm_base *shell;
static struct wp_viewporter *viewporter;
static struct wp_fractional_scale_manager_v1 *scales;
static struct wp_cursor_shape_manager_v1 *cursors;
static struct wl_surface *surface;
static struct xdg_toplevel *toplevel;
static struct wp_viewport *viewport;

static int width, height, most_width, most_height; // logical
static uint32_t scale120 = 120;
static bool configured, mapped;
static volatile bool closing;
static bool stale = true; // the whole window has to be drawn
static int64_t resized_at;

// An iPhone's, until the Mac tells, so that the window opens in about the right shape.
static struct hello source = { 1206, 2622, 3 };
static bool connected;
static AVFrame *shown;
static uint32_t shown_sequence;
static bool fresh; // `shown` is not drawn yet

// Anything but LIVE has a message over the last picture.
static enum { OPENING, LIVE, LOST, ENDED } phase;
static char message[512] = "Connecting to the Mac…";
static int64_t heard_at, retry_at;
static struct size_msg told;

static int64_t clock_ms(void) {
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return t.tv_sec * 1000 + t.tv_nsec / 1000000;
}

static void die(const char *what) {
    fprintf(stderr, "omacvm-mac-window: %s\n", what);
    exit(1);
}

static void say(const char *what) {
    snprintf(message, sizeof message, "%s", what);
    stale = true;
}

// ---------------------------------------------------------------- drawing

static struct buffer { struct wl_buffer *wl; uint8_t *pixels; int width, height; bool busy; } buffers[3];

static void buffer_released(void *data, struct wl_buffer *b) { (void)b; ((struct buffer *)data)->busy = false; }
static const struct wl_buffer_listener buffer_listener = { buffer_released };

static struct buffer *free_buffer(int w, int h) {
    struct buffer *b = buffers;
    while (b->busy) if (++b == buffers + 3) return NULL;
    if (b->width == w && b->height == h) return b;
    if (b->wl) {
        wl_buffer_destroy(b->wl);
        munmap(b->pixels, (size_t)b->width * (size_t)b->height * 4);
    }
    int size = w * h * 4, fd = memfd_create("omacvm-mac-window", MFD_CLOEXEC);
    if (fd < 0 || ftruncate(fd, size)) die("no memory for a picture");
    *b = (struct buffer){ .pixels = mmap(NULL, (size_t)size, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0), .width = w, .height = h };
    if (b->pixels == MAP_FAILED) die("no memory for a picture");
    struct wl_shm_pool *pool = wl_shm_create_pool(shm, fd, size);
    b->wl = wl_shm_pool_create_buffer(pool, 0, w, h, w * 4, WL_SHM_FORMAT_XRGB8888);
    wl_buffer_add_listener(b->wl, &buffer_listener, b);
    wl_shm_pool_destroy(pool);
    close(fd);
    return b;
}

static int pixels(int logical) { return (int)((uint32_t)logical * scale120 + 60) / 120; }

// Where the picture goes: as large as fits, and never larger than the device's own
// pixels, as that would blur it. Even sides, as the video has.
static struct box { int x, y, width, height; } picture_box(void) {
    int w = pixels(width), h = pixels(height);
    double fit = fmin(1, fmin((double)w / source.width, (double)h / source.height));
    int pw = (int)(source.width * fit / 2 + 0.01) * 2, ph = (int)(source.height * fit / 2 + 0.01) * 2;
    return (struct box){ (w - pw) / 2, (h - ph) / 2, pw, ph };
}

static void draw_picture(struct buffer *b, struct box at) {
    static struct SwsContext *convert;
    convert = sws_getCachedContext(convert, shown->width, shown->height, shown->format, at.width, at.height, AV_PIX_FMT_BGRA, SWS_BILINEAR, NULL, NULL, NULL);
    if (!convert) die("can't convert the Mac's pictures");
    const int *bt709 = sws_getCoefficients(SWS_CS_ITU709);
    sws_setColorspaceDetails(convert, bt709, 0, bt709, 1, 0, 1 << 16, 1 << 16);
    uint8_t *to[4] = { b->pixels + (at.y * b->width + at.x) * 4 };
    int stride[4] = { b->width * 4 };
    sws_scale(convert, (const uint8_t *const *)shown->data, shown->linesize, 0, shown->height, to, stride);
}

static void draw_message(struct buffer *b, struct box at) {
    double s = scale120 / 120.0, room = fmin(at.width * 0.8, 420 * s);
    cairo_surface_t *canvas = cairo_image_surface_create_for_data(b->pixels, CAIRO_FORMAT_RGB24, b->width, b->height, b->width * 4);
    cairo_t *cairo = cairo_create(canvas);
    cairo_set_source_rgba(cairo, 0.07, 0.07, 0.07, shown ? 0.8 : 1);
    cairo_rectangle(cairo, at.x, at.y, at.width, at.height);
    cairo_fill(cairo);

    PangoLayout *text = pango_cairo_create_layout(cairo);
    PangoFontDescription *font = pango_font_description_from_string("sans");
    pango_font_description_set_absolute_size(font, 15 * s * PANGO_SCALE);
    pango_layout_set_font_description(text, font);
    pango_layout_set_width(text, (int)(room * PANGO_SCALE));
    pango_layout_set_alignment(text, PANGO_ALIGN_CENTER);
    pango_layout_set_wrap(text, PANGO_WRAP_WORD_CHAR);
    pango_layout_set_text(text, message, -1);
    int text_height;
    pango_layout_get_pixel_size(text, NULL, &text_height);
    cairo_set_source_rgb(cairo, 0.92, 0.92, 0.92);
    cairo_move_to(cairo, at.x + (at.width - room) / 2, at.y + (at.height - text_height) / 2);
    pango_cairo_show_layout(cairo, text);
    pango_font_description_free(font);
    g_object_unref(text);
    cairo_destroy(cairo);
    cairo_surface_destroy(canvas);
}

// The Mac may have a few frames on their way, and counts one as arrived once the
// compositor asks for the next: a window that nobody sees gets no more.
static void frame_done(void *data, struct wl_callback *callback, uint32_t t) {
    (void)t;
    uint32_t sequence = (uint32_t)(uintptr_t)data;
    link_send(M_ACK, &sequence, sizeof sequence);
    wl_callback_destroy(callback);
}
static const struct wl_callback_listener frame_listener = { frame_done };

// Hyprland keeps a floating window within its limits, so this is how to ask for a size.
static void limit_size(int w, int h) {
    xdg_toplevel_set_min_size(toplevel, w, h);
    xdg_toplevel_set_max_size(toplevel, w, h);
    wl_surface_commit(surface);
}

static void draw(void) {
    struct buffer *b = free_buffer(pixels(width), pixels(height));
    if (!b) return; // the compositor gives one back soon
    struct box at = picture_box();
    if (at.width < b->width || at.height < b->height) memset(b->pixels, 0, (size_t)b->width * (size_t)b->height * 4);
    if (shown) draw_picture(b, at);
    if (phase != LIVE) draw_message(b, at);

    if (viewport) wp_viewport_set_destination(viewport, width, height);
    wl_surface_attach(surface, b->wl, 0, 0);
    if (stale) wl_surface_damage_buffer(surface, 0, 0, INT32_MAX, INT32_MAX);
    else wl_surface_damage_buffer(surface, at.x, at.y, at.width, at.height);
    if (fresh) wl_callback_add_listener(wl_surface_frame(surface), &frame_listener, (void *)(uintptr_t)shown_sequence);
    wl_surface_commit(surface);
    b->busy = true;
    stale = fresh = false;
    if (!mapped) limit_size(0, 0); // it floats by now, and may be tiled and resized again
    mapped = true;
}

// Gives the window the device's shape: its size in points, or what fits on the screen.
static void fit_window(void) {
    double w = source.width / source.scale, h = source.height / source.scale;
    double fit = fmin(1, fmin(most_width / w, most_height / h));
    if (!mapped) width = (int)round(w * fit), height = (int)round(h * fit);
    limit_size((int)round(w * fit), (int)round(h * fit));
    if (mapped) limit_size(0, 0);
}

static void tell_size(void) {
    struct box at = picture_box();
    struct size_msg m = { (uint32_t)at.width, (uint32_t)at.height };
    if (!memcmp(&m, &told, sizeof m) || m.width < 64 || m.height < 64) return;
    told = m;
    link_send(M_SIZE, &m, sizeof m);
}

// ---------------------------------------------------------------- pointer

static struct wl_pointer *pointer;
static struct wp_cursor_shape_device_v1 *cursor;
static wl_fixed_t at_x, at_y; // the pointer in the window
static float px, py; // the same in the picture, 0 to 1
static bool inside, pressed, pinching, moved;
static struct { float dx, dy; int notches_x, notches_y; bool stop; } axis;
static uint8_t mods;

static void aim(void) {
    struct box at = picture_box();
    double s = scale120 / 120.0;
    double x = (wl_fixed_to_double(at_x) * s - at.x) / at.width, y = (wl_fixed_to_double(at_y) * s - at.y) / at.height;
    px = (float)fmin(fmax(x, 0), 1);
    py = (float)fmin(fmax(y, 0), 1);
    inside = px == (float)x && py == (float)y;
}

static void send_touch(uint8_t touch_phase) {
    aim();
    struct touch_msg m = { px, py, touch_phase, pinching ? 2 : 1 };
    link_send(M_TOUCH, &m, sizeof m);
}

static void pointer_enter(void *d, struct wl_pointer *p, uint32_t serial, struct wl_surface *s, wl_fixed_t x, wl_fixed_t y) {
    (void)d; (void)p; (void)s;
    at_x = x, at_y = y;
    if (cursor) wp_cursor_shape_device_v1_set_shape(cursor, serial, WP_CURSOR_SHAPE_DEVICE_V1_SHAPE_DEFAULT);
}
static void pointer_leave(void *d, struct wl_pointer *p, uint32_t serial, struct wl_surface *s) {
    (void)d; (void)p; (void)serial; (void)s;
    if (pressed) send_touch(2);
    pressed = false;
}
static void pointer_motion(void *d, struct wl_pointer *p, uint32_t t, wl_fixed_t x, wl_fixed_t y) {
    (void)d; (void)p; (void)t;
    at_x = x, at_y = y;
    moved = true;
}
static void pointer_button(void *d, struct wl_pointer *p, uint32_t serial, uint32_t t, uint32_t button, uint32_t state) {
    (void)d; (void)p; (void)serial; (void)t;
    bool down = state == WL_POINTER_BUTTON_STATE_PRESSED;
    aim();
    if (button != BTN_LEFT || down == pressed || (down && (!inside || phase != LIVE))) return;
    if (down) pinching = mods & MOD_ALT;
    pressed = down;
    send_touch(down ? 0 : 2);
}
static void pointer_axis(void *d, struct wl_pointer *p, uint32_t t, uint32_t which, wl_fixed_t v) {
    (void)d; (void)p; (void)t;
    *(which == WL_POINTER_AXIS_HORIZONTAL_SCROLL ? &axis.dx : &axis.dy) += (float)wl_fixed_to_double(v);
}
static void pointer_axis_source(void *d, struct wl_pointer *p, uint32_t s) { (void)d; (void)p; (void)s; }
static void pointer_axis_stop(void *d, struct wl_pointer *p, uint32_t t, uint32_t which) { (void)d; (void)p; (void)t; (void)which; axis.stop = true; }
static void pointer_axis_discrete(void *d, struct wl_pointer *p, uint32_t which, int32_t n) { (void)d; (void)p; (void)which; (void)n; }
static void pointer_axis_120(void *d, struct wl_pointer *p, uint32_t which, int32_t n) {
    (void)d; (void)p;
    *(which == WL_POINTER_AXIS_HORIZONTAL_SCROLL ? &axis.notches_x : &axis.notches_y) += n;
}
static void pointer_frame(void *d, struct wl_pointer *p) {
    (void)d; (void)p;
    if (moved && pressed) send_touch(1);
    moved = false;
    if (axis.dx == 0 && axis.dy == 0 && !axis.stop) return;
    aim();
    struct box at = picture_box();
    float s = (float)scale120 / 120;
    struct scroll_msg m = { px, py, -axis.dx * s / (float)at.width, -axis.dy * s / (float)at.height, axis.stop };
    if (axis.notches_x || axis.notches_y) { // a mouse wheel
        m = (struct scroll_msg){ px, py, -(float)axis.notches_x / 120 * WHEEL_STEP, -(float)axis.notches_y / 120 * WHEEL_STEP, 2 };
    }
    if (phase == LIVE && (inside || axis.stop)) link_send(M_SCROLL, &m, sizeof m);
    memset(&axis, 0, sizeof axis);
}
static const struct wl_pointer_listener pointer_listener = {
    .enter = pointer_enter, .leave = pointer_leave, .motion = pointer_motion, .button = pointer_button, .axis = pointer_axis,
    .frame = pointer_frame, .axis_source = pointer_axis_source, .axis_stop = pointer_axis_stop,
    .axis_discrete = pointer_axis_discrete, .axis_value120 = pointer_axis_120,
};

// ---------------------------------------------------------------- keyboard

static struct wl_keyboard *keyboard;
static struct xkb_context *xkb;
static struct xkb_state *state;
static struct xkb_keymap *us;
static struct xkb_compose_state *compose;
static struct { uint32_t code; uint8_t usage; } held[16];

static void send_key(struct stroke key, bool down) {
    struct key_msg m = { key.usage, key.mods, down };
    link_send(M_KEY, &m, sizeof m);
}

// Gives the simulator what this desktop copied last.
static void send_clipboard(void) {
    static char text[1 << 20];
    FILE *from = popen("timeout 1 wl-paste -nt text 2>/dev/null", "r");
    if (!from) return;
    size_t length = fread(text, 1, sizeof text, from);
    pclose(from);
    if (length && length < sizeof text) link_send(M_CLIPBOARD, text, length);
}

static void keyboard_keymap(void *d, struct wl_keyboard *k, uint32_t format, int32_t fd, uint32_t size) {
    (void)d; (void)k; (void)format;
    char *map = mmap(NULL, size, PROT_READ, MAP_PRIVATE, fd, 0);
    close(fd);
    if (map == MAP_FAILED) die("no keymap");
    struct xkb_keymap *keymap = xkb_keymap_new_from_string(xkb, map, XKB_KEYMAP_FORMAT_TEXT_V1, XKB_KEYMAP_COMPILE_NO_FLAGS);
    munmap(map, size);
    if (!keymap) die("the compositor's keymap is broken");
    xkb_state_unref(state);
    state = xkb_state_new(keymap);
    xkb_keymap_unref(keymap);
}
static void keyboard_enter(void *d, struct wl_keyboard *k, uint32_t serial, struct wl_surface *s, struct wl_array *keys) { (void)d; (void)k; (void)serial; (void)s; (void)keys; }
static void let_go(uint32_t code) { // 0 for all
    for (unsigned i = 0; i < sizeof held / sizeof *held; i++) {
        if (!held[i].code || (code && held[i].code != code)) continue;
        send_key((struct stroke){ held[i].usage, 0 }, false);
        held[i].code = 0;
    }
}
static void keyboard_leave(void *d, struct wl_keyboard *k, uint32_t serial, struct wl_surface *s) { (void)d; (void)k; (void)serial; (void)s; let_go(0); }

static void keyboard_key(void *d, struct wl_keyboard *k, uint32_t serial, uint32_t t, uint32_t key, uint32_t key_state) {
    (void)d; (void)k; (void)serial; (void)t;
    if (key_state != WL_KEYBOARD_KEY_STATE_PRESSED) { let_go(key + 8); return; }
    if (!state || phase != LIVE) return;
    xkb_keysym_t sym = xkb_state_key_get_one_sym(state, key + 8);
    bool apple = mods & (MOD_CTRL | MOD_CMD); // Linux says Ctrl where the Mac says Cmd
    // Ctrl+C has no C in a layout such as the Russian one, so the key counts as on a US keyboard.
    struct stroke strokes[2];
    const xkb_keysym_t *on_us;
    if (apple && !keys_for(sym, strokes) && xkb_keymap_key_get_syms_by_level(us, key + 8, 0, !!(mods & MOD_SHIFT), &on_us) == 1) sym = *on_us;
    // Shift and other modifiers are no part of it, and would repeat what came last.
    if (!apple && compose && xkb_compose_state_feed(compose, sym) == XKB_COMPOSE_FEED_ACCEPTED) {
        switch (xkb_compose_state_get_status(compose)) {
        case XKB_COMPOSE_COMPOSING: case XKB_COMPOSE_CANCELLED: return;
        case XKB_COMPOSE_COMPOSED: sym = xkb_compose_state_get_one_sym(compose); break;
        case XKB_COMPOSE_NOTHING: break;
        }
    }
    if (apple && (mods & MOD_SHIFT)) {
        static const struct { xkb_keysym_t key; const char *action; } shortcuts[] = {
            { XKB_KEY_h, "home" }, { XKB_KEY_l, "lock" }, { XKB_KEY_Left, "left" }, { XKB_KEY_Right, "right" },
        };
        for (unsigned i = 0; i < sizeof shortcuts / sizeof *shortcuts; i++)
            if (xkb_keysym_to_lower(sym) == shortcuts[i].key) { link_send(M_ACTION, shortcuts[i].action, strlen(shortcuts[i].action)); return; }
    }
    // What Omarchy's universal copy, cut and paste send.
    uint8_t with = (mods & MOD_ALT) | (apple ? MOD_CMD : 0);
    if (sym == XKB_KEY_Insert && (mods & MOD_CTRL)) sym = XKB_KEY_c, with = MOD_CMD;
    else if (sym == XKB_KEY_Insert && (mods & MOD_SHIFT)) sym = XKB_KEY_v, with = MOD_CMD;
    else if (sym == XKB_KEY_Delete && (mods & MOD_SHIFT)) sym = XKB_KEY_x, with = MOD_CMD;
    // What the simulator copied itself a moment ago is newer, and still on its way here.
    static int64_t copied_at;
    xkb_keysym_t letter = with == MOD_CMD ? xkb_keysym_to_lower(sym) : 0;
    if (letter == XKB_KEY_c || letter == XKB_KEY_x) copied_at = clock_ms();
    if (letter == XKB_KEY_v && clock_ms() - copied_at > 1000) send_clipboard();

    int n = keys_for(sym, strokes);
    if (!n) return;
    if (n == 2) send_key(strokes[0], true), send_key(strokes[0], false);
    struct stroke last = strokes[n - 1];
    // A key without a character of its own, such as an arrow, takes Shift as it is held. In
    // the others it is already, as another layout may need it for another character.
    last.mods |= with | (xkb_keysym_to_utf32(sym) > 0x20 && sym != XKB_KEY_Delete ? 0 : mods & MOD_SHIFT);
    send_key(last, true);
    for (unsigned i = 0; i < sizeof held / sizeof *held; i++)
        if (!held[i].code) { held[i].code = key + 8; held[i].usage = last.usage; break; }
}
static void keyboard_modifiers(void *d, struct wl_keyboard *k, uint32_t serial, uint32_t down, uint32_t latched, uint32_t locked, uint32_t group) {
    (void)d; (void)k; (void)serial;
    if (!state) return;
    xkb_state_update_mask(state, down, latched, locked, 0, 0, group);
    static const struct { const char *name; uint8_t bit; } names[] = {
        { XKB_MOD_NAME_SHIFT, MOD_SHIFT }, { XKB_MOD_NAME_CTRL, MOD_CTRL }, { XKB_MOD_NAME_ALT, MOD_ALT }, { XKB_MOD_NAME_LOGO, MOD_CMD },
    };
    mods = 0;
    for (int i = 0; i < 4; i++)
        if (xkb_state_mod_name_is_active(state, names[i].name, XKB_STATE_MODS_EFFECTIVE) > 0) mods |= names[i].bit;
}
static void keyboard_repeat(void *d, struct wl_keyboard *k, int32_t rate, int32_t delay) { (void)d; (void)k; (void)rate; (void)delay; } // the simulator repeats
static const struct wl_keyboard_listener keyboard_listener = { keyboard_keymap, keyboard_enter, keyboard_leave, keyboard_key, keyboard_modifiers, keyboard_repeat };

// ---------------------------------------------------------------- window

static void seat_can(void *d, struct wl_seat *s, uint32_t can) {
    (void)d;
    if ((can & WL_SEAT_CAPABILITY_POINTER) && !pointer) {
        pointer = wl_seat_get_pointer(s);
        wl_pointer_add_listener(pointer, &pointer_listener, NULL);
        if (cursors) cursor = wp_cursor_shape_manager_v1_get_pointer(cursors, pointer);
    }
    if ((can & WL_SEAT_CAPABILITY_KEYBOARD) && !keyboard) {
        keyboard = wl_seat_get_keyboard(s);
        wl_keyboard_add_listener(keyboard, &keyboard_listener, NULL);
    }
}
static void seat_name(void *d, struct wl_seat *s, const char *name) { (void)d; (void)s; (void)name; }
static const struct wl_seat_listener seat_listener = { seat_can, seat_name };

static void shell_ping(void *d, struct xdg_wm_base *b, uint32_t serial) { (void)d; xdg_wm_base_pong(b, serial); }
static const struct xdg_wm_base_listener shell_listener = { shell_ping };
static void surface_configure(void *d, struct xdg_surface *s, uint32_t serial) {
    (void)d;
    xdg_surface_ack_configure(s, serial);
    configured = stale = true;
}
static const struct xdg_surface_listener surface_listener = { surface_configure };
static void toplevel_configure(void *d, struct xdg_toplevel *t, int32_t w, int32_t h, struct wl_array *states) {
    (void)d; (void)t; (void)states;
    // Before it has the window, Hyprland tells the size of a tile.
    if (!mapped || w <= 0 || h <= 0 || (w == width && h == height)) return;
    width = w, height = h, resized_at = clock_ms();
}
static void toplevel_close(void *d, struct xdg_toplevel *t) { (void)d; (void)t; closing = true; }
static const struct xdg_toplevel_listener toplevel_listener = { .configure = toplevel_configure, .close = toplevel_close };
static void preferred_scale(void *d, struct wp_fractional_scale_v1 *f, uint32_t s) { (void)d; (void)f; scale120 = s; stale = true; }
static const struct wp_fractional_scale_v1_listener scale_listener = { preferred_scale };

static void global(void *d, struct wl_registry *r, uint32_t name, const char *interface, uint32_t version) {
    (void)d;
#define BIND(variable, type, most) if (!strcmp(interface, type##_interface.name)) variable = wl_registry_bind(r, name, &type##_interface, version < most ? version : most)
    BIND(compositor, wl_compositor, 4);
    BIND(shm, wl_shm, 1);
    BIND(seat, wl_seat, 8);
    BIND(shell, xdg_wm_base, 3);
    BIND(viewporter, wp_viewporter, 1);
    BIND(scales, wp_fractional_scale_manager_v1, 1);
    BIND(cursors, wp_cursor_shape_manager_v1, 1);
}
static void global_gone(void *d, struct wl_registry *r, uint32_t name) { (void)d; (void)r; (void)name; }
static const struct wl_registry_listener registry_listener = { global, global_gone };

static void open_window(const char *title) {
    display = wl_display_connect(NULL);
    if (!display) die("no Wayland desktop");
    wl_registry_add_listener(wl_display_get_registry(display), &registry_listener, NULL);
    wl_display_roundtrip(display);
    if (!compositor || !shm || !seat || !shell) die("the compositor lacks a protocol");
    xkb = xkb_context_new(XKB_CONTEXT_NO_FLAGS);
    us = xkb_keymap_new_from_names(xkb, &(struct xkb_rule_names){ .layout = "us" }, XKB_KEYMAP_COMPILE_NO_FLAGS);
    if (!us) die("there are no keyboard layouts here");
    const char *locale = getenv("LC_ALL") ?: getenv("LC_CTYPE") ?: getenv("LANG") ?: "C.UTF-8";
    struct xkb_compose_table *table = xkb_compose_table_new_from_locale(xkb, locale, XKB_COMPOSE_COMPILE_NO_FLAGS);
    if (table) compose = xkb_compose_state_new(table, XKB_COMPOSE_STATE_NO_FLAGS);
    xdg_wm_base_add_listener(shell, &shell_listener, NULL);
    wl_seat_add_listener(seat, &seat_listener, NULL);
    surface = wl_compositor_create_surface(compositor);
    if (viewporter && scales) {
        viewport = wp_viewporter_get_viewport(viewporter, surface);
        wp_fractional_scale_v1_add_listener(wp_fractional_scale_manager_v1_get_fractional_scale(scales, surface), &scale_listener, NULL);
    }
    struct xdg_surface *xs = xdg_wm_base_get_xdg_surface(shell, surface);
    xdg_surface_add_listener(xs, &surface_listener, NULL);
    toplevel = xdg_surface_get_toplevel(xs);
    xdg_toplevel_add_listener(toplevel, &toplevel_listener, NULL);
    xdg_toplevel_set_app_id(toplevel, "omacvm-simulator");
    xdg_toplevel_set_title(toplevel, title);
    fit_window(); // one of a fixed size floats
}

// ---------------------------------------------------------------- the Mac

static AVCodecContext *decoder;

static void decode(const uint8_t *body, size_t length) {
    AVPacket *packet = av_packet_alloc();
    AVFrame *frame = av_frame_alloc();
    memcpy(&shown_sequence, body, 4);
    if (!packet || !frame || av_new_packet(packet, (int)(length - 4)) < 0) die("out of memory");
    memcpy(packet->data, body + 4, length - 4);
    int status = avcodec_send_packet(decoder, packet);
    if (!status) status = avcodec_receive_frame(decoder, frame);
    av_packet_free(&packet);
    if (status) {
        // ssh loses nothing, so the next frames won't do either.
        fprintf(stderr, "omacvm-mac-window: could not decode a frame: %s\n", av_err2str(status));
        av_frame_free(&frame);
        link_drop();
        return;
    }
    av_frame_free(&shown);
    shown = frame;
    fresh = true;
    if (phase != LIVE) stale = true;
    phase = LIVE;
}

static void take(uint32_t type, const uint8_t *body, size_t length) {
    heard_at = clock_ms();
    if (type == G_HELLO && length == sizeof source) {
        struct hello was = source;
        memcpy(&source, body, sizeof source);
        if (source.width - 1 > 8191 || source.height - 1 > 8191 || !(source.scale >= 1)) die("the Mac has a broken screen");
        if (source.width != was.width || source.height != was.height) {
            av_frame_free(&shown);
            fresh = false;
            stale = true;
            fit_window();
        }
        connected = true;
        told = (struct size_msg){ 0 };
    } else if (type == G_FRAME && length > 4) decode(body, length);
    else if (type == G_CLIPBOARD) {
        FILE *to = popen("wl-copy", "w");
        if (!to) return;
        fwrite(body, 1, length, to);
        pclose(to);
    }
}

static void hear_notes(void) {
    const char *note = link_note();
    if (note) say(note);
}

// The stream ended.
static void lose(void) {
    connected = pressed = false;
    int status = link_close();
    hear_notes();
    bool gone = status == 255 || status == 2;
    phase = gone ? LOST : ENDED;
    retry_at = clock_ms() + RETRY_MS;
    if (gone) say("The Mac does not answer. Trying again…");
    else if (status != 1) say("The helper on the Mac stopped. This says more: journalctl -t omacvm-mac");
}

static void asked_to_end(int s) { (void)s; closing = true; }

int main(int argc, char **argv) {
    if (argc < 4 || sscanf(argv[2], "%dx%d", &most_width, &most_height) != 2) {
        fputs("usage: omacvm-mac-window TITLE WIDTHxHEIGHT COMMAND...\n", stderr);
        return 2;
    }
    signal(SIGPIPE, SIG_IGN);
    signal(SIGTERM, asked_to_end);
    av_log_set_level(AV_LOG_ERROR);
    const AVCodec *codec = avcodec_find_decoder(AV_CODEC_ID_HEVC);
    decoder = avcodec_alloc_context3(codec);
    decoder->flags |= AV_CODEC_FLAG_LOW_DELAY;
    decoder->thread_type = FF_THREAD_SLICE; // threads for whole frames would hold back a frame each
    decoder->thread_count = 0;
    if (!codec || avcodec_open2(decoder, codec, NULL)) die("there is no HEVC decoder here");
    open_window(argv[1]);
    link_open(argv + 3);

    int64_t looked_at = 0;
    while (!closing) {
        if (configured && (stale || fresh)) draw();
        bool settling = clock_ms() - resized_at < SETTLE_MS;
        if (connected && !settling) tell_size();
        while (wl_display_prepare_read(display)) wl_display_dispatch_pending(display);
        wl_display_flush(display);
        struct pollfd fds[] = { { wl_display_get_fd(display), POLLIN, 0 }, { link_in, POLLIN, 0 }, { link_notes, POLLIN, 0 } };
        if (poll(fds, 3, settling ? 20 : 1000) < 0 && errno != EINTR) break;
        if (fds[0].revents & POLLIN) wl_display_read_events(display);
        else wl_display_cancel_read(display);
        if (fds[0].revents & (POLLHUP | POLLERR) || wl_display_dispatch_pending(display) < 0) break;
        if (fds[2].revents) hear_notes();
        if (fds[1].revents && !link_read(take)) lose();

        int64_t t = clock_ms();
        if (t - looked_at < 1000) continue;
        looked_at = t;
        if (connected && t - heard_at > SILENCE_MS) link_drop();
        else if (connected) link_send(M_PING, NULL, 0);
        else if (phase == LOST && link_in < 0 && t > retry_at) link_open(argv + 3);
    }
    // The window is gone at once, and the Mac still hears that it was closed.
    xdg_toplevel_destroy(toplevel);
    wl_surface_destroy(surface);
    wl_display_flush(display);
    if (link_in >= 0) {
        link_send(M_ACTION, "close", 5);
        link_close();
    }
    return 0;
}
