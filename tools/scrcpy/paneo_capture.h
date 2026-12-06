/* Paneo's live screenshot and pause/resume recording adapter for scrcpy.
 * Apache-2.0, like scrcpy.
 *
 * Opt-in via PANEO_CAPTURE_STDIN=1 so standalone scrcpy invocations stay untouched.
 * Reads line-delimited commands from stdin and emits PANEO_CAPTURE:* replies on stdout.
 */
#ifndef PANEO_CAPTURE_H
#define PANEO_CAPTURE_H

#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "paneo_titlebar.h"

#define PANEO_CAPTURE_MAX_PATH 4096

enum paneo_capture_cmd_type {
    PANEO_CMD_INVALID = 0,
    PANEO_CMD_SCREENSHOT,
    PANEO_CMD_REC_START,
    PANEO_CMD_REC_PAUSE,
    PANEO_CMD_REC_RESUME,
    PANEO_CMD_REC_STOP,
    PANEO_CMD_TB_REC,
    PANEO_CMD_TB_SHOT,
};

enum paneo_tb_shot_action {
    PANEO_TB_SHOT_READY = 0,
    PANEO_TB_SHOT_BUSY,
    PANEO_TB_SHOT_FLASH,
};

struct paneo_capture_cmd {
    enum paneo_capture_cmd_type type;
    uint64_t req_id;
    bool include_audio;
    enum paneo_tb_rec_state tb_rec_state;
    uint64_t tb_elapsed_ms;
    enum paneo_tb_shot_action tb_shot_action;
    char path[PANEO_CAPTURE_MAX_PATH];
};

static inline bool
paneo_capture_parse_u64(const char *s, uint64_t *out, const char **end_out) {
    if (!s || *s < '0' || *s > '9') {
        return false;
    }
    uint64_t value = 0;
    const char *p = s;
    while (*p >= '0' && *p <= '9') {
        uint64_t digit = (uint64_t) (*p - '0');
        if (value > (UINT64_MAX - digit) / 10) {
            return false;
        }
        value = value * 10 + digit;
        ++p;
    }
    if (*p != '\0' && *p != ' ') {
        return false;
    }
    *out = value;
    if (end_out) {
        *end_out = p;
    }
    return true;
}

static inline bool
paneo_capture_parse_command(const char *line, struct paneo_capture_cmd *out) {
    if (!line || !out) {
        return false;
    }
    memset(out, 0, sizeof(*out));
    size_t len = strlen(line);
    while (len > 0 && (line[len - 1] == '\n' || line[len - 1] == '\r')) {
        --len;
    }
    if (len == 0) {
        return false;
    }

    char copy[PANEO_CAPTURE_MAX_PATH + 128];
    if (len >= sizeof(copy)) {
        return false;
    }
    memcpy(copy, line, len);
    copy[len] = '\0';

    const char *p = copy;
    const char *sp = strchr(p, ' ');
    if (!sp) {
        return false;
    }
    size_t verb_len = (size_t) (sp - p);
    const char *rest = sp + 1;

    uint64_t req_id = 0;
    const char *after_id = NULL;
    if (!paneo_capture_parse_u64(rest, &req_id, &after_id)) {
        return false;
    }
    out->req_id = req_id;

    if (verb_len == 10 && memcmp(p, "SCREENSHOT", 10) == 0) {
        if (*after_id != ' ' || after_id[1] == '\0') {
            return false;
        }
        const char *path = after_id + 1;
        size_t path_len = strlen(path);
        if (path_len == 0 || path_len >= PANEO_CAPTURE_MAX_PATH) {
            return false;
        }
        out->type = PANEO_CMD_SCREENSHOT;
        memcpy(out->path, path, path_len + 1);
        return true;
    }
    if (verb_len == 9 && memcmp(p, "REC_START", 9) == 0) {
        if (*after_id != ' ') {
            return false;
        }
        const char *audio_str = after_id + 1;
        if ((audio_str[0] != '0' && audio_str[0] != '1') || audio_str[1] != ' ' || audio_str[2] == '\0') {
            return false;
        }
        const char *path = audio_str + 2;
        size_t path_len = strlen(path);
        if (path_len == 0 || path_len >= PANEO_CAPTURE_MAX_PATH) {
            return false;
        }
        out->type = PANEO_CMD_REC_START;
        out->include_audio = audio_str[0] == '1';
        memcpy(out->path, path, path_len + 1);
        return true;
    }
    if (verb_len == 9 && memcmp(p, "REC_PAUSE", 9) == 0) {
        if (*after_id != '\0') {
            return false;
        }
        out->type = PANEO_CMD_REC_PAUSE;
        return true;
    }
    if (verb_len == 10 && memcmp(p, "REC_RESUME", 10) == 0) {
        if (*after_id != '\0') {
            return false;
        }
        out->type = PANEO_CMD_REC_RESUME;
        return true;
    }
    if (verb_len == 8 && memcmp(p, "REC_STOP", 8) == 0) {
        if (*after_id != '\0') {
            return false;
        }
        out->type = PANEO_CMD_REC_STOP;
        return true;
    }
    if (verb_len == 6 && memcmp(p, "TB_REC", 6) == 0) {
        if (*after_id != ' ' || after_id[1] == '\0') {
            return false;
        }
        const char *state_str = after_id + 1;
        if (strcmp(state_str, "idle") == 0) {
            out->type = PANEO_CMD_TB_REC;
            out->tb_rec_state = PANEO_TB_REC_IDLE;
            out->tb_elapsed_ms = 0;
            return true;
        }
        if (strcmp(state_str, "starting") == 0) {
            out->type = PANEO_CMD_TB_REC;
            out->tb_rec_state = PANEO_TB_REC_STARTING;
            out->tb_elapsed_ms = 0;
            return true;
        }
        if (strcmp(state_str, "stopping") == 0) {
            out->type = PANEO_CMD_TB_REC;
            out->tb_rec_state = PANEO_TB_REC_STOPPING;
            out->tb_elapsed_ms = 0;
            return true;
        }
        const char *ms_str = NULL;
        enum paneo_tb_rec_state rec_state = PANEO_TB_REC_IDLE;
        if (strncmp(state_str, "recording ", 10) == 0) {
            rec_state = PANEO_TB_REC_RECORDING;
            ms_str = state_str + 10;
        } else if (strncmp(state_str, "paused ", 7) == 0) {
            rec_state = PANEO_TB_REC_PAUSED;
            ms_str = state_str + 7;
        } else {
            return false;
        }
        uint64_t elapsed_ms = 0;
        const char *after_ms = NULL;
        if (!paneo_capture_parse_u64(ms_str, &elapsed_ms, &after_ms) || *after_ms != '\0') {
            return false;
        }
        out->type = PANEO_CMD_TB_REC;
        out->tb_rec_state = rec_state;
        out->tb_elapsed_ms = elapsed_ms;
        return true;
    }
    if (verb_len == 7 && memcmp(p, "TB_SHOT", 7) == 0) {
        if (*after_id != ' ' || after_id[1] == '\0') {
            return false;
        }
        const char *act_str = after_id + 1;
        if (strcmp(act_str, "busy") == 0) {
            out->type = PANEO_CMD_TB_SHOT;
            out->tb_shot_action = PANEO_TB_SHOT_BUSY;
            return true;
        }
        if (strcmp(act_str, "ready") == 0) {
            out->type = PANEO_CMD_TB_SHOT;
            out->tb_shot_action = PANEO_TB_SHOT_READY;
            return true;
        }
        if (strcmp(act_str, "flash") == 0) {
            out->type = PANEO_CMD_TB_SHOT;
            out->tb_shot_action = PANEO_TB_SHOT_FLASH;
            return true;
        }
        return false;
    }
    return false;
}

