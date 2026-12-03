#include "paneo_shortcuts.h"
#include <assert.h>

static SDL_KeyboardEvent key(SDL_Keycode k, SDL_Scancode scan, SDL_Keymod mod, bool down) {
    SDL_KeyboardEvent e = {0};
    e.type = down ? SDL_EVENT_KEY_DOWN : SDL_EVENT_KEY_UP;
    e.key = k; e.scancode = scan; e.mod = mod;
    return e;
}
int main(void) {
    SDL_KeyboardEvent e;
    paneo_load_shortcuts(NULL);
    e = key(SDLK_B, SDL_SCANCODE_B, SDL_KMOD_LGUI, true);
    assert(paneo_map_shortcut(&e, true) == 0); // stock path
    // Ctrl+[ => Back; Ctrl+F => fullscreen; Ctrl+V => paste; Ctrl+Up => volume
    paneo_load_shortcuts("91,2,98,0;102,2,102,0;118,2,118,0;1073741906,2,1073741906,0");
    assert(paneo_binding_count == 4);
    e = key(SDLK_LEFTBRACKET, SDL_SCANCODE_LEFTBRACKET, SDL_KMOD_RCTRL, true);
    assert(paneo_map_shortcut(&e, false) == 1 && e.key == SDLK_B && e.mod == SDL_KMOD_LALT);
    assert(paneo_shortcut_text_suppressed());
    e = key(SDLK_LEFTBRACKET, SDL_SCANCODE_LEFTBRACKET, 0, false);
    assert(paneo_map_shortcut(&e, false) == 1 && e.key == SDLK_B); // release modifier first
    assert(!paneo_shortcut_text_suppressed());
    e = key(SDLK_BACKSPACE, SDL_SCANCODE_BACKSPACE, SDL_KMOD_LGUI, true);
    assert(paneo_map_shortcut(&e, true) == -1); // old alias disabled
    e.type = SDL_EVENT_KEY_UP; e.mod = 0;
    assert(paneo_map_shortcut(&e, false) == -1);
    e = key(SDLK_F11, SDL_SCANCODE_F11, 0, true);
    assert(paneo_map_shortcut(&e, false) == -1);
    e.type = SDL_EVENT_KEY_UP;
    assert(paneo_map_shortcut(&e, false) == -1);
    e = key(SDLK_V, SDL_SCANCODE_V, SDL_KMOD_LCTRL, true);
    assert(paneo_map_shortcut(&e, false) == 1 && e.key == SDLK_V);
    e.type = SDL_EVENT_KEY_UP;
    assert(paneo_map_shortcut(&e, false) == 1);
    e = key(SDLK_UP, SDL_SCANCODE_UP, SDL_KMOD_LCTRL, true);
    assert(paneo_map_shortcut(&e, false) == 1);
    e = key(SDLK_UP, SDL_SCANCODE_UP, 0, true); e.repeat = true;
    assert(paneo_map_shortcut(&e, false) == 1 && e.mod == SDL_KMOD_LALT); // held volume
    e.type = SDL_EVENT_KEY_UP;
    assert(paneo_map_shortcut(&e, false) == 1);
    e = key(SDLK_A, SDL_SCANCODE_A, 0, true);
    assert(paneo_map_shortcut(&e, false) == 0 && e.key == SDLK_A && e.mod == 0);
    e = key(SDLK_H, SDL_SCANCODE_H, SDL_KMOD_LALT, true);
    assert(paneo_map_shortcut(&e, true) == 0); // unrelated stock action survives
    paneo_load_shortcuts("91,2,98,0;bad");
    assert(paneo_binding_count == 0);
    paneo_load_shortcuts("91,2,98,0;91,2,104,0");
    assert(paneo_binding_count == 0);
    paneo_load_shortcuts("91,0,98,0");
    assert(paneo_binding_count == 0); // must not hijack ordinary typing
    puts("Projection input mapping: defaults, aliases, clipboard routing, repeats, key-up and invalid configuration passed");
}
