/*
 * The guest's modifier keys follow each key event's flags (#412,
 * omacvm-cocoa-modifier-state-logic.patch). Runs the report's sequences, every
 * pair and side, events without key bits, clicks after a move whose flags lag
 * the keyboard (omacom/try-omarchy#421), and a seeded random run against a
 * model keyboard and mouse through ui/omacvm-modifiers.h; then QEMU's old
 * rules (flip a key on each flagsChanged), which must fail the report's
 * sequences, and #412's (a pointer event released too), which must fail the
 * clicks.
 */
#include <Carbon/Carbon.h>
#include <IOKit/hidsystem/IOLLEvent.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "omacvm-modifiers.h"

/*
 * flagsChanged, key down, key up, pointer/scroll, a mouse button (code 1 down,
 * 0 up), the VM taking (code 1) or losing (0) the keyboard.
 */
enum { FC, KD, KU, PTR, BTN, CAP };

typedef struct {
    int type, code;
    uint64_t flags;
} Ev;

/* The guest: 8 modifier keys (pair * 2 + side) and one other key. */
typedef struct {
    bool mod[8], key;
    char log[512];
    bool key_ok;        /* every key down saw the modifiers the event said */
} Guest;

static bool captured = true, left_cmd = true, old_rules, pointer_releases;
static int fails;

static void out(Guest *g, int k, bool down)
{
    static const char *names[] = { "LShift", "RShift", "LCtrl", "RCtrl", "LAlt", "RAlt", "LMeta", "RMeta" };
    size_t n = strlen(g->log);
    snprintf(g->log + n, sizeof(g->log) - n, "%s%s%c", n ? " " : "",
             k == -2 ? "click" : k < 0 ? "key" : names[k], down ? 'v' : '^');
}

static bool may(int p, int side)
{
    return p != OMACVM_MOD_COMMAND || (captured && (side || left_cmd));
}

/* QEMU's rules before #412: up when the flag is clear, flip on flagsChanged. */
static void old_step(Guest *g, const Ev *e)
{
    for (int p = 0; p < OMACVM_MOD_PAIRS; p++) {
        if (!(e->flags & omacvm_mod_bits[p].flag)) {
            for (int s = 0; s < 2; s++) {
                if (g->mod[p * 2 + s]) {
                    g->mod[p * 2 + s] = false;
                    out(g, p * 2 + s, false);
                }
            }
        }
    }
    if (e->type != FC) {
        return;
    }
    for (int p = 0; p < OMACVM_MOD_PAIRS; p++) {
        for (int s = 0; s < 2; s++) {
            int code = s ? omacvm_mod_bits[p].right_code : omacvm_mod_bits[p].left_code;
            if (e->code == code && (e->flags & omacvm_mod_bits[p].flag) && may(p, s)) {
                g->mod[p * 2 + s] = !g->mod[p * 2 + s];
                out(g, p * 2 + s, g->mod[p * 2 + s]);
            }
        }
    }
}

/*
 * omacvmSyncModifiers in ui/cocoa.m: key events only, releases first, then
 * presses. With pointer_releases, #412's rules: a pointer event released as a
 * key up does.
 */
static void new_step(Guest *g, const Ev *e)
{
    OmacVMModKeys now[OMACVM_MOD_PAIRS], next[OMACVM_MOD_PAIRS];
    OmacVMModEvent kind = e->type == KD || e->type == FC ? OMACVM_MOD_EV_KEY : OMACVM_MOD_EV_KEY_UP;

    if (e->type != KD && e->type != KU && e->type != FC && !pointer_releases) {
        return;
    }
    for (int p = 0; p < OMACVM_MOD_PAIRS; p++) {
        now[p] = (OmacVMModKeys){ g->mod[p * 2], g->mod[p * 2 + 1] };
        next[p] = omacvm_mod_next(p, now[p], kind, e->flags, e->type == FC ? e->code : -1,
                                  may(p, 0), may(p, 1));
    }
    for (int down = 0; down < 2; down++) {
        for (int p = 0; p < OMACVM_MOD_PAIRS; p++) {
            bool n[2] = { next[p].left, next[p].right }, o[2] = { now[p].left, now[p].right };
            for (int s = 0; s < 2; s++) {
                if (o[s] != n[s] && n[s] == down) {
                    g->mod[p * 2 + s] = n[s];
                    out(g, p * 2 + s, n[s]);
                }
            }
        }
    }
}