/* Pure PTS continuity tracker across pause/resume segments (microseconds). */
struct paneo_pts_tracker {
    bool started;
    bool paused;
    bool waiting_keyframe;
    int64_t pts_origin;
    int64_t paused_offset;
    int64_t last_raw_video_pts;
    int64_t last_frame_delta_us;
    int64_t segment_start_raw_pts;
    int64_t last_out_video_pts;
    int64_t last_out_audio_pts;
};

static inline void
paneo_pts_init(struct paneo_pts_tracker *t) {
    memset(t, 0, sizeof(*t));
    t->waiting_keyframe = true;
    t->last_frame_delta_us = 33333; // ~30 fps default bridge across a pause
    t->last_out_video_pts = -1;
    t->last_out_audio_pts = -1;
}

static inline void
paneo_pts_pause(struct paneo_pts_tracker *t) {
    t->paused = true;
}

static inline void
paneo_pts_resume(struct paneo_pts_tracker *t) {
    if (!t->paused) {
        return;
    }
    t->paused = false;
    t->waiting_keyframe = true;
}

static inline bool
paneo_pts_video(struct paneo_pts_tracker *t, int64_t raw_pts, bool is_keyframe, int64_t *out_pts) {
    if (t->paused || raw_pts < 0) {
        return false;
    }
    if (t->waiting_keyframe) {
        if (!is_keyframe) {
            return false;
        }
        if (!t->started) {
            t->started = true;
            t->pts_origin = raw_pts;
            t->paused_offset = 0;
        } else {
            int64_t gap = raw_pts - t->last_raw_video_pts;
            int64_t step = t->last_frame_delta_us;
            if (step < 16667) {
                step = 16667;
            } else if (step > 100000) {
                step = 100000;
            }
            if (gap > step) {
                t->paused_offset += (gap - step);
            }
        }
        t->segment_start_raw_pts = raw_pts;
        t->last_raw_video_pts = raw_pts;
        t->waiting_keyframe = false;
    } else {
        int64_t delta = raw_pts - t->last_raw_video_pts;
        if (delta >= 4000 && delta <= 200000) {
            t->last_frame_delta_us = delta;
        }
        if (raw_pts > t->last_raw_video_pts) {
            t->last_raw_video_pts = raw_pts;
        }
    }

    int64_t pts = raw_pts - t->pts_origin - t->paused_offset;
    if (pts < 0) {
        pts = 0;
    }
    if (t->last_out_video_pts >= 0 && pts <= t->last_out_video_pts) {
        pts = t->last_out_video_pts + 1;
    }
    t->last_out_video_pts = pts;
    *out_pts = pts;
    return true;
}

static inline bool
paneo_pts_audio(struct paneo_pts_tracker *t, int64_t raw_pts, int64_t *out_pts) {
    if (t->paused || !t->started || t->waiting_keyframe || raw_pts < 0) {
        return false;
    }
    if (raw_pts < t->segment_start_raw_pts) {
        return false;
    }
    int64_t pts = raw_pts - t->pts_origin - t->paused_offset;
    if (pts < 0) {
        pts = 0;
    }
    if (t->last_out_audio_pts >= 0 && pts <= t->last_out_audio_pts) {
        pts = t->last_out_audio_pts + 1;
    }
    t->last_out_audio_pts = pts;
    *out_pts = pts;
    return true;
}

#ifndef PANEO_CAPTURE_TEST_ONLY

#include <errno.h>
#include <fcntl.h>
#include <inttypes.h>
#include <poll.h>
#include <unistd.h>
#include <SDL3/SDL.h>
#include <libavcodec/avcodec.h>
#include <libavformat/avformat.h>
#include <libavutil/display.h>

#include "controller.h"
#include "events.h"
#include "screen.h"
#include "trait/packet_sink.h"
#include "util/log.h"
#include "util/str.h"
#include "util/thread.h"
#include "util/vecdeque.h"

struct paneo_pkt_queue SC_VECDEQUE(AVPacket *);

enum paneo_rec_state {
    PANEO_REC_IDLE = 0,
    PANEO_REC_RECORDING,
    PANEO_REC_PAUSED,
    PANEO_REC_STOPPING,
};

struct paneo_capture_stream_state {
    int index;
    int64_t last_pts;
};

struct paneo_capture {
    bool enabled;
    struct sc_screen *screen;
    struct sc_controller *controller;

    struct sc_packet_sink video_packet_sink;
    struct sc_packet_sink audio_packet_sink;
    bool video_sink_attached;
    bool audio_sink_attached;

