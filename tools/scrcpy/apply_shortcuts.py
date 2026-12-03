#!/usr/bin/env python3
"""Apply the small input adapter to the pinned scrcpy source, with drift checks."""
import pathlib
import shutil
import sys

source = pathlib.Path(sys.argv[1]) / 'app/src'
text = (source / 'input_manager.c').read_text()
if '#include "paneo_shortcuts.h"' not in text:
    edits = [
        ('#include "shortcut_mod.h"', '#include "shortcut_mod.h"\n#include "paneo_shortcuts.h"'),
        ('    uint16_t mod = sc_sdl_mod_normalize(SDL_GetModState());',
         '    if (paneo_shortcut_text_suppressed()) return;\n\n    uint16_t mod = sc_sdl_mod_normalize(SDL_GetModState());'),
        ('    SDL_Keycode sdl_keycode = event->key;', '''    SDL_KeyboardEvent mapped = *event;
    bool official_mod = sc_shortcut_mods_is_shortcut_mod(im->sdl_shortcut_mods,
                                                       sc_sdl_mod_normalize(event->mod));
    int mapping = paneo_map_shortcut(&mapped, official_mod);
    if (mapping < 0) return;
    event = &mapped;

    SDL_Keycode sdl_keycode = event->key;'''),
        ('    bool is_shortcut = sc_shortcut_mods_is_shortcut_mod(mods, mod)',
         '    bool is_shortcut = mapping > 0 || sc_shortcut_mods_is_shortcut_mod(mods, mod)'),
    ]
    for old, new in edits:
        if text.count(old) != 1:
            raise SystemExit('scrcpy input adapter needs review: anchor mismatch: ' + old)
        text = text.replace(old, new)
    (source / 'input_manager.c').write_text(text)
shutil.copyfile(pathlib.Path(__file__).with_name('paneo_shortcuts.h'), source / 'paneo_shortcuts.h')