static void step(Guest *g, const Ev *e)
{
    if (e->type == CAP) {
        captured = e->code;
        return;
    }
    (old_rules ? old_step : new_step)(g, e);
    if (e->type == KD) {
        for (int p = 0; p < OMACVM_MOD_PAIRS; p++) {
            bool want = (e->flags & omacvm_mod_bits[p].flag) && (may(p, 0) || may(p, 1));
            if ((g->mod[p * 2] || g->mod[p * 2 + 1]) != want) {
                g->key_ok = false;
            }
        }
        g->key = true;
        out(g, -1, true);
    } else if (e->type == KU) {
        g->key = false;
    } else if (e->type == BTN) {
        out(g, -2, e->code);
    }
}

static const char *run(const Ev *evs, int n, Guest *g)
{
    memset(g, 0, sizeof(*g));
    g->key_ok = true;
    for (int i = 0; i < n; i++) {
        step(g, &evs[i]);
    }
    return g->log;
}

#define SH NX_SHIFTMASK
#define CT NX_CONTROLMASK
#define AL NX_ALTERNATEMASK
#define CM NX_COMMANDMASK
#define LS NX_DEVICELSHIFTKEYMASK
#define RS NX_DEVICERSHIFTKEYMASK
#define K2 kVK_ANSI_2
#define ALL (SH | CT | AL | CM | LS | RS | NX_DEVICELCTLKEYMASK | NX_DEVICERCTLKEYMASK | NX_DEVICELALTKEYMASK | \
             NX_DEVICERALTKEYMASK | NX_DEVICELCMDKEYMASK | NX_DEVICERCMDKEYMASK)

static void expect(const char *name, const Ev *evs, int n, const char *want)
{
    Guest g;
    const char *got = run(evs, n, &g);
    if (strcmp(got, want) != 0) {
        printf("FAIL %s\n  got:  %s\n  want: %s\n", name, got, want);
        fails++;
    } else if (!old_rules) {
        printf("ok   %s: %s\n", name, got);
    }
}
#define EXPECT(name, want, ...) do { const Ev e_[] = { __VA_ARGS__ }; \
    expect(name, e_, (int)(sizeof(e_) / sizeof(e_[0])), want); } while (0)

/* The report's two ways (#412): QEMU's old rules type 2 for Shift+2. */
static int report_cases(bool check_old)
{
    static const Ev twice[] = {
        { FC, kVK_Shift, SH | LS }, { FC, kVK_Shift, SH | LS },
        { KD, K2, SH | LS }, { KU, K2, SH | LS }, { FC, kVK_Shift, 0 },
    };
    static const Ev flagless[] = {
        { FC, kVK_Shift, SH | LS }, { PTR, 0, 0 },
        { KD, K2, SH | LS }, { KU, K2, SH | LS }, { FC, kVK_Shift, 0 },
    };
    static const Ev twice_nobits[] = {
        { FC, kVK_Shift, SH }, { FC, kVK_Shift, SH },
        { KD, K2, SH }, { KU, K2, SH }, { FC, kVK_Shift, 0 },
    };
    const Ev *cases[] = { twice, flagless, twice_nobits };
    const char *names[] = { "flagsChanged twice", "an event without the flag after it",
                            "flagsChanged twice, no key bits" };
    int wrong = 0;
    for (int i = 0; i < 3; i++) {
        Guest g;
        run(cases[i], 5, &g);
        if (check_old) {
            printf("old rules, %s: %s -> %s\n", names[i], g.log, g.key_ok ? "Shift+2 typed @" : "Shift+2 typed 2");
        }
        wrong += !g.key_ok;
    }
    return wrong;
}

/*
 * A modifier, a move whose flags lag it (none, or this Mac's while another
 * Mac's keyboard holds Shift), the click (omacom/try-omarchy#421). The guest
 * must hold the modifier at the click; #412's rules let it go at the move.
 * With prev, those rules: each sequence must come out wrong.
 */