    sc_mutex mutex;
    sc_cond cond;

    /* Cached codec metadata for starting a recording at any time */
    AVCodecParameters *video_params;
    bool video_opened;
    bool video_expects_config;
    uint8_t *video_config;
    size_t video_config_size;

    AVCodecParameters *audio_params;
    bool audio_opened;
    bool audio_disabled;
    bool audio_expects_config;
    uint8_t *audio_config;
    size_t audio_config_size;

    /* Active dynamic recording session */
    enum paneo_rec_state rec_state;
    bool rec_has_audio;
    uint64_t rec_req_id;
    uint64_t rec_stop_req_id;
    char rec_filename[PANEO_CAPTURE_MAX_PATH];
    AVFormatContext *rec_ctx;
    struct paneo_capture_stream_state rec_video_stream;
    struct paneo_capture_stream_state rec_audio_stream;
    struct paneo_pts_tracker pts;
    struct paneo_pkt_queue video_queue;
    struct paneo_pkt_queue audio_queue;
    sc_thread writer_thread;
    bool writer_running;
    uint64_t written_video_packets;
    bool rec_error;

    /* Native title-bar controls (macOS, owned and mutated on main thread) */
    struct paneo_titlebar *titlebar;

    /* Control reader thread */
    sc_thread control_thread;
    bool control_running;
    bool control_stop;
    int wakeup_pipe[2];
};

static const AVRational PANEO_SCRCPY_TIME_BASE = {1, 1000000};

static void
paneo_capture_reply(const char *tag, uint64_t req_id, const char *detail) {
    if (detail && *detail) {
        fprintf(stdout, "PANEO_CAPTURE:%s %" PRIu64 " %s\n", tag, req_id, detail);
    } else {
        fprintf(stdout, "PANEO_CAPTURE:%s %" PRIu64 "\n", tag, req_id);
    }
    fflush(stdout);
}

static void
paneo_pkt_queue_clear(struct paneo_pkt_queue *queue) {
    while (!sc_vecdeque_is_empty(queue)) {
        AVPacket *p = sc_vecdeque_pop(queue);
        av_packet_free(&p);
    }
}

static const AVOutputFormat *
paneo_find_mp4_muxer(void) {
    void *opaque = NULL;
    const AVOutputFormat *oformat = NULL;
    do {
        oformat = av_muxer_iterate(&opaque);
    } while (oformat && !sc_str_list_contains(oformat->name, ',', "mp4"));
    return oformat;
}

static bool
paneo_capture_set_orientation(AVStream *stream, enum sc_orientation orientation) {
    unsigned rotation = sc_orientation_get_rotation(orientation);
    if (rotation == 0) {
        return true;
    }
    uint8_t *raw_data = NULL;
#ifdef SCRCPY_LAVC_HAS_CODECPAR_CODEC_SIDEDATA
    AVPacketSideData *sd = av_packet_side_data_new(
        &stream->codecpar->coded_side_data,
        &stream->codecpar->nb_coded_side_data,
        AV_PKT_DATA_DISPLAYMATRIX,
        sizeof(int32_t) * 9, 0);
    if (!sd) {
        return false;
    }
    raw_data = sd->data;
#else
    raw_data = av_stream_new_side_data(stream, AV_PKT_DATA_DISPLAYMATRIX,
                                       sizeof(int32_t) * 9);
    if (!raw_data) {
        return false;
    }
#endif
    av_display_rotation_set((int32_t *) raw_data, (double) (rotation * 90));
    return true;
}

static bool
paneo_capture_write_stream(AVFormatContext *ctx,
                           struct paneo_capture_stream_state *st,
                           AVPacket *packet) {
    AVStream *stream = ctx->streams[st->index];
    av_packet_rescale_ts(packet, PANEO_SCRCPY_TIME_BASE, stream->time_base);
    if (st->last_pts != AV_NOPTS_VALUE && packet->pts <= st->last_pts) {
        packet->pts = ++st->last_pts;
        packet->dts = packet->pts;
    } else {
        st->last_pts = packet->pts;
    }
    return av_interleaved_write_frame(ctx, packet) >= 0;
}

static int
paneo_capture_writer_main(void *data) {
    struct paneo_capture *cap = data;
    (void) sc_thread_set_priority(SC_THREAD_PRIORITY_LOW);

    AVPacket *video_pkt_prev = NULL;
    bool error = false;

    for (;;) {
        sc_mutex_lock(&cap->mutex);
        while (cap->rec_state != PANEO_REC_STOPPING
               && sc_vecdeque_is_empty(&cap->video_queue)
               && sc_vecdeque_is_empty(&cap->audio_queue)) {
            sc_cond_wait(&cap->cond, &cap->mutex);
        }

        AVPacket *video_pkt = !sc_vecdeque_is_empty(&cap->video_queue)
                            ? sc_vecdeque_pop(&cap->video_queue) : NULL;
        AVPacket *audio_pkt = !sc_vecdeque_is_empty(&cap->audio_queue)
                            ? sc_vecdeque_pop(&cap->audio_queue) : NULL;
        bool stopping = cap->rec_state == PANEO_REC_STOPPING;
        sc_mutex_unlock(&cap->mutex);

        if (!video_pkt && !audio_pkt) {
            if (stopping) {
                break;
            }
            continue;
        }

        if (video_pkt) {
            if (!error && video_pkt_prev) {
                int64_t dur = video_pkt->pts - video_pkt_prev->pts;
                video_pkt_prev->duration = dur > 0 ? dur : 1;
                if (!paneo_capture_write_stream(cap->rec_ctx, &cap->rec_video_stream, video_pkt_prev)) {
                    error = true;
                } else {
                    cap->written_video_packets++;
                }
            }
            if (video_pkt_prev) {
                av_packet_free(&video_pkt_prev);
            }
            video_pkt_prev = video_pkt;
        }

        if (audio_pkt) {
            if (!error) {
                if (!paneo_capture_write_stream(cap->rec_ctx, &cap->rec_audio_stream, audio_pkt)) {
                    error = true;
                }
            }
            av_packet_free(&audio_pkt);
        }
    }

    if (video_pkt_prev) {
        if (!error) {
            video_pkt_prev->duration = 33333;
            if (!paneo_capture_write_stream(cap->rec_ctx, &cap->rec_video_stream, video_pkt_prev)) {
                error = true;
            } else {
                cap->written_video_packets++;
            }
        }
        av_packet_free(&video_pkt_prev);
    }

    if (!error && cap->written_video_packets > 0) {
        if (av_write_trailer(cap->rec_ctx) < 0) {
            error = true;
        }
    }

    avio_close(cap->rec_ctx->pb);
    avformat_free_context(cap->rec_ctx);
    cap->rec_ctx = NULL;

    sc_mutex_lock(&cap->mutex);
    paneo_pkt_queue_clear(&cap->video_queue);
    paneo_pkt_queue_clear(&cap->audio_queue);
    cap->rec_error = error;
    sc_mutex_unlock(&cap->mutex);

    return 0;
}

