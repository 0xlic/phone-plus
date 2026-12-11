/* Paneo's native macOS title-bar controls for bundled scrcpy.
 * Apache-2.0, like scrcpy.
 */
#ifndef PANEO_TITLEBAR_H
#define PANEO_TITLEBAR_H

#include <inttypes.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>

#define PANEO_TB_BUTTON_SIZE 22.0
#define PANEO_TB_CONTROL_SPACING 4.0
#define PANEO_TB_RIGHT_INSET 8.0
#define PANEO_TB_TRAFFIC_LIGHT_CLEARANCE 76.0
#define PANEO_WINDOW_MIN_DIMENSION 160

enum paneo_tb_rec_state {
    PANEO_TB_REC_IDLE = 0,
    PANEO_TB_REC_STARTING,
    PANEO_TB_REC_RECORDING,
    PANEO_TB_REC_PAUSED,
    PANEO_TB_REC_STOPPING,
};

struct paneo_tb_layout {
    bool show_screenshot;
    bool show_record;
    bool show_timer;
    bool show_reset;
    double total_width;
};

static inline bool
paneo_tb_rec_is_active(enum paneo_tb_rec_state state) {
    return state != PANEO_TB_REC_IDLE;
}

/* Pure layout computation matching ProjectionTitleBarLayout.fit on Swift side. */
static inline bool
paneo_titlebar_layout_fit(double target_width,
                          bool is_recording_active,
                          bool has_reset,
                          double pill_width_with_timer,
                          double pill_width_compact,
                          struct paneo_tb_layout *out) {
    if (!out) {
        return false;
    }
    double available = target_width - PANEO_TB_RIGHT_INSET - PANEO_TB_TRAFFIC_LIGHT_CLEARANCE;
    if (available < PANEO_TB_BUTTON_SIZE) {
        return false;
    }

    double reset_extra = has_reset ? (PANEO_TB_CONTROL_SPACING + PANEO_TB_BUTTON_SIZE) : 0.0;

    if (!is_recording_active) {
        double full_width = PANEO_TB_BUTTON_SIZE + PANEO_TB_CONTROL_SPACING
                          + PANEO_TB_BUTTON_SIZE + reset_extra;
        if (full_width <= available) {
            out->show_screenshot = true;
            out->show_record = true;
            out->show_timer = false;
            out->show_reset = has_reset;
            out->total_width = full_width;
            return true;
        }
        double record_and_reset = PANEO_TB_BUTTON_SIZE + reset_extra;
        if (record_and_reset <= available) {
            out->show_screenshot = false;
            out->show_record = true;
            out->show_timer = false;
            out->show_reset = has_reset;
            out->total_width = record_and_reset;
            return true;
        }
        if (has_reset && PANEO_TB_BUTTON_SIZE <= available) {
            out->show_screenshot = false;
            out->show_record = false;
            out->show_timer = false;
            out->show_reset = true;
            out->total_width = PANEO_TB_BUTTON_SIZE;
            return true;
        }
        return false;
    }

    /* Priority while recording: keep Pause/Resume + Stop reachable first, then Timer, then Screenshot. */
    double with_all = PANEO_TB_BUTTON_SIZE + PANEO_TB_CONTROL_SPACING
                    + pill_width_with_timer + reset_extra;
    if (with_all <= available) {
        out->show_screenshot = true;
        out->show_record = false;
        out->show_timer = true;
        out->show_reset = has_reset;
        out->total_width = with_all;
        return true;
    }
    double without_screenshot = pill_width_with_timer + reset_extra;
    if (without_screenshot <= available) {
        out->show_screenshot = false;
        out->show_record = false;
        out->show_timer = true;
        out->show_reset = has_reset;
        out->total_width = without_screenshot;
        return true;
    }
    double compact_with_reset = pill_width_compact + reset_extra;
    if (compact_with_reset <= available) {
        out->show_screenshot = false;
        out->show_record = false;
        out->show_timer = false;
        out->show_reset = has_reset;
        out->total_width = compact_with_reset;
        return true;
    }
    if (pill_width_compact <= available) {
        out->show_screenshot = false;
        out->show_record = false;
        out->show_timer = false;
        out->show_reset = false;
        out->total_width = pill_width_compact;
        return true;
    }
    return false;
}

static inline void
paneo_titlebar_format_elapsed(uint64_t elapsed_ms, char *buf, size_t buf_size) {
    if (!buf || buf_size == 0) {
        return;
    }
    uint64_t total = elapsed_ms / 1000;
    uint64_t hours = total / 3600;
    uint64_t minutes = (total % 3600) / 60;
    uint64_t secs = total % 60;
    if (hours > 0) {
        snprintf(buf, buf_size, "%" PRIu64 ":%02" PRIu64 ":%02" PRIu64,
                 hours, minutes, secs);
    } else {
        snprintf(buf, buf_size, "%02" PRIu64 ":%02" PRIu64, minutes, secs);
    }
}

#ifndef PANEO_CAPTURE_TEST_ONLY

#include <SDL3/SDL.h>

struct paneo_titlebar;

typedef void (*paneo_titlebar_action_fn)(const char *action, void *userdata);

#ifdef HAVE_PANEO_MACOS_TITLEBAR

struct paneo_titlebar *
paneo_titlebar_create(SDL_Window *window,
                      paneo_titlebar_action_fn on_action,
                      void *userdata);

void
paneo_titlebar_set_recording(struct paneo_titlebar *tb,
                             enum paneo_tb_rec_state state,
                             uint64_t elapsed_ms);

void
paneo_titlebar_set_screenshot_busy(struct paneo_titlebar *tb, bool busy);

void
paneo_titlebar_flash_screenshot_success(struct paneo_titlebar *tb);

void
paneo_titlebar_destroy(struct paneo_titlebar *tb);

#else

static inline struct paneo_titlebar *
paneo_titlebar_create(SDL_Window *window,
                      paneo_titlebar_action_fn on_action,
                      void *userdata) {
    (void) window;
    (void) on_action;
    (void) userdata;
    return NULL;
}

static inline void
paneo_titlebar_set_recording(struct paneo_titlebar *tb,
                             enum paneo_tb_rec_state state,
                             uint64_t elapsed_ms) {
    (void) tb;
    (void) state;
    (void) elapsed_ms;
}

static inline void
paneo_titlebar_set_screenshot_busy(struct paneo_titlebar *tb, bool busy) {
    (void) tb;
    (void) busy;
}

static inline void
paneo_titlebar_flash_screenshot_success(struct paneo_titlebar *tb) {
    (void) tb;
}

static inline void
paneo_titlebar_destroy(struct paneo_titlebar *tb) {
    (void) tb;
}

#endif /* HAVE_PANEO_MACOS_TITLEBAR */

#endif /* PANEO_CAPTURE_TEST_ONLY */
#endif /* PANEO_TITLEBAR_H */