static int click_cases(bool prev, int *total)
{
    static const Ev shift[] = {
        { FC, kVK_Shift, SH | LS }, { PTR, 0, 0 }, { BTN, 1, SH | LS }, { BTN, 0, SH | LS }, { FC, kVK_Shift, 0 },
    };
    static const Ev control[] = {
        { FC, kVK_Control, CT | NX_DEVICELCTLKEYMASK }, { PTR, 0, 0 }, { BTN, 1, CT | NX_DEVICELCTLKEYMASK },
        { BTN, 0, CT | NX_DEVICELCTLKEYMASK }, { FC, kVK_Control, 0 },
    };
    static const Ev option[] = {
        { FC, kVK_RightOption, AL | NX_DEVICERALTKEYMASK }, { PTR, 0, 0 }, { BTN, 1, AL | NX_DEVICERALTKEYMASK },
        { BTN, 0, AL | NX_DEVICERALTKEYMASK }, { FC, kVK_RightOption, 0 },
    };
    static const Ev command[] = {
        { FC, kVK_Command, CM | NX_DEVICELCMDKEYMASK }, { PTR, 0, 0 }, { BTN, 1, CM | NX_DEVICELCMDKEYMASK },
        { BTN, 0, CM | NX_DEVICELCMDKEYMASK }, { FC, kVK_Command, 0 },
    };
    static const Ev drag[] = {
        { FC, kVK_Shift, SH | LS }, { BTN, 1, SH | LS }, { PTR, 0, 0 }, { PTR, 0, SH }, { PTR, 0, RS },
        { BTN, 0, 0 }, { FC, kVK_Shift, 0 },
    };
    static const Ev other_mac[] = {
        { FC, kVK_Shift, SH | LS }, { PTR, 0, 0 }, { BTN, 1, 0 }, { BTN, 0, 0 }, { KD, K2, SH | LS },
        { KU, K2, SH | LS }, { FC, kVK_Shift, 0 },
    };
#define CASE(evs) evs, (int)(sizeof(evs) / sizeof(evs[0]))
    static const struct {
        const char *name, *want;
        const Ev *evs;
        int n;
    } cases[] = {
        { "Shift+click, a move without Shift before it", "LShiftv clickv click^ LShift^", CASE(shift) },
        { "Control+click, a move without Control before it", "LCtrlv clickv click^ LCtrl^", CASE(control) },
        { "Option+click (right Option), a move without it before it", "RAltv clickv click^ RAlt^", CASE(option) },
        { "Command+click (the VM has the keyboard), a move without it before it", "LMetav clickv click^ LMeta^",
          CASE(command) },
        { "Shift+drag, its moves without Shift, with only the flag, with the other side",
          "LShiftv clickv click^ LShift^", CASE(drag) },
        { "Universal Control: Shift on the other Mac, this Mac's mouse", "LShiftv clickv click^ keyv LShift^",
          CASE(other_mac) },
    };
#undef CASE
    int wrong = 0;
    *total = (int)(sizeof(cases) / sizeof(cases[0]));
    for (int i = 0; i < *total; i++) {
        Guest g;
        if (!prev) {
            expect(cases[i].name, cases[i].evs, cases[i].n, cases[i].want);
            continue;
        }
        run(cases[i].evs, cases[i].n, &g);
        bool lost = strcmp(g.log, cases[i].want) != 0;
        printf("#412's rules, %s: %s%s\n", cases[i].name, g.log, lost ? " (let go at a move)" : "");
        wrong += lost;
    }
    return wrong;
}

/*
 * A model keyboard and mouse: random presses and releases of the 8 modifier
 * keys and one other key, each key event with the flags and key bits macOS
 * gives it, and pointer moves and clicks; some flagsChanged come twice. With
 * lag, a pointer event's flags miss a random part of the held keys (a move
 * just after a press, another Mac's keyboard). At every key down the guest
 * must hold what the flags say, at every click exactly the keys held, and it
 * changes only when a key changes.
 */
