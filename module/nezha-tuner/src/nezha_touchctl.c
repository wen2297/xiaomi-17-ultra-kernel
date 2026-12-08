/*
 * nezha_touchctl.c — Xiaomi SM8850 (Xiaomi 17 Ultra / nezha) Touch Sampling &
 * Responsiveness Controller via /dev/xiaomi-touch TOUCH_IOC_COMMON_DATA ioctl.
 *
 * Verified against Xiaomi SM8850 power-mode.cpp & TouchReportRateService.kt:
 *   - MODE_GAME_MODE          (0): enables hardware Game Mode register pipeline
 *   - MODE_ACTIVE_MODE_V1     (1): keeps IC in active scan (no idle scan drop)
 *   - MODE_UP_THRESHOLD       (2): touch follow responsiveness (跟手性)
 *   - MODE_TOLERANCE          (3): touch jitter tolerance / precision
 *   - MODE_AIM_SENSITIVITY    (4): aiming responsiveness
 *   - MODE_TAP_STABILITY      (5): rapid tap stability
 *   - MODE_REPORT_RATE        (9): hardware report / sampling rate mode
 *   - MODE_ACTIVE_MODE_SM8850 (202): SM8850 high touch report rate lock
 *
 * Usage:
 *   nezha_touchctl game    -> Enable high touch sampling rate & responsiveness
 *   nezha_touchctl daily   -> Restore default low-power idle scan
 *   nezha_touchctl status  -> Print live hardware touch register values
 */

#include <errno.h>
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/ioctl.h>
#include <unistd.h>

#define TOUCH_DEV_PATH "/dev/xiaomi-touch"
#define TOUCH_MAGIC 0x54
#define TOUCH_ID 0

#define CMD_DATA_BUF_SIZE 256
#define COMMON_DATA_CMD 0
#define SELECT_TOUCH_ID 3

#define SET_CUR_VALUE 0
#define GET_CUR_VALUE 1
#define GET_DEF_VALUE 2
#define GET_MIN_VALUE 3
#define GET_MAX_VALUE 4
#define RESET_MODE 5

#define MODE_GAME_MODE 0
#define MODE_ACTIVE_MODE_V1 1
#define MODE_UP_THRESHOLD 2
#define MODE_TOLERANCE 3
#define MODE_AIM_SENSITIVITY 4
#define MODE_TAP_STABILITY 5
#define MODE_REPORT_RATE 9
#define MODE_ACTIVE_MODE_SM8850 202

typedef struct {
    int8_t   touch_id;
    uint8_t  cmd;
    uint16_t mode;
    uint16_t data_len;
    int32_t  data_buf[CMD_DATA_BUF_SIZE];
} touch_data_t;

#define TOUCH_IOC_COMMON_DATA _IOW(TOUCH_MAGIC, COMMON_DATA_CMD, touch_data_t)
#define TOUCH_IOC_SELECT_TOUCH_ID _IOW(TOUCH_MAGIC, SELECT_TOUCH_ID, int)

static int touch_set_mode(int fd, uint16_t mode, int32_t value) {
    touch_data_t data;
    memset(&data, 0, sizeof(data));
    data.touch_id = TOUCH_ID;
    data.cmd = SET_CUR_VALUE;
    data.mode = mode;
    data.data_len = 1;
    data.data_buf[0] = value;

    if (ioctl(fd, TOUCH_IOC_COMMON_DATA, &data) < 0) {
        return -errno;
    }
    return 0;
}

static int touch_get_value(int fd, uint8_t cmd, uint16_t mode, int32_t *out_val) {
    touch_data_t data;
    memset(&data, 0, sizeof(data));
    data.touch_id = TOUCH_ID;
    data.cmd = cmd;
    data.mode = mode;
    data.data_len = 1;

    if (ioctl(fd, TOUCH_IOC_COMMON_DATA, &data) < 0) {
        return -errno;
    }
    if (out_val) {
        *out_val = data.data_buf[0];
    }
    return 0;
}

static int touch_reset_mode(int fd, uint16_t mode) {
    touch_data_t data;
    memset(&data, 0, sizeof(data));
    data.touch_id = TOUCH_ID;
    data.cmd = RESET_MODE;
    data.mode = mode;
    data.data_len = 1;
    data.data_buf[0] = 0;

    if (ioctl(fd, TOUCH_IOC_COMMON_DATA, &data) < 0) {
        return -errno;
    }
    return 0;
}

static int32_t query_clamped_max(int fd, uint16_t mode, int32_t fallback, int32_t lo, int32_t hi) {
    int32_t max_val = 0;
    if (touch_get_value(fd, GET_MAX_VALUE, mode, &max_val) == 0 &&
        max_val >= lo && max_val <= hi) {
        return max_val;
    }
    return fallback;
}

