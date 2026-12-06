#define PANEO_CAPTURE_TEST_ONLY
#include "paneo_capture.h"

#include <assert.h>
#include <stdio.h>
#include <string.h>

static void test_command_parsing(void) {
    struct paneo_capture_cmd cmd;

    assert(paneo_capture_parse_command("SCREENSHOT 42 /tmp/Paneo Capture 1.bmp\n", &cmd));
    assert(cmd.type == PANEO_CMD_SCREENSHOT);
    assert(cmd.req_id == 42);
    assert(strcmp(cmd.path, "/tmp/Paneo Capture 1.bmp") == 0);

    assert(paneo_capture_parse_command("REC_START 7 1 /Users/test/Movies/Paneo 2026.mp4\r\n", &cmd));
    assert(cmd.type == PANEO_CMD_REC_START);
    assert(cmd.req_id == 7);
    assert(cmd.include_audio == true);
    assert(strcmp(cmd.path, "/Users/test/Movies/Paneo 2026.mp4") == 0);

    assert(paneo_capture_parse_command("REC_START 8 0 /tmp/silent.mp4", &cmd));
    assert(cmd.type == PANEO_CMD_REC_START);
    assert(cmd.req_id == 8);
    assert(cmd.include_audio == false);

    assert(paneo_capture_parse_command("REC_PAUSE 9\n", &cmd));
    assert(cmd.type == PANEO_CMD_REC_PAUSE);
    assert(cmd.req_id == 9);

    assert(paneo_capture_parse_command("REC_RESUME 10", &cmd));
    assert(cmd.type == PANEO_CMD_REC_RESUME);
    assert(cmd.req_id == 10);

    assert(paneo_capture_parse_command("REC_STOP 11", &cmd));
    assert(cmd.type == PANEO_CMD_REC_STOP);
    assert(cmd.req_id == 11);

    /* Reject malformed commands */
    assert(!paneo_capture_parse_command("", &cmd));
    assert(!paneo_capture_parse_command("SCREENSHOT 1", &cmd));
    assert(!paneo_capture_parse_command("SCREENSHOT abc /tmp/a.bmp", &cmd));
    assert(!paneo_capture_parse_command("REC_START 1 2 /tmp/a.mp4", &cmd));
    assert(!paneo_capture_parse_command("REC_PAUSE 1 extra", &cmd));
    assert(!paneo_capture_parse_command("UNKNOWN 1", &cmd));
}

static void test_pts_continuity_across_pauses(void) {
    struct paneo_pts_tracker t;
    paneo_pts_init(&t);
    int64_t pts = -1;

    /* Ignore non-keyframes and audio before initial keyframe */
    assert(!paneo_pts_video(&t, 9000000, false, &pts));
    assert(!paneo_pts_audio(&t, 9500000, &pts));

    /* First keyframe starts at 0 */
    assert(paneo_pts_video(&t, 10000000, true, &pts));
    assert(pts == 0);

    /* Reject audio predating initial keyframe */
    assert(!paneo_pts_audio(&t, 9999999, &pts));
    assert(paneo_pts_audio(&t, 10010000, &pts));
    assert(pts == 10000);

    /* Normal frames (~33.333ms cadence) */
    assert(paneo_pts_video(&t, 10033333, false, &pts));
    assert(pts == 33333);
    assert(paneo_pts_video(&t, 10066666, false, &pts));
    assert(pts == 66666);

    /* Pause for 10 seconds */
    paneo_pts_pause(&t);
    assert(!paneo_pts_video(&t, 15000000, true, &pts));
    assert(!paneo_pts_audio(&t, 15000000, &pts));

    /* Resume: must wait for next keyframe */
    paneo_pts_resume(&t);
    assert(!paneo_pts_video(&t, 20050000, false, &pts));
    assert(!paneo_pts_audio(&t, 20050000, &pts));

    /* Resumed keyframe bridges smoothly by ~33333us instead of jumping 10s */
    assert(paneo_pts_video(&t, 20066666, true, &pts));
    assert(pts == 66666 + 33333);

    /* Audio before resumed keyframe rejected; audio after aligns cleanly */
    assert(!paneo_pts_audio(&t, 20060000, &pts));
    assert(paneo_pts_audio(&t, 20076666, &pts));
    assert(pts == 66666 + 33333 + 10000);

    /* Second pause and resume */
    assert(paneo_pts_video(&t, 20100000, false, &pts));
    assert(pts == 66666 + 33333 + 33334);
    paneo_pts_pause(&t);
    paneo_pts_resume(&t);
    assert(paneo_pts_video(&t, 30100000, true, &pts));
    assert(pts == 66666 + 33333 + 33334 + 33334);
}

int main(void) {
    test_command_parsing();
    test_pts_continuity_across_pauses();
    puts("test_capture: all passed");
    return 0;
}