static int random_run(unsigned seed, int rounds, bool lag, bool *quiet_ok)
{
    static const uint64_t bit[8] = { LS, RS, NX_DEVICELCTLKEYMASK, NX_DEVICERCTLKEYMASK,
                                     NX_DEVICELALTKEYMASK, NX_DEVICERALTKEYMASK,
                                     NX_DEVICELCMDKEYMASK, NX_DEVICERCMDKEYMASK };
    static const int code[8] = { kVK_Shift, kVK_RightShift, kVK_Control, kVK_RightControl,
                                 kVK_Option, kVK_RightOption, kVK_Command, kVK_RightCommand };
    static const uint64_t pairflag[4] = { SH, CT, AL, CM };
    int bad = 0;
    *quiet_ok = true;
    srandom(seed);
    for (int r = 0; r < rounds; r++) {
        bool held[8] = { 0 };
        Guest g;
        int changes = 0, guest_changes = 0;
        memset(&g, 0, sizeof(g));
        g.key_ok = true;
        for (int i = 0; i < 40; i++) {
            uint64_t flags = 0;
            int k = (int)(random() % 12);
            Ev e = { 0 };
            if (k < 8) {
                held[k] = !held[k];
                changes++;
                e.type = FC;
                e.code = code[k];
            } else {
                e.type = k == 8 ? KD : k == 9 ? KU : k == 10 ? PTR : BTN;
                e.code = e.type == BTN ? 1 : K2;
            }
            for (int j = 0; j < 8; j++) {
                if (held[j]) {
                    flags |= pairflag[j / 2] | bit[j];
                }
            }
            e.flags = flags;
            if (lag && (e.type == PTR || e.type == BTN)) {
                e.flags &= (uint64_t)random();
            }
            size_t before = strlen(g.log);
            step(&g, &e);
            if (e.type == FC && random() % 3 == 0) {
                step(&g, &e);   /* the same change again */
            }
            for (const char *c = g.log + before; *c; c++) {
                guest_changes += *c == 'v' || *c == '^';
            }
            if (e.type == KD || e.type == BTN) {
                guest_changes--;    /* the key or the click itself */
            }
            if (e.type == BTN && memcmp(g.mod, held, sizeof(held)) != 0) {
                g.key_ok = false;
            }
            if (strlen(g.log) > 400) {
                g.log[0] = 0;
            }
        }
        bad += !g.key_ok;
        if (guest_changes > changes) {
            *quiet_ok = false;
        }
    }
    return bad;
}