static void
paneo_capture_request_keyframe(struct paneo_capture *cap) {
    if (!cap->controller) {
        return;
    }
    struct sc_control_msg msg;
    memset(&msg, 0, sizeof(msg));
    msg.type = SC_CONTROL_MSG_TYPE_RESET_VIDEO;
    if (!sc_controller_push_msg(cap->controller, &msg)) {
        LOGW("Paneo capture: could not send RESET_VIDEO");
    }
}

static void
paneo_capture_handle_rec_start(struct paneo_capture *cap, uint64_t req_id,
                               bool include_audio, const char *path) {
    sc_mutex_lock(&cap->mutex);
    if (cap->rec_state != PANEO_REC_IDLE || cap->writer_running) {
        sc_mutex_unlock(&cap->mutex);
        paneo_capture_reply("REC_ERR", req_id, "already_recording");
        return;
    }
    if (!cap->video_opened || !cap->video_params
            || (cap->video_expects_config && !cap->video_config)) {
        sc_mutex_unlock(&cap->mutex);
        paneo_capture_reply("REC_ERR", req_id, "video_not_ready");
        return;
    }

    bool use_audio = include_audio && cap->audio_opened && !cap->audio_disabled
                  && cap->audio_params
                  && (!cap->audio_expects_config || cap->audio_config != NULL);

    const AVOutputFormat *oformat = paneo_find_mp4_muxer();
    if (!oformat) {
        sc_mutex_unlock(&cap->mutex);
        paneo_capture_reply("REC_ERR", req_id, "no_muxer");
        return;
    }

    AVFormatContext *ctx = avformat_alloc_context();
    if (!ctx) {
        sc_mutex_unlock(&cap->mutex);
        paneo_capture_reply("REC_ERR", req_id, "oom");
        return;
    }

    char *file_url = sc_str_concat("file:", path);
    if (!file_url) {
        avformat_free_context(ctx);
        sc_mutex_unlock(&cap->mutex);
        paneo_capture_reply("REC_ERR", req_id, "oom");
        return;
    }

    int ret = avio_open(&ctx->pb, file_url, AVIO_FLAG_WRITE);
    free(file_url);
    if (ret < 0) {
        avformat_free_context(ctx);
        sc_mutex_unlock(&cap->mutex);
        paneo_capture_reply("REC_ERR", req_id, "open_failed");
        return;
    }

    ctx->oformat = oformat;
    av_dict_set(&ctx->metadata, "comment", "Recorded by Paneo", 0);

    AVStream *vstream = avformat_new_stream(ctx, NULL);
    if (!vstream || avcodec_parameters_copy(vstream->codecpar, cap->video_params) < 0) {
        avio_close(ctx->pb);
        avformat_free_context(ctx);
        remove(path);
        sc_mutex_unlock(&cap->mutex);
        paneo_capture_reply("REC_ERR", req_id, "video_stream_failed");
        return;
    }
    if (cap->video_expects_config && cap->video_config && cap->video_config_size > 0) {
        uint8_t *extra = av_malloc(cap->video_config_size);
        if (!extra) {
            avio_close(ctx->pb);
            avformat_free_context(ctx);
            remove(path);
            sc_mutex_unlock(&cap->mutex);
            paneo_capture_reply("REC_ERR", req_id, "oom");
            return;
        }
        memcpy(extra, cap->video_config, cap->video_config_size);
        av_freep(&vstream->codecpar->extradata);
        vstream->codecpar->extradata = extra;
        vstream->codecpar->extradata_size = (int) cap->video_config_size;
    }
    if (cap->screen && cap->screen->orientation != SC_ORIENTATION_0) {
        (void) paneo_capture_set_orientation(vstream, cap->screen->orientation);
    }

    int astream_index = -1;
    if (use_audio) {
        AVStream *astream = avformat_new_stream(ctx, NULL);
        if (astream && avcodec_parameters_copy(astream->codecpar, cap->audio_params) >= 0) {
            if (cap->audio_expects_config && cap->audio_config && cap->audio_config_size > 0) {
                uint8_t *extra = av_malloc(cap->audio_config_size);
                if (extra) {
                    memcpy(extra, cap->audio_config, cap->audio_config_size);
                    av_freep(&astream->codecpar->extradata);
                    astream->codecpar->extradata = extra;
                    astream->codecpar->extradata_size = (int) cap->audio_config_size;
                    astream_index = astream->index;
                }
            } else {
                astream_index = astream->index;
            }
        }
        if (astream_index < 0) {
            use_audio = false;
        }
    }

    if (avformat_write_header(ctx, NULL) < 0) {
        avio_close(ctx->pb);
        avformat_free_context(ctx);
        remove(path);
        sc_mutex_unlock(&cap->mutex);
        paneo_capture_reply("REC_ERR", req_id, "header_failed");
        return;
    }

    cap->rec_ctx = ctx;
    cap->rec_has_audio = use_audio;
    cap->rec_video_stream.index = vstream->index;
    cap->rec_video_stream.last_pts = AV_NOPTS_VALUE;
    cap->rec_audio_stream.index = astream_index;
    cap->rec_audio_stream.last_pts = AV_NOPTS_VALUE;
    cap->rec_req_id = req_id;
    cap->rec_stop_req_id = 0;
    cap->written_video_packets = 0;
    cap->rec_error = false;
    snprintf(cap->rec_filename, sizeof(cap->rec_filename), "%s", path);
    paneo_pts_init(&cap->pts);
    paneo_pkt_queue_clear(&cap->video_queue);
    paneo_pkt_queue_clear(&cap->audio_queue);
    cap->rec_state = PANEO_REC_RECORDING;

    if (!sc_thread_create(&cap->writer_thread, paneo_capture_writer_main,
                          "paneo-recorder", cap)) {
        cap->rec_state = PANEO_REC_IDLE;
        avio_close(ctx->pb);
        avformat_free_context(ctx);
        cap->rec_ctx = NULL;
        remove(path);
        sc_mutex_unlock(&cap->mutex);
        paneo_capture_reply("REC_ERR", req_id, "thread_failed");
        return;
    }
    cap->writer_running = true;
    sc_mutex_unlock(&cap->mutex);

    paneo_capture_request_keyframe(cap);
    paneo_capture_reply("REC_STARTED", req_id, path);
}

