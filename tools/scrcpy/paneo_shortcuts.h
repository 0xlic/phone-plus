/* Paneo's optional keyboard mapping adapter. Apache-2.0, like scrcpy.
 * No mapping => no changes to upstream input processing. One screen per process.
 * Wire rows: source SDL keycode, modifier bits, target keycode, target Shift.
 * The target event is handled by scrcpy itself (clipboard, repeats, display ID,
 * paused/disconnected checks and key-up semantics remain upstream-owned).
 */
#ifndef PANEO_SHORTCUTS_H
#define PANEO_SHORTCUTS_H
#include <SDL3/SDL.h>
#include <stdbool.h>
#include <stdlib.h>
#include <stdio.h>
#include <string.h>

#define PANEO_MAX_SHORTCUTS 64
struct paneo_binding { unsigned key, mods, target, shift; };
struct paneo_held_key { int result; SDL_Keycode key; SDL_Keymod mod; };
static struct paneo_binding paneo_bindings[PANEO_MAX_SHORTCUTS];
static unsigned paneo_binding_count;
static bool paneo_loaded;
static struct paneo_held_key paneo_held[SDL_SCANCODE_COUNT];

static unsigned
paneo_modifiers(SDL_Keymod mod) {
    return (!!(mod & SDL_KMOD_SHIFT)) | (!!(mod & SDL_KMOD_CTRL) << 1)
        | (!!(mod & SDL_KMOD_ALT) << 2) | (!!(mod & SDL_KMOD_GUI) << 3);
}

static SDL_Keycode
paneo_canonical(SDL_Keycode key, bool shift) {
    if (!shift && key == SDLK_BACKSPACE) return SDLK_B;
    if (shift && key == SDLK_RIGHT) return SDLK_LEFT;
    if (shift && key == SDLK_DOWN) return SDLK_UP;
    return key;
}

static bool
paneo_target_valid(unsigned key, unsigned shift) {
    if (shift > 1) return false;
    if (shift) {
        return key == SDLK_N || key == SDLK_V || key == SDLK_LEFT
            || key == SDLK_UP || key == SDLK_Z || key == SDLK_R || key == SDLK_O;
    }
    return (key < 128 && strchr("bhsmncxvfwgziqpork", (int) key)
            && key != ' ' && key != 0)
        || key == SDLK_LEFT || key == SDLK_RIGHT || key == SDLK_UP || key == SDLK_DOWN;
}

static bool
paneo_source_valid(unsigned key, unsigned mods) {
    return mods <= 15 && (mods & 10)
        && ((key >= 32 && key <= 126) || key == 8 || key == 9 || key == 13
            || key == 27 || key == 127 || (key >= SDLK_F1 && key <= SDLK_F12)
            || (key >= SDLK_HOME && key <= SDLK_UP && key != SDLK_INSERT));
}

static void
paneo_load_shortcuts(const char *config) {
    paneo_loaded = true;
    paneo_binding_count = 0;
    if (!config || !*config) return;
    const char *p = config;
    while (*p && paneo_binding_count < PANEO_MAX_SHORTCUTS) {
        struct paneo_binding b;
        int n = 0;
        if (sscanf(p, "%u,%u,%u,%u%n", &b.key, &b.mods, &b.target, &b.shift, &n) != 4
                || n <= 0 || (p[n] && p[n] != ';')
                || !paneo_source_valid(b.key, b.mods) || !paneo_target_valid(b.target, b.shift)) {
            paneo_binding_count = 0; // Invalid config: fail back to official defaults.
            return;
        }
        for (unsigned i = 0; i < paneo_binding_count; ++i) {
            const struct paneo_binding *old = &paneo_bindings[i];
            if ((old->key == b.key && old->mods == b.mods)
                    || (old->target == b.target && old->shift == b.shift)) {
                paneo_binding_count = 0;
                return;
            }
        }
        paneo_bindings[paneo_binding_count++] = b;
        p += n;
        if (*p == ';') ++p;
    }
    if (*p) paneo_binding_count = 0;
}

// -1: consume old binding, 0: untouched, 1: translate to official action.
static int
paneo_map_shortcut(SDL_KeyboardEvent *event, bool official_mod) {
    if (!paneo_loaded) paneo_load_shortcuts(getenv("PANEO_SHORTCUTS_V1"));
    if (!paneo_binding_count) return 0;
    unsigned scancode = event->scancode;
    if (scancode >= SDL_SCANCODE_COUNT) return 0;
    bool down = event->type == SDL_EVENT_KEY_DOWN;
    struct paneo_held_key *held = &paneo_held[scancode];
    // Keep key-up and repeat tied to the original action even if modifiers have
    // already been released. Never remap a key-up whose key-down was forwarded.
    if (!down || event->repeat) {
        int result = held->result;
        if (result == 1) { event->key = held->key; event->mod = held->mod; }
        if (!down) memset(held, 0, sizeof(*held));
        return result;
    }
    memset(held, 0, sizeof(*held));
    unsigned mods = paneo_modifiers(event->mod);
    for (unsigned i = 0; i < paneo_binding_count; ++i) {
        const struct paneo_binding *b = &paneo_bindings[i];
        if (event->key == b->key && mods == b->mods) {
            event->key = b->target;
            event->mod = SDL_KMOD_LALT | (b->shift ? SDL_KMOD_LSHIFT : 0);
            *held = (struct paneo_held_key) {1, event->key, event->mod};
            return 1;
        }
    }
    bool shift = mods & 1;
    SDL_Keycode canonical = paneo_canonical(event->key, shift);
    if (event->key == SDLK_F11 && !mods) { canonical = SDLK_F; official_mod = true; }
    if (official_mod) {
        for (unsigned i = 0; i < paneo_binding_count; ++i) {
            const struct paneo_binding *b = &paneo_bindings[i];
            if (canonical == b->target && shift == b->shift) {
                held->result = -1;
                return -1;
            }
        }
    }
    return 0;
}

static bool
paneo_shortcut_text_suppressed(void) {
    for (unsigned i = 0; i < SDL_SCANCODE_COUNT; ++i) {
        if (paneo_held[i].result) return true;
    }
    return false;
}
#endif
