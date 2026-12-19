/*
 * nezha_touchctl.c — Xiaomi 17 Ultra (nezha / SM8850) Touch Controller
 * Calibrated directly against MiCode nezha-w-oss vendor_xiaomi_proprietary_touch-driver:
 *   - xiaomi/xiaomi_touch_type_common.h
 *   - xiaomi/xiaomi_touch_operations.c  (IOCTL_MAGIC_NUMBER = 'T')
 *   - xiaomi/xiaomi_touch_mode.c        (DATA_MODE_0..9)
 *   - p2/syna_xiaomi_driver.c           (Synaptics TCM SPI on nezha-sm8850-touch.dtsi)
 *
 * Verified enum common_data_cmd:
 *   SET_CUR_VALUE=0, GET_CUR_VALUE=1, GET_DEF_VALUE=2, GET_MIN_VALUE=3,
 *   GET_MAX_VALUE=4, GET_MODE_VALUE=5, RESET_MODE=6
 *
 * Verified DATA_MODE mappings on nezha (Synaptics TCM):
 *   DATA_MODE_0    (0)    : Touch Game Mode Switch
 *   DATA_MODE_1    (1)    : Active Mode
 *   DATA_MODE_2    (2)    : Finger Hysteresis (up_threshold / 跟手性)
 *   DATA_MODE_3    (3)    : Tolerance
 *   DATA_MODE_4    (4)    : Aim Sensitivity (靈敏度)
 *   DATA_MODE_5    (5)    : Tap Stability (連點穩定度)
 *   DATA_MODE_7    (7)    : Edge Filter (邊緣防誤觸過濾)
 *   DATA_MODE_9    (9)    : Report Rate Mode
 *   DATA_MODE_202  (202)  : SM8850 Active High Report Rate Lock
 *   DATA_MODE_1013 (1013) : Synaptics syna_set_report_rate (60/68/120/135/240/300 Hz)
 *   DATA_MODE_1088 (1088) : Synaptics SET_DYNAMIC_REPORT_RATE
 *   DATA_MODE_1094 (1094) : Synaptics SET_THP_GLOVE_STATUS (濕手/薄手套高靈敏度)
 *
 * Usage:
 *   nezha_touchctl game
 *   nezha_touchctl daily
 *   nezha_touchctl rate <auto|300|eco>
 *   nezha_touchctl wet <0|1>
 *   nezha_touchctl edge <0|1|2|3>
 *   nezha_touchctl status
 */

#include <errno.h>
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <unistd.h>

#define TOUCH_DEV_PATH "/dev/xiaomi-touch"
#define TOUCH_MAGIC    'T'
#define TOUCH_ID       0

#define CMD_DATA_BUF_SIZE 256

/* enum ioctl_cmd from xiaomi_touch_type_common.h */
#define COMMON_DATA_CMD 0
#define SELECT_TOUCH_ID 3

/* enum common_data_cmd from xiaomi_touch_type_common.h (RESET_MODE = 6!) */
#define SET_CUR_VALUE  0
#define GET_CUR_VALUE  1
#define GET_DEF_VALUE  2
#define GET_MIN_VALUE  3
#define GET_MAX_VALUE  4
#define GET_MODE_VALUE 5
#define RESET_MODE     6

/* Verified common_data_mode values on nezha-w-oss */
#define DATA_MODE_GAME_MODE           0
#define DATA_MODE_ACTIVE_MODE         1
#define DATA_MODE_UP_THRESHOLD        2
#define DATA_MODE_TOLERANCE           3
#define DATA_MODE_AIM_SENSITIVITY     4
#define DATA_MODE_TAP_STABILITY       5
#define DATA_MODE_EDGE_FILTER         7
#define DATA_MODE_REPORT_RATE         9
#define DATA_MODE_ACTIVE_SM8850       202
#define DATA_MODE_SYNA_REPORT_RATE    1013
#define DATA_MODE_SYNA_DYN_RATE       1088
#define DATA_MODE_SYNA_GLOVE_STATUS   1094