static void
paneo_capture_handle_rec_pause(struct paneo_capture *cap, uint64_t req_id) {
    sc_mutex_lock(&cap->mutex);
    if (cap->rec_state != PANEO_REC_RECORDING) {
        sc_mutex_unlock(&cap->mutex);
        paneo_capture_reply("REC_ERR", req_id, "not_recording");
        return;
    }
    cap->rec_state = PANEO_REC_PAUSED;
    paneo_pts_pause(&cap->pts);
    sc_mutex_unlock(&cap->mutex);
    paneo_capture_reply("REC_PAUSED", req_id, NULL);
}

static void
paneo_capture_handle_rec_resume(struct paneo_capture *cap, uint64_t req_id) {
    sc_mutex_lock(&cap->mutex);
    if (cap->rec_state != PANEO_REC_PAUSED) {
        sc_mutex_unlock(&cap->mutex);
        paneo_capture_reply("REC_ERR", req_id, "not_paused");
        return;
    }
    cap->rec_state = PANEO_REC_RECORDING;
    paneo_pts_resume(&cap->pts);
    sc_mutex_unlock(&cap->mutex);
    paneo_capture_request_keyframe(cap);
    paneo_capture_reply("REC_RESUMED", req_id, NULL);
}

static void
paneo_capture_finalize_recording(struct paneo_capture *cap, uint64_t req_id, bool emit_reply) {
    sc_mutex_lock(&cap->mutex);
    if (!cap->writer_running) {
        sc_mutex_unlock(&cap->mutex);
        if (emit_reply) {
            paneo_capture_reply("REC_ERR", req_id, "not_recording");
        }
        return;
    }
    cap->rec_state = PANEO_REC_STOPPING;
    cap->rec_stop_req_id = req_id;
    sc_cond_signal(&cap->cond);
    sc_mutex_unlock(&cap->mutex);

    sc_thread_join(&cap->writer_thread, NULL);

    sc_mutex_lock(&cap->mutex);
    cap->writer_running = false;
    cap->rec_state = PANEO_REC_IDLE;
    bool had_error = cap->rec_error;
    uint64_t frames = cap->written_video_packets;
    char filename[PANEO_CAPTURE_MAX_PATH];
    memcpy(filename, cap->rec_filename, sizeof(filename));
    cap->rec_filename[0] = '\0';
    sc_mutex_unlock(&cap->mutex);

    if (had_error || frames == 0) {
        if (filename[0]) {
            remove(filename);
        }
        if (emit_reply) {
            paneo_capture_reply("REC_ERR", req_id, frames == 0 ? "no_frames" : "write_failed");
        }
    } else if (emit_reply) {
        paneo_capture_reply("REC_STOPPED", req_id, filename);
    }
}

struct paneo_screenshot_job {
    struct sc_screen *screen;
    uint64_t req_id;
    char path[PANEO_CAPTURE_MAX_PATH];
};

static void
paneo_capture_screenshot_on_main(void *userdata) {
    struct paneo_screenshot_job *job = userdata;
    struct sc_screen *screen = job->screen;

    if (!screen || !screen->window_shown || screen->is_icon_active) {
        paneo_capture_reply("SCREENSHOT_ERR", job->req_id, "no_frame");
        free(job);
        return;
    }
    SDL_Texture *src_tex = sc_texture_get(&screen->tex);
    if (!src_tex || !screen->content_size.width || !screen->content_size.height) {
        paneo_capture_reply("SCREENSHOT_ERR", job->req_id, "no_frame");
        free(job);
        return;
    }

    int target_w = (int) screen->content_size.width;
    int target_h = (int) screen->content_size.height;
    SDL_Renderer *renderer = screen->renderer;
    SDL_Texture *target = SDL_CreateTexture(renderer, SDL_PIXELFORMAT_RGBA32,
                                            SDL_TEXTUREACCESS_TARGET,
                                            target_w, target_h);
    if (!target) {
        paneo_capture_reply("SCREENSHOT_ERR", job->req_id, "target_failed");
        free(job);
        return;
    }

    SDL_Texture *prev_target = SDL_GetRenderTarget(renderer);
    bool ok = SDL_SetRenderTarget(renderer, target);
    if (ok) {
        SDL_SetRenderDrawColor(renderer, 0, 0, 0, 255);
        SDL_RenderClear(renderer);

        struct sc_size frame_size = sc_texture_get_frame_size(&screen->tex);
        SDL_FRect srcrect = {0, 0, (float) frame_size.width, (float) frame_size.height};
        SDL_FRect geometry = {0, 0, (float) target_w, (float) target_h};
        enum sc_orientation orientation = screen->orientation;
        if (orientation == SC_ORIENTATION_0) {
            ok = SDL_RenderTexture(renderer, src_tex, &srcrect, &geometry);
        } else {
            unsigned cw_rotation = sc_orientation_get_rotation(orientation);
            double angle = 90.0 * cw_rotation;
            SDL_FRect dst = geometry;
            if (sc_orientation_is_swap(orientation)) {
                dst.x = (geometry.w - geometry.h) / 2.f;
                dst.y = (geometry.h - geometry.w) / 2.f;
                dst.w = geometry.h;
                dst.h = geometry.w;
            }
            SDL_FlipMode flip = sc_orientation_is_mirror(orientation)
                              ? SDL_FLIP_HORIZONTAL : 0;
            ok = SDL_RenderTextureRotated(renderer, src_tex, &srcrect, &dst,
                                          angle, NULL, flip);
        }
    }

    SDL_Surface *surface = ok ? SDL_RenderReadPixels(renderer, NULL) : NULL;
    SDL_SetRenderTarget(renderer, prev_target);
    SDL_DestroyTexture(target);

    if (!surface) {
        paneo_capture_reply("SCREENSHOT_ERR", job->req_id, "read_failed");
        free(job);
        return;
    }

    bool saved = SDL_SaveBMP(surface, job->path);
    SDL_DestroySurface(surface);
    if (saved) {
        paneo_capture_reply("SCREENSHOT_OK", job->req_id, job->path);
    } else {
        remove(job->path);
        paneo_capture_reply("SCREENSHOT_ERR", job->req_id, "save_failed");
    }
    free(job);
}