int main(void)
{
    int n_clicks;
    /* The table matches macOS's own values. */
    static const struct { uint64_t flag, l, r; int lc, rc; } mac[] = {
        { NX_SHIFTMASK, NX_DEVICELSHIFTKEYMASK, NX_DEVICERSHIFTKEYMASK, kVK_Shift, kVK_RightShift },
        { NX_CONTROLMASK, NX_DEVICELCTLKEYMASK, NX_DEVICERCTLKEYMASK, kVK_Control, kVK_RightControl },
        { NX_ALTERNATEMASK, NX_DEVICELALTKEYMASK, NX_DEVICERALTKEYMASK, kVK_Option, kVK_RightOption },
        { NX_COMMANDMASK, NX_DEVICELCMDKEYMASK, NX_DEVICERCMDKEYMASK, kVK_Command, kVK_RightCommand },
    };
    for (int p = 0; p < OMACVM_MOD_PAIRS; p++) {
        const OmacVMModBits *b = &omacvm_mod_bits[p];
        if (b->flag != mac[p].flag || b->left_bit != mac[p].l || b->right_bit != mac[p].r ||
            b->left_code != mac[p].lc || b->right_code != mac[p].rc) {
            printf("FAIL pair %d: bits or key codes differ from macOS's\n", p);
            fails++;
        }
    }

    EXPECT("Shift+2, the Mac's own keyboard", "LShiftv keyv LShift^",
           { FC, kVK_Shift, SH | LS }, { KD, K2, SH | LS }, { KU, K2, SH | LS }, { FC, kVK_Shift, 0 });
    EXPECT("#412: flagsChanged twice (press and release)", "LShiftv keyv LShift^",
           { FC, kVK_Shift, SH | LS }, { FC, kVK_Shift, SH | LS }, { KD, K2, SH | LS }, { KU, K2, SH | LS },
           { FC, kVK_Shift, 0 }, { FC, kVK_Shift, 0 });
    EXPECT("#412: an event without the flag right after", "LShiftv keyv LShift^",
           { FC, kVK_Shift, SH | LS }, { PTR, 0, 0 }, { KD, K2, SH | LS }, { KU, K2, SH | LS },
           { FC, kVK_Shift, 0 });
    EXPECT("#412: both, no key bits", "LShiftv keyv LShift^",
           { FC, kVK_Shift, SH }, { FC, kVK_Shift, SH }, { PTR, 0, 0 }, { KD, K2, SH },
           { KU, K2, SH }, { FC, kVK_Shift, 0 });
    EXPECT("right Shift", "RShiftv keyv RShift^",
           { FC, kVK_RightShift, SH | RS }, { FC, kVK_RightShift, SH | RS }, { KD, K2, SH | RS },
           { KU, K2, SH | RS }, { FC, kVK_RightShift, 0 });
    EXPECT("both Shifts, right let go first", "LShiftv RShiftv RShift^ keyv LShift^",
           { FC, kVK_Shift, SH | LS }, { FC, kVK_RightShift, SH | LS | RS }, { FC, kVK_RightShift, SH | LS },
           { KD, K2, SH | LS }, { FC, kVK_Shift, 0 });
    EXPECT("both Shifts, no key bits", "LShiftv RShiftv RShift^ keyv LShift^",
           { FC, kVK_Shift, SH }, { FC, kVK_RightShift, SH }, { FC, kVK_RightShift, SH },
           { KD, K2, SH }, { FC, kVK_Shift, 0 });
    EXPECT("left to right in one event", "LShiftv LShift^ RShiftv keyv RShift^",
           { FC, kVK_Shift, SH | LS }, { KD, K2, SH | RS }, { FC, kVK_RightShift, 0 });
    EXPECT("Control left and right", "LCtrlv keyv LCtrl^ RCtrlv RCtrl^",
           { FC, kVK_Control, CT | NX_DEVICELCTLKEYMASK }, { KD, kVK_ANSI_C, CT | NX_DEVICELCTLKEYMASK },
           { FC, kVK_Control, 0 }, { FC, kVK_RightControl, CT | NX_DEVICERCTLKEYMASK },
           { FC, kVK_RightControl, CT | NX_DEVICERCTLKEYMASK }, { FC, kVK_RightControl, 0 });
    EXPECT("Option left and right", "LAltv LAlt^ RAltv keyv RAlt^",
           { FC, kVK_Option, AL | NX_DEVICELALTKEYMASK }, { FC, kVK_Option, 0 },
           { FC, kVK_RightOption, AL | NX_DEVICERALTKEYMASK }, { KD, K2, AL | NX_DEVICERALTKEYMASK },
           { FC, kVK_RightOption, 0 });
    EXPECT("Command left and right (the VM has the keyboard)", "LMetav keyv LMeta^ RMetav RMeta^",
           { FC, kVK_Command, CM | NX_DEVICELCMDKEYMASK }, { KD, kVK_ANSI_T, CM | NX_DEVICELCMDKEYMASK },
           { FC, kVK_Command, 0 }, { FC, kVK_RightCommand, CM | NX_DEVICERCMDKEYMASK },
           { FC, kVK_RightCommand, 0 });
    EXPECT("held key repeats: Shift once", "LShiftv keyv keyv keyv keyv LShift^",
           { FC, kVK_Shift, SH | LS }, { KD, K2, SH | LS }, { KD, K2, SH | LS }, { KD, K2, SH | LS },
           { FC, kVK_Shift, SH | LS }, { KD, K2, SH | LS }, { KU, K2, SH | LS }, { FC, kVK_Shift, 0 });
    EXPECT("a pointer with Shift presses nothing", "keyv",
           { PTR, 0, SH | LS }, { KU, K2, SH | LS }, { KD, K2, 0 });
    EXPECT("a pointer or a click with every modifier presses nothing", "clickv click^",
           { PTR, 0, ALL }, { BTN, 1, ALL }, { PTR, 0, ALL }, { BTN, 0, ALL });
    EXPECT("a pointer with the other side changes nothing", "LShiftv keyv LShift^",
           { FC, kVK_Shift, SH | LS }, { PTR, 0, SH | RS }, { KD, K2, SH | LS }, { FC, kVK_Shift, 0 });
    EXPECT("a key up without the flag releases", "LShiftv LCtrlv LShift^ LCtrl^",
           { FC, kVK_Shift, SH | LS }, { FC, kVK_Control, SH | LS | CT | NX_DEVICELCTLKEYMASK },
           { KU, K2, CT | NX_DEVICELCTLKEYMASK }, { KU, K2, 0 });
    EXPECT("a key up with every modifier presses nothing", "clickv",
           { KU, K2, ALL }, { BTN, 1, ALL });
    click_cases(false, &n_clicks);
    EXPECT("Shift held while QEMU came to the front", "LShiftv keyv LShift^",
           { KD, K2, SH | LS }, { KU, K2, SH | LS }, { FC, kVK_Shift, 0 });
    captured = false;
    EXPECT("Command without the keyboard: not the VM's", "keyv",
           { FC, kVK_Command, CM | NX_DEVICELCMDKEYMASK }, { KD, kVK_ANSI_T, CM | NX_DEVICELCMDKEYMASK },
           { FC, kVK_Command, 0 });
    EXPECT("Shift without the keyboard: as before", "LShiftv LShift^",
           { FC, kVK_Shift, SH | LS }, { FC, kVK_Shift, 0 });
    captured = true;
    EXPECT("Command, keyboard taken while it is held: then released", "LMetav keyv LMeta^",
           { KD, kVK_ANSI_T, CM | NX_DEVICELCMDKEYMASK }, { FC, kVK_Command, 0 });
    EXPECT("Command, keyboard lost while it is held: the pointer keeps it, its key lets go",
           "LMetav clickv LMeta^ click^",
           { FC, kVK_Command, CM | NX_DEVICELCMDKEYMASK }, { CAP, 0, 0 }, { PTR, 0, 0 }, { BTN, 1, 0 },
           { FC, kVK_Command, 0 }, { BTN, 0, 0 }, { CAP, 1, 0 });
    left_cmd = false;
    EXPECT("left Command off (-display cocoa,left-command-key=off)", "RMetav RMeta^",
           { FC, kVK_Command, CM | NX_DEVICELCMDKEYMASK }, { FC, kVK_Command, 0 },
           { FC, kVK_RightCommand, CM | NX_DEVICERCMDKEYMASK }, { FC, kVK_RightCommand, 0 });
    left_cmd = true;

    bool quiet_ok;
    int bad = random_run(412, 20000, false, &quiet_ok);
    printf("%s random, flagsChanged sometimes twice: %d of 20000 runs with a key down or click seeing the wrong "
           "modifiers; %s\n", bad || !quiet_ok ? "FAIL" : "ok  ", bad,
           quiet_ok ? "no extra modifier changes" : "EXTRA modifier changes");
    fails += bad || !quiet_ok;
    bad = random_run(4120, 20000, true, &quiet_ok);
    printf("%s random, also pointer flags behind the keyboard: %d of 20000 runs with a key down or click seeing the "
           "wrong modifiers; %s\n", bad || !quiet_ok ? "FAIL" : "ok  ", bad,
           quiet_ok ? "no extra modifier changes" : "EXTRA modifier changes");
    fails += bad || !quiet_ok;

    /* The old rules fail the report's sequences, so the checks above catch them. */
    old_rules = true;
    int old_wrong = report_cases(true);
    int old_random = random_run(412, 20000, false, &quiet_ok);
    old_rules = false;
    if (old_wrong != 3 || old_random == 0) {
        printf("FAIL the old rules pass the report's sequences (%d of 3 wrong, %d random): the test misses #412\n",
               old_wrong, old_random);
        fails++;
    } else {
        printf("ok   old rules: Shift+2 typed 2 in 3 of 3 of the report's sequences, %d of 20000 random runs wrong\n",
               old_random);
    }
    if (report_cases(false) != 0) {
        printf("FAIL the new rules type 2 in a report sequence\n");
        fails++;
    }

    /* #412's rules (a pointer event released too) lose the clicks' modifiers, so the checks above catch them. */
    pointer_releases = true;
    int prev_wrong = click_cases(true, &n_clicks);
    int prev_random = random_run(4120, 20000, true, &quiet_ok);
    pointer_releases = false;
    if (prev_wrong != n_clicks || prev_random == 0) {
        printf("FAIL #412's rules keep the clicks' modifiers (%d of %d wrong, %d random): the test misses "
               "omacom/try-omarchy#421\n", prev_wrong, n_clicks, prev_random);
        fails++;
    } else {
        printf("ok   #412's rules: a modifier let go at a move in %d of %d click sequences, %d of 20000 random runs "
               "wrong\n", prev_wrong, n_clicks, prev_random);
    }
    printf("%s\n", fails ? "test-modifier-state: FAIL" : "test-modifier-state: ok");
    return fails != 0;
}