/*
 * Verified against MiCode nezha-w-oss xiaomi_touch_type_common.h & xiaomi_touch_operations.c:
 * 1) xiaomi_touch_dev_ioctl() checks _IOC_TYPE=='T', _IOC_NR, and _IOC_SIZE only;
 *    _IOWR accurately reflects copy_from_user + copy_to_user for GET_* commands.
 * 2) common_data_t uses natural alignment (no __attribute__((packed)), 1032 bytes).
 * 3) SELECT_TOUCH_ID passes touch_id directly as integer in unsigned long arg (not pointer).
 */
typedef struct {
    int8_t   touch_id;
    uint8_t  cmd;
    uint16_t mode;
    uint16_t data_len;
    int32_t  data_buf[CMD_DATA_BUF_SIZE];
} common_data_t;

#define TOUCH_IOC_COMMON_DATA     _IOWR(TOUCH_MAGIC, COMMON_DATA_CMD, common_data_t)
#define TOUCH_IOC_SELECT_TOUCH_ID _IOW(TOUCH_MAGIC, SELECT_TOUCH_ID, int)

static int touch_set_mode(int fd, uint16_t mode, int32_t value) {
    common_data_t data;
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
    common_data_t data;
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
    common_data_t data;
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

static int apply_rate_mode(int fd, const char *mode) {
    if (strcmp(mode, "300") == 0) {
        (void)touch_set_mode(fd, DATA_MODE_ACTIVE_SM8850, 1);
        (void)touch_set_mode(fd, DATA_MODE_SYNA_DYN_RATE, 0);
        (void)touch_set_mode(fd, DATA_MODE_SYNA_REPORT_RATE, 300);
        int32_t rr_max = query_clamped_max(fd, DATA_MODE_REPORT_RATE, 0, 1, 1000);
        if (rr_max > 0) {
            (void)touch_set_mode(fd, DATA_MODE_REPORT_RATE, rr_max);
        }
        return 0;
    }
    if (strcmp(mode, "eco") == 0) {
        (void)touch_set_mode(fd, DATA_MODE_ACTIVE_SM8850, 0);
        (void)touch_set_mode(fd, DATA_MODE_SYNA_DYN_RATE, 1);
        (void)touch_set_mode(fd, DATA_MODE_SYNA_REPORT_RATE, 120);
        (void)touch_reset_mode(fd, DATA_MODE_REPORT_RATE);
        return 0;
    }
    if (strcmp(mode, "auto") == 0) {
        /* auto: restore dynamic hardware report rate */
        (void)touch_set_mode(fd, DATA_MODE_ACTIVE_SM8850, 0);
        (void)touch_set_mode(fd, DATA_MODE_SYNA_DYN_RATE, 1);
        (void)touch_reset_mode(fd, DATA_MODE_REPORT_RATE);
        return 0;
    }
    fprintf(stderr, "nezha_touchctl: invalid rate mode '%s' (expected auto|300|eco)\n", mode);
    return 2;
}

static int parse_strict_int(const char *s, int *out_val) {
    if (!s || *s == '\0') {
        return -1;
    }
    errno = 0;
    char *end = NULL;
    long v = strtol(s, &end, 10);
    if (errno != 0 || end == s || *end != '\0' || v < INT32_MIN || v > INT32_MAX) {
        return -1;
    }
    *out_val = (int)v;
    return 0;
}

static int apply_game_mode(int fd) {
    int rc = 0;
    if (touch_set_mode(fd, DATA_MODE_GAME_MODE, 1) < 0) {
        rc = 1;
    }
    (void)touch_set_mode(fd, DATA_MODE_ACTIVE_MODE, 1);
    (void)apply_rate_mode(fd, "300");

    int32_t up_max  = query_clamped_max(fd, DATA_MODE_UP_THRESHOLD, 4, 1, 10);
    int32_t aim_max = query_clamped_max(fd, DATA_MODE_AIM_SENSITIVITY, 4, 1, 10);
    int32_t tap_max = query_clamped_max(fd, DATA_MODE_TAP_STABILITY, 4, 1, 10);

    (void)touch_set_mode(fd, DATA_MODE_UP_THRESHOLD, up_max);
    (void)touch_set_mode(fd, DATA_MODE_TOLERANCE, 1);
    (void)touch_set_mode(fd, DATA_MODE_AIM_SENSITIVITY, aim_max);
    (void)touch_set_mode(fd, DATA_MODE_TAP_STABILITY, tap_max);
    return rc;
}

static int apply_daily_mode(int fd) {
    int rc = 0;
    (void)apply_rate_mode(fd, "auto");
    (void)touch_set_mode(fd, DATA_MODE_ACTIVE_MODE, 0);
    (void)touch_reset_mode(fd, DATA_MODE_UP_THRESHOLD);
    (void)touch_reset_mode(fd, DATA_MODE_TOLERANCE);
    (void)touch_reset_mode(fd, DATA_MODE_AIM_SENSITIVITY);
    (void)touch_reset_mode(fd, DATA_MODE_TAP_STABILITY);
    if (touch_set_mode(fd, DATA_MODE_GAME_MODE, 0) < 0) {
        rc = 1;
    }
    return rc;
}

static int print_status(int fd) {
    const struct {
        const char *name;
        uint16_t mode;
    } modes[] = {
        {"game_mode",       DATA_MODE_GAME_MODE},
        {"active_mode",     DATA_MODE_ACTIVE_MODE},
        {"active_sm8850",   DATA_MODE_ACTIVE_SM8850},
        {"report_rate",     DATA_MODE_REPORT_RATE},
        {"up_threshold",    DATA_MODE_UP_THRESHOLD},
        {"tolerance",       DATA_MODE_TOLERANCE},
        {"aim_sensitivity", DATA_MODE_AIM_SENSITIVITY},
        {"tap_stability",   DATA_MODE_TAP_STABILITY},
        {"edge_filter",     DATA_MODE_EDGE_FILTER},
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
        fprintf(stderr, "Usage: %s <game|daily|rate <auto|300|eco>|wet <0|1>|edge <0..3>|status>\n", argv[0]);
        return 2;
    }

    int fd = open(TOUCH_DEV_PATH, O_RDWR | O_CLOEXEC);
    if (fd < 0) {
        fprintf(stderr, "nezha_touchctl: cannot open %s: %s\n", TOUCH_DEV_PATH, strerror(errno));
        return 1;
    }

    unsigned long touch_id = TOUCH_ID;
    (void)ioctl(fd, TOUCH_IOC_SELECT_TOUCH_ID, touch_id);

    int rc = 0;
    if (strcmp(argv[1], "game") == 0) {
        rc = apply_game_mode(fd);
    } else if (strcmp(argv[1], "daily") == 0) {
        rc = apply_daily_mode(fd);
    } else if (strcmp(argv[1], "rate") == 0 && argc >= 3) {
        rc = apply_rate_mode(fd, argv[2]);
    } else if (strcmp(argv[1], "wet") == 0 && argc >= 3) {
        int val = 0;
        if (parse_strict_int(argv[2], &val) < 0 || (val != 0 && val != 1)) {
            fprintf(stderr, "nezha_touchctl: invalid wet value '%s' (expected 0 or 1)\n", argv[2]);
            close(fd);
            return 2;
        }
        rc = (touch_set_mode(fd, DATA_MODE_SYNA_GLOVE_STATUS, val) < 0) ? 1 : 0;
    } else if (strcmp(argv[1], "edge") == 0 && argc >= 3) {
        int lvl = 0;
        if (parse_strict_int(argv[2], &lvl) < 0 || lvl < 0) {
            fprintf(stderr, "nezha_touchctl: invalid edge value '%s' (expected non-negative integer)\n", argv[2]);
            close(fd);
            return 2;
        }
        int32_t edge_max = query_clamped_max(fd, DATA_MODE_EDGE_FILTER, 3, 1, 10);
        if (lvl > edge_max) lvl = edge_max;
        rc = (touch_set_mode(fd, DATA_MODE_EDGE_FILTER, lvl) < 0) ? 1 : 0;
    } else if (strcmp(argv[1], "status") == 0) {
        rc = print_status(fd);
    } else {
        fprintf(stderr, "nezha_touchctl: invalid command '%s'\n", argv[1]);
        close(fd);
        return 2;
    }

    close(fd);
    return rc;
}
