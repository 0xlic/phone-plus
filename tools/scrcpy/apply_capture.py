#!/usr/bin/env python3
"""Apply Paneo's live screenshot and pause/resume recording adapter to pinned scrcpy source."""
import pathlib
import shutil
import sys

source = pathlib.Path(sys.argv[1]) / 'app/src'

# 1. Allow 3 packet sinks per demuxer (decoder + optional --record + paneo live capture).
packet_source_h = source / 'trait/packet_source.h'
ps_text = packet_source_h.read_text()
if '#define SC_PACKET_SOURCE_MAX_SINKS 2' in ps_text:
    ps_text = ps_text.replace('#define SC_PACKET_SOURCE_MAX_SINKS 2',
                              '#define SC_PACKET_SOURCE_MAX_SINKS 3', 1)
    packet_source_h.write_text(ps_text)
elif '#define SC_PACKET_SOURCE_MAX_SINKS 3' not in ps_text:
    raise SystemExit('scrcpy capture adapter needs review: SC_PACKET_SOURCE_MAX_SINKS mismatch')

# 2. Patch scrcpy.c cleanly with anchor drift checks.
scrcpy_c = source / 'scrcpy.c'
text = scrcpy_c.read_text()
if '#include "paneo_capture.h"' not in text:
    edits = [
        ('#include "video_regulator.h"',
         '#include "video_regulator.h"\n#include "paneo_capture.h"'),
        ('    struct sc_timeout timeout;\n};',
         '    struct sc_timeout timeout;\n    struct paneo_capture paneo_capture;\n};'),
        ('    bool timeout_started = false;',
         '    bool timeout_started = false;\n    bool paneo_capture_initialized = false;'),
        ('    // Now that the header values have been consumed, the socket(s) will',
         '''    if (options->window && options->video) {
        if (!paneo_capture_init(&s->paneo_capture, &s->screen, controller)) {
            goto end;
        }
        paneo_capture_initialized = true;
        if (s->paneo_capture.enabled) {
            sc_packet_source_add_sink(&s->video_demuxer.packet_source,
                                      &s->paneo_capture.video_packet_sink);
            if (options->audio) {
                sc_packet_source_add_sink(&s->audio_demuxer.packet_source,
                                          &s->paneo_capture.audio_packet_sink);
            }
            paneo_capture_start(&s->paneo_capture);
        }
    }

    // Now that the header values have been consumed, the socket(s) will'''),
        ('    // Reject all new runnables, and execute the pending ones now',
         '''    if (paneo_capture_initialized) {
        paneo_capture_stop_control(&s->paneo_capture);
    }

    // Reject all new runnables, and execute the pending ones now'''),
        ('    if (recorder_initialized) {\n        sc_recorder_destroy(&s->recorder);\n    }',
         '''    if (recorder_initialized) {
        sc_recorder_destroy(&s->recorder);
    }
    if (paneo_capture_initialized) {
        paneo_capture_destroy(&s->paneo_capture);
    }'''),
    ]
    for old, new in edits:
        if text.count(old) != 1:
            raise SystemExit('scrcpy capture adapter needs review: anchor mismatch: ' + old)
        text = text.replace(old, new)
    scrcpy_c.write_text(text)

# 3. Enable native macOS title-bar controls in app/meson.build.
app_meson = pathlib.Path(sys.argv[1]) / 'app/meson.build'
meson_text = app_meson.read_text()
if 'paneo_titlebar_macos.m' not in meson_text:
    anchor = """if host_machine.system() == 'windows'
    dependencies += cc.find_library('mingw32')
    dependencies += cc.find_library('ws2_32')
endif"""
    replacement = anchor + """

if host_machine.system() == 'darwin'
    add_languages('objc')
    add_project_arguments('-fobjc-arc', language: 'objc')
    add_project_arguments('-DHAVE_PANEO_MACOS_TITLEBAR', language: ['c', 'objc'])
    src += [ 'src/paneo_titlebar_macos.m' ]
    dependencies += dependency('appleframeworks', modules: ['Cocoa', 'QuartzCore'])
endif"""
    if meson_text.count(anchor) != 1:
        raise SystemExit('scrcpy capture adapter needs review: app/meson.build anchor mismatch')
    app_meson.write_text(meson_text.replace(anchor, replacement, 1))

here = pathlib.Path(__file__).parent
shutil.copyfile(here / 'paneo_capture.h', source / 'paneo_capture.h')
shutil.copyfile(here / 'paneo_titlebar.h', source / 'paneo_titlebar.h')
shutil.copyfile(here / 'paneo_titlebar_macos.m', source / 'paneo_titlebar_macos.m')