static void
paneo_capture_handle_screenshot(struct paneo_capture *cap, uint64_t req_id, const char *path) {
    if (!cap->screen) {
        paneo_capture_reply("SCREENSHOT_ERR", req_id, "no_screen");
        return;
    }
    struct paneo_screenshot_job *job = malloc(sizeof(*job));
    if (!job) {
        paneo_capture_reply("SCREENSHOT_ERR", req_id, "oom");
        return;
    }
    job->screen = cap->screen;
    job->req_id = req_id;
    snprintf(job->path, sizeof(job->path), "%s", path);
    if (!sc_run_on_main_thread(paneo_capture_screenshot_on_main, job, false)) {
        free(job);
        paneo_capture_reply("SCREENSHOT_ERR", req_id, "main_thread_stopped");
    }
}

static void
paneo_capture_on_titlebar_action(const char *action, void *userdata) {
    (void) userdata;
    if (action && *action) {
        paneo_capture_reply("UI_ACTION", 0, action);
    }
}

struct paneo_tb_rec_job {
    struct paneo_capture *cap;
    enum paneo_tb_rec_state state;
    uint64_t elapsed_ms;
};

static void
paneo_capture_tb_rec_on_main(void *userdata) {
    struct paneo_tb_rec_job *job = userdata;
    if (job->cap && job->cap->titlebar) {
        paneo_titlebar_set_recording(job->cap->titlebar, job->state, job->elapsed_ms);
    }
    free(job);
}

static void
paneo_capture_handle_tb_rec(struct paneo_capture *cap,
                            enum paneo_tb_rec_state state,
                            uint64_t elapsed_ms) {
    struct paneo_tb_rec_job *job = malloc(sizeof(*job));
    if (!job) {
        return;
    }
    job->cap = cap;
    job->state = state;
    job->elapsed_ms = elapsed_ms;
    if (!sc_run_on_main_thread(paneo_capture_tb_rec_on_main, job, false)) {
        free(job);
    }
}

struct paneo_tb_shot_job {
    struct paneo_capture *cap;
    enum paneo_tb_shot_action action;
};

static void
paneo_capture_tb_shot_on_main(void *userdata) {
    struct paneo_tb_shot_job *job = userdata;
    if (job->cap && job->cap->titlebar) {
        switch (job->action) {
            case PANEO_TB_SHOT_BUSY:
                paneo_titlebar_set_screenshot_busy(job->cap->titlebar, true);
                break;
            case PANEO_TB_SHOT_READY:
                paneo_titlebar_set_screenshot_busy(job->cap->titlebar, false);
                break;
            case PANEO_TB_SHOT_FLASH:
                paneo_titlebar_flash_screenshot_success(job->cap->titlebar);
                break;
        }
    }
    free(job);
}

static void
paneo_capture_handle_tb_shot(struct paneo_capture *cap, enum paneo_tb_shot_action action) {
    struct paneo_tb_shot_job *job = malloc(sizeof(*job));
    if (!job) {
        return;
    }
    job->cap = cap;
    job->action = action;
    if (!sc_run_on_main_thread(paneo_capture_tb_shot_on_main, job, false)) {
        free(job);
    }
}

static void
paneo_capture_dispatch(struct paneo_capture *cap, const char *line) {
    struct paneo_capture_cmd cmd;
    if (!paneo_capture_parse_command(line, &cmd)) {
        return;
    }
    switch (cmd.type) {
        case PANEO_CMD_SCREENSHOT:
            paneo_capture_handle_screenshot(cap, cmd.req_id, cmd.path);
            break;
        case PANEO_CMD_REC_START:
            paneo_capture_handle_rec_start(cap, cmd.req_id, cmd.include_audio, cmd.path);
            break;
        case PANEO_CMD_REC_PAUSE:
            paneo_capture_handle_rec_pause(cap, cmd.req_id);
            break;
        case PANEO_CMD_REC_RESUME:
            paneo_capture_handle_rec_resume(cap, cmd.req_id);
            break;
        case PANEO_CMD_REC_STOP:
            paneo_capture_finalize_recording(cap, cmd.req_id, true);
            break;
        case PANEO_CMD_TB_REC:
            paneo_capture_handle_tb_rec(cap, cmd.tb_rec_state, cmd.tb_elapsed_ms);
            break;
        case PANEO_CMD_TB_SHOT:
            paneo_capture_handle_tb_shot(cap, cmd.tb_shot_action);
            break;
        default:
            break;
    }
}

