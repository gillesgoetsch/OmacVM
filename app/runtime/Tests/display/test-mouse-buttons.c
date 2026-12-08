/*
 * The rules of ui/omacvm-mouse-buttons.h (omacvm-cocoa-mouse-buttons-logic.patch):
 * which guest button a Mac mouse's other buttons press, and that every
 * button the VM's windows press goes up when QEMU lets go of the pointer.
 * Run by test-mouse-buttons.sh.
 */
#include <limits.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdio.h>

/* QEMU's InputButton (qapi/ui.json), in its order; ui/cocoa.m has the real one. */
typedef enum InputButton {
    INPUT_BUTTON_LEFT,
    INPUT_BUTTON_MIDDLE,
    INPUT_BUTTON_RIGHT,
    INPUT_BUTTON_WHEEL_UP,
    INPUT_BUTTON_WHEEL_DOWN,
    INPUT_BUTTON_SIDE,
    INPUT_BUTTON_EXTRA,
    INPUT_BUTTON_WHEEL_LEFT,
    INPUT_BUTTON_WHEEL_RIGHT,
    INPUT_BUTTON_TOUCH,
    INPUT_BUTTON__MAX,
} InputButton;

#include "omacvm-mouse-buttons.h"

static int fails;

#define CHECK(c) do { if (!(c)) { printf("FAIL %s:%d: %s\n", __FILE__, __LINE__, #c); fails++; } } while (0)

#define N_RELEASED (sizeof(omacvm_mouse_buttons) / sizeof(omacvm_mouse_buttons[0]))

/* How often the let-go list has this button. */
static int released(int b)
{
    int n = 0;

    for (size_t i = 0; i < N_RELEASED; i++) {
        n += (int)omacvm_mouse_buttons[i] == b;
    }
    return n;
}

/* AppKit's buttonNumber of an other button: 2 the middle one, 3 Back, 4 Forward. */
static void numbers(void)
{
    CHECK(omacvm_other_button(2) == INPUT_BUTTON_MIDDLE);
    CHECK(omacvm_other_button(3) == INPUT_BUTTON_SIDE);
    CHECK(omacvm_other_button(4) == INPUT_BUTTON_EXTRA);
    /* Back and Forward are never the middle button, nor each other. */
    CHECK(omacvm_other_button(3) != INPUT_BUTTON_MIDDLE);
    CHECK(omacvm_other_button(4) != INPUT_BUTTON_MIDDLE);
    CHECK(omacvm_other_button(3) != omacvm_other_button(4));
}

/* A number QEMU has no button for presses nothing: not the middle button, no wheel, no touch. */
static void unknown(void)
{
    for (long n = -2; n <= 64; n++) {
        if (n < 2 || n > 4) {
            CHECK(omacvm_other_button(n) == -1);
        }
    }
    CHECK(omacvm_other_button(LONG_MIN) == -1);
    CHECK(omacvm_other_button(LONG_MAX) == -1);
    /* AppKit's NSInteger is a long: 3 plus 2^32 cut to an int would be Back. */
    if (sizeof(long) > 4) {
        CHECK(omacvm_other_button((long)((unsigned long)1 << 32) + 3) == -1);
    }
    for (long n = -2; n <= 64; n++) {
        int b = omacvm_other_button(n);
        CHECK(b != INPUT_BUTTON_LEFT && b != INPUT_BUTTON_RIGHT);
        CHECK(b != INPUT_BUTTON_WHEEL_UP && b != INPUT_BUTTON_WHEEL_DOWN);
        CHECK(b != INPUT_BUTTON_WHEEL_LEFT && b != INPUT_BUTTON_WHEEL_RIGHT);
        CHECK(b != INPUT_BUTTON_TOUCH);
        CHECK(b >= -1 && b < INPUT_BUTTON__MAX);
    }
}

/*
 * The let-go list is exactly the buttons the windows press: left and right
 * (mouseDown:, rightMouseDown:) and each one omacvm_other_button gives,
 * each once. A button pressed and not in it would stay down in the guest
 * when the focus goes; a wheel or touch in it is no button to let go.
 */
static void let_go(void)
{
    bool pressed[INPUT_BUTTON__MAX] = { false };

    pressed[INPUT_BUTTON_LEFT] = pressed[INPUT_BUTTON_RIGHT] = true;
    for (long n = -2; n <= 64; n++) {
        int b = omacvm_other_button(n);
        if (b >= 0) {
            pressed[b] = true;
        }
    }
    for (int b = 0; b < INPUT_BUTTON__MAX; b++) {
        if (pressed[b]) {
            CHECK(released(b) == 1);
        } else {
            CHECK(released(b) == 0);
        }
    }
    CHECK(released(INPUT_BUTTON_SIDE) == 1);
    CHECK(released(INPUT_BUTTON_EXTRA) == 1);
}

int main(void)
{
    numbers();
    unknown();
    let_go();
    if (fails) {
        printf("test-mouse-buttons: %d check(s) failed\n", fails);
        return 1;
    }
    printf("test-mouse-buttons: ok (buttonNumber 2, 3, 4: middle, Back, Forward; others none; all let go)\n");
    return 0;
}