static int apply_game_mode(int fd) {
    int rc = 0;
    /* Enable Game Mode first so touch IC applies mode registers */
    if (touch_set_mode(fd, MODE_GAME_MODE, 1) < 0)
        rc = 1;

    /* SM8850 high touch report rate lock + active scan lock */
    (void)touch_set_mode(fd, MODE_ACTIVE_MODE_SM8850, 1);
    (void)touch_set_mode(fd, MODE_ACTIVE_MODE_V1, 1);

    /* Query hardware max report rate / responsiveness dynamically where supported */
    int32_t rr_max = query_clamped_max(fd, MODE_REPORT_RATE, 0, 1, 1000);
    if (rr_max > 0) {
        (void)touch_set_mode(fd, MODE_REPORT_RATE, rr_max);
    }

    int32_t up_max  = query_clamped_max(fd, MODE_UP_THRESHOLD, 4, 1, 10);
    int32_t aim_max = query_clamped_max(fd, MODE_AIM_SENSITIVITY, 4, 1, 10);
    int32_t tap_max = query_clamped_max(fd, MODE_TAP_STABILITY, 4, 1, 10);

    (void)touch_set_mode(fd, MODE_UP_THRESHOLD, up_max);
    (void)touch_set_mode(fd, MODE_TOLERANCE, 1);
    (void)touch_set_mode(fd, MODE_AIM_SENSITIVITY, aim_max);
    (void)touch_set_mode(fd, MODE_TAP_STABILITY, tap_max);
    return rc;
}

static int apply_daily_mode(int fd) {
    int rc = 0;
    /* Release high-rate active locks first, reset registers, then exit Game Mode */
    (void)touch_set_mode(fd, MODE_ACTIVE_MODE_SM8850, 0);
    (void)touch_set_mode(fd, MODE_ACTIVE_MODE_V1, 0);
    (void)touch_reset_mode(fd, MODE_REPORT_RATE);
    (void)touch_reset_mode(fd, MODE_UP_THRESHOLD);
    (void)touch_reset_mode(fd, MODE_TOLERANCE);
    (void)touch_reset_mode(fd, MODE_AIM_SENSITIVITY);
    (void)touch_reset_mode(fd, MODE_TAP_STABILITY);
    if (touch_set_mode(fd, MODE_GAME_MODE, 0) < 0)
        rc = 1;
    return rc;
}

static int print_status(int fd) {
    const struct {
        const char *name;
        uint16_t mode;
    } modes[] = {
        {"game_mode",          MODE_GAME_MODE},
        {"active_mode_v1",     MODE_ACTIVE_MODE_V1},
        {"active_mode_sm8850", MODE_ACTIVE_MODE_SM8850},
        {"report_rate",        MODE_REPORT_RATE},
        {"up_threshold",       MODE_UP_THRESHOLD},
        {"tolerance",          MODE_TOLERANCE},
        {"aim_sensitivity",    MODE_AIM_SENSITIVITY},
        {"tap_stability",      MODE_TAP_STABILITY},
    };
    for (size_t i = 0; i < sizeof(modes) / sizeof(modes[0]); i++) {
        int32_t cur = -1, maxv = -1;
        int rc_cur = touch_get_value(fd, GET_CUR_VALUE, modes[i].mode, &cur);
        int rc_max = touch_get_value(fd, GET_MAX_VALUE, modes[i].mode, &maxv);
        if (rc_cur == 0 && rc_max == 0) {
            printf("touch.%s=%d (max=%d)\n", modes[i].name, cur, maxv);
        } else if (rc_cur == 0) {
            printf("touch.%s=%d\n", modes[i].name, cur);
        } else {
            printf("touch.%s=n/a\n", modes[i].name);
        }
    }
    return 0;
}

int main(int argc, char **argv) {
    if (argc < 2) {
        fprintf(stderr, "Usage: %s <game|daily|status>\n", argv[0]);
        return 2;
    }

    int fd = open(TOUCH_DEV_PATH, O_RDWR | O_CLOEXEC);
    if (fd < 0) {
        fprintf(stderr, "nezha_touchctl: cannot open %s: %s\n",
                TOUCH_DEV_PATH, strerror(errno));
        return 1;
    }

    int touch_id = TOUCH_ID;
    (void)ioctl(fd, TOUCH_IOC_SELECT_TOUCH_ID, touch_id);

    int rc = 0;
    if (strcmp(argv[1], "game") == 0) {
        rc = apply_game_mode(fd);
    } else if (strcmp(argv[1], "daily") == 0) {
        rc = apply_daily_mode(fd);
    } else if (strcmp(argv[1], "status") == 0) {
        rc = print_status(fd);
    } else {
        fprintf(stderr, "nezha_touchctl: unknown mode '%s' (use game|daily|status)\n", argv[1]);
        close(fd);
        return 2;
    }

    close(fd);
    return rc;
}