static int
paneo_capture_control_main(void *data) {
    struct paneo_capture *cap = data;
    char line[PANEO_CAPTURE_MAX_PATH + 128];
    size_t line_len = 0;
    bool discard = false;
    char buf[1024];

    for (;;) {
        sc_mutex_lock(&cap->mutex);
        bool stop = cap->control_stop;
        sc_mutex_unlock(&cap->mutex);
        if (stop) {
            break;
        }

        struct pollfd fds[2];
        fds[0].fd = STDIN_FILENO;
        fds[0].events = POLLIN;
        fds[0].revents = 0;
        fds[1].fd = cap->wakeup_pipe[0];
        fds[1].events = POLLIN;
        fds[1].revents = 0;

        int pr = poll(fds, 2, 250);
        if (pr < 0) {
            if (errno == EINTR) {
                continue;
            }
            break;
        }
        if (pr == 0) {
            continue;
        }
        if (fds[1].revents & POLLIN) {
            char drain[16];
            (void) read(cap->wakeup_pipe[0], drain, sizeof(drain));
            break;
        }
        if (fds[0].revents & (POLLIN | POLLHUP | POLLERR)) {
            ssize_t n = read(STDIN_FILENO, buf, sizeof(buf));
            if (n <= 0) {
                if (n < 0 && errno == EINTR) {
                    continue;
                }
                break;
            }
            for (ssize_t i = 0; i < n; ++i) {
                char c = buf[i];
                if (c == '\n') {
                    if (!discard && line_len > 0) {
                        line[line_len] = '\0';
                        paneo_capture_dispatch(cap, line);
                    }
                    line_len = 0;
                    discard = false;
                } else if (!discard) {
                    if (line_len + 1 < sizeof(line)) {
                        line[line_len++] = c;
                    } else {
                        discard = true;
                    }
                }
            }
        }
    }
    return 0;
}

/* Packet sinks attached to scrcpy's video & audio demuxers */
#define PANEO_DOWNCAST_VIDEO(SINK) container_of(SINK, struct paneo_capture, video_packet_sink)
#define PANEO_DOWNCAST_AUDIO(SINK) container_of(SINK, struct paneo_capture, audio_packet_sink)

static bool
paneo_capture_video_open(struct sc_packet_sink *sink,
                         const AVCodecParameters *params,
                         const struct sc_stream_session *session) {
    struct paneo_capture *cap = PANEO_DOWNCAST_VIDEO(sink);
    sc_mutex_lock(&cap->mutex);
    avcodec_parameters_free(&cap->video_params);
    cap->video_params = avcodec_parameters_alloc();
    if (!cap->video_params || avcodec_parameters_copy(cap->video_params, params) < 0) {
        avcodec_parameters_free(&cap->video_params);
        sc_mutex_unlock(&cap->mutex);
        return false;
    }
    if (session && session->video.width && session->video.height) {
        cap->video_params->width = (int) session->video.width;
        cap->video_params->height = (int) session->video.height;
    }
    cap->video_expects_config = params->codec_id != AV_CODEC_ID_VP8
                             && params->codec_id != AV_CODEC_ID_VP9;
    cap->video_opened = true;
    sc_mutex_unlock(&cap->mutex);
    return true;
}

static enum sc_sink_result
paneo_capture_video_push_session(struct sc_packet_sink *sink,
                                 const struct sc_stream_session *session) {
    struct paneo_capture *cap = PANEO_DOWNCAST_VIDEO(sink);
    sc_mutex_lock(&cap->mutex);
    if (cap->video_params && session && session->video.width && session->video.height) {
        cap->video_params->width = (int) session->video.width;
        cap->video_params->height = (int) session->video.height;
    }
    sc_mutex_unlock(&cap->mutex);
    return SC_SINK_OK;
}

static void
paneo_capture_video_close(struct sc_packet_sink *sink) {
    struct paneo_capture *cap = PANEO_DOWNCAST_VIDEO(sink);
    sc_mutex_lock(&cap->mutex);
    if (cap->writer_running && cap->rec_state != PANEO_REC_STOPPING) {
        cap->rec_state = PANEO_REC_STOPPING;
        sc_cond_signal(&cap->cond);
    }
    sc_mutex_unlock(&cap->mutex);
}

static enum sc_sink_result
paneo_capture_video_push(struct sc_packet_sink *sink, const AVPacket *packet) {
    struct paneo_capture *cap = PANEO_DOWNCAST_VIDEO(sink);
    sc_mutex_lock(&cap->mutex);

    if (packet->pts == AV_NOPTS_VALUE) {
        uint8_t *copy = malloc((size_t) packet->size);
        if (copy) {
            memcpy(copy, packet->data, (size_t) packet->size);
            free(cap->video_config);
            cap->video_config = copy;
            cap->video_config_size = (size_t) packet->size;
        }
        sc_mutex_unlock(&cap->mutex);
        return SC_SINK_OK;
    }

    if (cap->rec_state == PANEO_REC_RECORDING && cap->writer_running) {
        bool is_key = (packet->flags & AV_PKT_FLAG_KEY) != 0;
        int64_t out_pts = 0;
        if (paneo_pts_video(&cap->pts, packet->pts, is_key, &out_pts)) {
            AVPacket *rec = av_packet_alloc();
            if (rec && av_packet_ref(rec, packet) == 0) {
                rec->pts = out_pts;
                rec->dts = out_pts;
                rec->stream_index = cap->rec_video_stream.index;
                if (sc_vecdeque_push(&cap->video_queue, rec)) {
                    sc_cond_signal(&cap->cond);
                } else {
                    av_packet_free(&rec);
                }
            } else if (rec) {
                av_packet_free(&rec);
            }
        }
    }

    sc_mutex_unlock(&cap->mutex);
    return SC_SINK_OK;
}

static bool
paneo_capture_audio_open(struct sc_packet_sink *sink,
                         const AVCodecParameters *params,
                         const struct sc_stream_session *session) {
    (void) session;
    struct paneo_capture *cap = PANEO_DOWNCAST_AUDIO(sink);
    sc_mutex_lock(&cap->mutex);
    avcodec_parameters_free(&cap->audio_params);
    cap->audio_params = avcodec_parameters_alloc();
    if (!cap->audio_params || avcodec_parameters_copy(cap->audio_params, params) < 0) {
        avcodec_parameters_free(&cap->audio_params);
        sc_mutex_unlock(&cap->mutex);
        return false;
    }
    cap->audio_expects_config = params->codec_id != AV_CODEC_ID_PCM_S16LE;
    cap->audio_opened = true;
    sc_mutex_unlock(&cap->mutex);
    return true;
}

static void
paneo_capture_audio_close(struct sc_packet_sink *sink) {
    (void) sink;
}

static void
paneo_capture_audio_disable(struct sc_packet_sink *sink) {
    struct paneo_capture *cap = PANEO_DOWNCAST_AUDIO(sink);
    sc_mutex_lock(&cap->mutex);
    cap->audio_disabled = true;
    sc_mutex_unlock(&cap->mutex);
}

static enum sc_sink_result
paneo_capture_audio_push(struct sc_packet_sink *sink, const AVPacket *packet) {
    struct paneo_capture *cap = PANEO_DOWNCAST_AUDIO(sink);
    sc_mutex_lock(&cap->mutex);

    if (packet->pts == AV_NOPTS_VALUE) {
        uint8_t *copy = malloc((size_t) packet->size);
        if (copy) {
            memcpy(copy, packet->data, (size_t) packet->size);
            free(cap->audio_config);
            cap->audio_config = copy;
            cap->audio_config_size = (size_t) packet->size;
        }
        sc_mutex_unlock(&cap->mutex);
        return SC_SINK_OK;
    }

    if (cap->rec_state == PANEO_REC_RECORDING && cap->writer_running && cap->rec_has_audio) {
        int64_t out_pts = 0;
        if (paneo_pts_audio(&cap->pts, packet->pts, &out_pts)) {
            AVPacket *rec = av_packet_alloc();
            if (rec && av_packet_ref(rec, packet) == 0) {
                rec->pts = out_pts;
                rec->dts = out_pts;
                rec->stream_index = cap->rec_audio_stream.index;
                if (sc_vecdeque_push(&cap->audio_queue, rec)) {
                    sc_cond_signal(&cap->cond);
                } else {
                    av_packet_free(&rec);
                }
            } else if (rec) {
                av_packet_free(&rec);
            }
        }
    }

    sc_mutex_unlock(&cap->mutex);
    return SC_SINK_OK;
}

static bool
paneo_capture_init(struct paneo_capture *cap, struct sc_screen *screen,
                   struct sc_controller *controller) {
    memset(cap, 0, sizeof(*cap));
    cap->wakeup_pipe[0] = -1;
    cap->wakeup_pipe[1] = -1;

    const char *env = getenv("PANEO_CAPTURE_STDIN");
    if (!env || strcmp(env, "1") != 0 || !screen) {
        return true;
    }

    if (!sc_mutex_init(&cap->mutex)) {
        return false;
    }
    if (!sc_cond_init(&cap->cond)) {
        sc_mutex_destroy(&cap->mutex);
        return false;
    }
    if (pipe(cap->wakeup_pipe) != 0) {
        sc_cond_destroy(&cap->cond);
        sc_mutex_destroy(&cap->mutex);
        return false;
    }
    (void) fcntl(cap->wakeup_pipe[0], F_SETFD, FD_CLOEXEC);
    (void) fcntl(cap->wakeup_pipe[1], F_SETFD, FD_CLOEXEC);

    sc_vecdeque_init(&cap->video_queue);
    sc_vecdeque_init(&cap->audio_queue);

    cap->enabled = true;
    cap->screen = screen;
    cap->controller = controller;

    static const struct sc_packet_sink_ops video_ops = {
        .open = paneo_capture_video_open,
        .close = paneo_capture_video_close,
        .push = paneo_capture_video_push,
        .push_session = paneo_capture_video_push_session,
    };
    cap->video_packet_sink.ops = &video_ops;

    static const struct sc_packet_sink_ops audio_ops = {
        .open = paneo_capture_audio_open,
        .close = paneo_capture_audio_close,
        .push = paneo_capture_audio_push,
        .disable = paneo_capture_audio_disable,
    };
    cap->audio_packet_sink.ops = &audio_ops;

    cap->titlebar = paneo_titlebar_create(screen->window,
                                          paneo_capture_on_titlebar_action, cap);

    return true;
}

static void
paneo_capture_start(struct paneo_capture *cap) {
    if (!cap->enabled || cap->control_running) {
        return;
    }
    if (sc_thread_create(&cap->control_thread, paneo_capture_control_main,
                         "paneo-control", cap)) {
        cap->control_running = true;
    }
}

static void
paneo_capture_stop_control(struct paneo_capture *cap) {
    if (!cap->enabled) {
        return;
    }
    if (cap->control_running) {
        sc_mutex_lock(&cap->mutex);
        cap->control_stop = true;
        sc_mutex_unlock(&cap->mutex);
        char b = 'x';
        (void) write(cap->wakeup_pipe[1], &b, 1);
        sc_thread_join(&cap->control_thread, NULL);
        cap->control_running = false;
    }
    /* If a recording is still open when the window closes, finalize it cleanly and report. */
    if (cap->writer_running) {
        paneo_capture_finalize_recording(cap, cap->rec_req_id, true);
    }
    if (cap->titlebar) {
        paneo_titlebar_destroy(cap->titlebar);
        cap->titlebar = NULL;
    }
}

static void
paneo_capture_destroy(struct paneo_capture *cap) {
    if (!cap->enabled) {
        return;
    }
    paneo_capture_stop_control(cap);
    if (cap->titlebar) {
        paneo_titlebar_destroy(cap->titlebar);
        cap->titlebar = NULL;
    }
    paneo_pkt_queue_clear(&cap->video_queue);
    paneo_pkt_queue_clear(&cap->audio_queue);
    sc_vecdeque_destroy(&cap->video_queue);
    sc_vecdeque_destroy(&cap->audio_queue);
    avcodec_parameters_free(&cap->video_params);
    avcodec_parameters_free(&cap->audio_params);
    free(cap->video_config);
    free(cap->audio_config);
    if (cap->wakeup_pipe[0] >= 0) {
        close(cap->wakeup_pipe[0]);
    }
    if (cap->wakeup_pipe[1] >= 0) {
        close(cap->wakeup_pipe[1]);
    }
    sc_cond_destroy(&cap->cond);
    sc_mutex_destroy(&cap->mutex);
    cap->enabled = false;
}

#endif /* PANEO_CAPTURE_TEST_ONLY */
#endif /* PANEO_CAPTURE_H */
