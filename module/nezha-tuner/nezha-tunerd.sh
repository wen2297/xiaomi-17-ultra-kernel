#!/system/bin/sh
# Nezha SM8850 Adaptive Dual-Mode Kernel Tuner Daemon
# Pure POSIX /system/bin/sh (Android mksh compatible)
#
# Profiles:
#   - daily: Power-saving for video playback, social apps, and standby
#   - game : High touch sampling rate, touch responsiveness (跟手性),
#            SM8850 WALT/UClamp frame pacing, ADIOS low-latency I/O,
#            and BBR+FQ low-jitter anti-bufferbloat networking

MODDIR="${0%/*}"
CFG_DIR="/data/adb/nezha_tuner"
MODE_FILE="$CFG_DIR/mode"
GAMES_FILE="$CFG_DIR/games.list"
STATUS_FILE="$CFG_DIR/status.log"
PID_FILE="$CFG_DIR/daemon.pid"
TOUCHCTL="$MODDIR/bin/nezha_touchctl"

mkdir -p "$CFG_DIR"
echo $$ > "$PID_FILE"

[ -f "$MODE_FILE" ] || echo "auto" > "$MODE_FILE"
[ -f "$GAMES_FILE" ] || cp -f "$MODDIR/games.list" "$GAMES_FILE" 2>/dev/null

# Safe sysfs/procfs writer
w() {
    if [ -e "$1" ]; then
        chmod 0644 "$1" 2>/dev/null || true
        printf '%s\n' "$2" > "$1" 2>/dev/null || true
    fi
}

log_status() {
    NOW="$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null || echo 'unknown')"
    {
        echo "updated=$NOW"
        echo "config_mode=$1"
        echo "active_profile=$2"
        echo "reason=$3"
        echo "tcp_cong=$(cat /proc/sys/net/ipv4/tcp_congestion_control 2>/dev/null || echo n/a)"
        echo "qdisc=$(cat /proc/sys/net/core/default_qdisc 2>/dev/null || echo n/a)"
        echo "uclamp_topapp_min=$(cat /dev/cpuctl/top-app/cpu.uclamp.min 2>/dev/null || echo n/a)"
        echo "kgsl_touch_wake=$(cat /sys/class/kgsl/kgsl-3d0/touch_wake 2>/dev/null || echo n/a)"
        echo "cpu6_min_cpus=$(cat /sys/devices/system/cpu/cpu6/core_ctl/min_cpus 2>/dev/null || echo n/a)"
    } > "$STATUS_FILE"
}

# One-time boot baseline tuning (safe across both modes)
apply_common_baseline() {
    # Reduce kernel debug & scheduling stats overhead
    w /proc/sys/kernel/sched_schedstats 0
    w /proc/sys/kernel/printk_devkmsg off
    w /sys/kernel/tracing/tracing_on 0

    # Optimal ZRAM paging: avoid multi-page readahead on compressed RAM
    w /proc/sys/vm/page-cluster 0
    w /proc/sys/vm/stat_interval 15

    # Disable unnecessary block device entropy & iostats overhead on UFS
    for blk in /sys/block/sd* /sys/block/dm-*; do
        [ -d "$blk/queue" ] || continue
        w "$blk/queue/iostats" 0
        w "$blk/queue/add_random" 0
    done

    # TCP base features helpful in all modes
    w /proc/sys/net/ipv4/tcp_fastopen 3
    w /proc/sys/net/ipv4/tcp_sack 1
    w /proc/sys/net/ipv4/tcp_timestamps 1
    w /proc/sys/net/ipv4/tcp_window_scaling 1
    w /proc/sys/net/ipv4/tcp_slow_start_after_idle 0
    w /proc/sys/net/ipv4/tcp_mtu_probing 1
}

# Profile 1: Daily Power-Saving (Video Playback / App Scrolling / Standby)
apply_daily_profile() {
    # 1. Power-efficient workqueues
    w /sys/module/workqueue/parameters/power_efficient Y

    # 2. SM8850 (6+2 Oryon) WALT & core_ctl power-saving balance
    # Allow 2 Prime cores (cpu6-7) to sleep completely during video/light app use
    w /sys/devices/system/cpu/cpu0/core_ctl/min_cpus 4
    w /sys/devices/system/cpu/cpu6/core_ctl/min_cpus 0
    w /proc/sys/walt/sched_boost 0
    w /proc/sys/walt/sched_low_latency 0
    w /proc/sys/walt/sched_conservative_pl 1
    w /proc/sys/walt/sched_idle_enough 35
    w /proc/sys/walt/sched_min_task_util_for_boost 55
    w /proc/sys/walt/sched_min_task_util_for_colocation 35
    w /proc/sys/walt/input_boost/input_boost_ms 40

    # Keep video/scrolling on efficient 6 cores; prime cores only on heavy bursts
    w /proc/sys/walt/cluster0/sched_topapp_updownmigrate "95 85"
    w /proc/sys/walt/cluster0/sched_foreground_updownmigrate "95 85"
    w /proc/sys/walt/cluster0/sched_background_updownmigrate "98 90"

    # WALT governor (policy0 = 6 perf cores, policy6 = 2 prime cores)
    w /sys/devices/system/cpu/cpufreq/policy0/walt/up_rate_limit_us 1000
    w /sys/devices/system/cpu/cpufreq/policy0/walt/down_rate_limit_us 5000
    w /sys/devices/system/cpu/cpufreq/policy0/walt/hispeed_load 90
    w /sys/devices/system/cpu/cpufreq/policy0/walt/hispeed_freq 1286400
    w /sys/devices/system/cpu/cpufreq/policy0/walt/pl 0

    w /sys/devices/system/cpu/cpufreq/policy6/walt/up_rate_limit_us 2000
    w /sys/devices/system/cpu/cpufreq/policy6/walt/down_rate_limit_us 5000
    w /sys/devices/system/cpu/cpufreq/policy6/walt/hispeed_load 92
    w /sys/devices/system/cpu/cpufreq/policy6/walt/pl 0

    # UClamp: no forced floor on top-app during video; cap background apps
    w /dev/cpuctl/top-app/cpu.uclamp.min 0
    w /dev/cpuctl/top-app/cpu.uclamp.latency_sensitive 0
    w /dev/cpuctl/foreground/cpu.uclamp.min 0
    w /dev/cpuctl/background/cpu.uclamp.max 35
    w /dev/cpuctl/system-background/cpu.uclamp.max 35

    # 3. GPU: do not wake GPU needlessly on light taps during video playback
    w /sys/class/kgsl/kgsl-3d0/touch_wake 0

    # 4. Memory & ADIOS UFS I/O (batched writes for lower UFS power)
    w /proc/sys/vm/swappiness 60
    w /proc/sys/vm/dirty_ratio 25
    w /proc/sys/vm/dirty_background_ratio 10
    w /proc/sys/vm/dirty_writeback_centisecs 500
    w /proc/sys/vm/vfs_cache_pressure 80

    for blk in /sys/block/sd*; do
        [ -d "$blk/queue" ] || continue
        w "$blk/queue/read_ahead_kb" 128
        if [ -d "$blk/queue/iosched" ]; then
            w "$blk/queue/iosched/global_latency_window" 20000000
            w "$blk/queue/iosched/read_lat_target" 2000000
        fi
    done

    # 5. Network: CUBIC + fq_codel (best mobile radio power efficiency & fairness)
    w /proc/sys/net/core/default_qdisc fq_codel
    w /proc/sys/net/ipv4/tcp_congestion_control cubic
    w /proc/sys/net/ipv4/tcp_low_latency 0
    w /proc/sys/net/ipv4/tcp_notsent_lowat 131072
    w /proc/sys/net/ipv4/tcp_ecn 1
    w /proc/sys/net/core/netdev_budget 300
    command -v iw >/dev/null 2>&1 && iw dev wlan0 set power_save on >/dev/null 2>&1 || true

    # 6. Touch IC: restore normal idle scan for power saving
    [ -x "$TOUCHCTL" ] && "$TOUCHCTL" daily >/dev/null 2>&1 || true
}

# Profile 2: Game Mode (High Touch Sampling Rate + 跟手性 + Low-Jitter Network)
apply_game_profile() {
    # 1. Hardware Touch Sampling Rate & 跟手性 (via SM8850 /dev/xiaomi-touch ioctl)
    [ -x "$TOUCHCTL" ] && "$TOUCHCTL" game >/dev/null 2>&1 || true

    # 2. GPU immediate touch wake for crisp touch-to-photon latency
    w /sys/class/kgsl/kgsl-3d0/touch_wake 1

    # 3. SM8850 (6+2 Oryon) WALT & core_ctl low-latency gaming profile
    # Keep all 6 performance + 2 prime cores online to eliminate hotplug frame drops
    w /sys/devices/system/cpu/cpu0/core_ctl/min_cpus 6
    w /sys/devices/system/cpu/cpu6/core_ctl/min_cpus 2
    w /proc/sys/walt/sched_boost 1
    w /proc/sys/walt/sched_low_latency 1
    w /proc/sys/walt/sched_conservative_pl 0
    w /proc/sys/walt/sched_idle_enough 15
    w /proc/sys/walt/sched_min_task_util_for_boost 15
    w /proc/sys/walt/sched_min_task_util_for_colocation 15
    w /proc/sys/walt/input_boost/input_boost_ms 120

    # Responsive migration to Prime cores without triggering instant thermal throttling
    w /proc/sys/walt/cluster0/sched_topapp_updownmigrate "65 50"
    w /proc/sys/walt/cluster0/sched_foreground_updownmigrate "75 60"
    w /proc/sys/walt/cluster0/sched_background_updownmigrate "98 90"

    # Instant frequency ramp-up on touch/frame load, smooth hold to prevent micro-stutter
    w /sys/devices/system/cpu/cpufreq/policy0/walt/up_rate_limit_us 0
    w /sys/devices/system/cpu/cpufreq/policy0/walt/down_rate_limit_us 20000
    w /sys/devices/system/cpu/cpufreq/policy0/walt/hispeed_load 75
    w /sys/devices/system/cpu/cpufreq/policy0/walt/pl 1

    w /sys/devices/system/cpu/cpufreq/policy6/walt/up_rate_limit_us 0
    w /sys/devices/system/cpu/cpufreq/policy6/walt/down_rate_limit_us 20000
    w /sys/devices/system/cpu/cpufreq/policy6/walt/hispeed_load 80
    w /sys/devices/system/cpu/cpufreq/policy6/walt/pl 1

    # UClamp: guarantee responsive floor & latency-sensitive scheduling for game/touch threads
    w /dev/cpuctl/top-app/cpu.uclamp.min 20
    w /dev/cpuctl/top-app/cpu.uclamp.latency_sensitive 1
    w /dev/cpuctl/background/cpu.uclamp.max 20
    w /dev/cpuctl/system-background/cpu.uclamp.max 20

    # 4. ADIOS UFS I/O: tight 8ms global window & 1ms read latency target
    w /proc/sys/vm/swappiness 40
    w /proc/sys/vm/dirty_ratio 20
    w /proc/sys/vm/dirty_background_ratio 5
    w /proc/sys/vm/vfs_cache_pressure 60

    for blk in /sys/block/sd*; do
        [ -d "$blk/queue" ] || continue
        w "$blk/queue/read_ahead_kb" 128
        if [ -d "$blk/queue/iosched" ]; then
            w "$blk/queue/iosched/global_latency_window" 8000000
            w "$blk/queue/iosched/read_lat_target" 1000000
        fi
    done

    # 5. Network Stability & Anti-Jitter (BBR + FQ pacing + 16KB anti-bufferbloat lowat)
    w /proc/sys/net/core/default_qdisc fq
    w /proc/sys/net/ipv4/tcp_congestion_control bbr
    w /proc/sys/net/ipv4/tcp_low_latency 1
    w /proc/sys/net/ipv4/tcp_notsent_lowat 16384
    w /proc/sys/net/ipv4/tcp_ecn 0
    w /proc/sys/net/core/netdev_budget 600
    w /proc/sys/net/core/netdev_max_backlog 4096
    w /proc/sys/net/ipv4/tcp_rmem "4096 131072 6291456"
    w /proc/sys/net/ipv4/tcp_wmem "4096 131072 6291456"
    # Disable Wi-Fi beacon power-save during gaming to eliminate 20-100ms ping spikes
    command -v iw >/dev/null 2>&1 && iw dev wlan0 set power_save off >/dev/null 2>&1 || true
}

is_screen_on() {
    # Fast sysfs backlight check first, fallback to dumpsys power
    for bl in /sys/class/backlight/*/brightness /sys/class/leds/lcd-backlight/brightness; do
        if [ -r "$bl" ]; then
            val="$(cat "$bl" 2>/dev/null)"
            case "$val" in
                ""|0) return 1 ;;
                *) return 0 ;;
            esac
        fi
    done
    dumpsys power 2>/dev/null | grep -q 'mWakefulness=Awake'
}

get_foreground_pkg() {
    # Fast foreground app extraction on Android 16 / HyperOS 4
    dumpsys window displays 2>/dev/null \
        | grep -E 'mCurrentFocus|mFocusedApp' \
        | head -n 2 \
        | sed -n 's/.* \([a-zA-Z0-9_.]*\)\/.*/\1/p' \
        | head -n 1
}

detect_game_mode() {
    # 1. Check HyperOS Game Turbo / Joyose / vendor touch game mode signals
    if [ "$(getprop vendor.touch.game_mode 2>/dev/null)" = "1" ] || \
       [ "$(getprop persist.sys.miui.game.mode 2>/dev/null)" = "1" ] || \
       [ "$(getprop sys.perf.game_mode 2>/dev/null)" = "1" ]; then
        GAME_REASON="hyperos_game_prop"
        return 0
    fi

    GBP="$(settings get secure gbp_booster_state 2>/dev/null)"
    if [ "$GBP" = "1" ]; then
        GAME_REASON="hyperos_game_turbo"
        return 0
    fi

    # 2. Check foreground app against games.list
    FG_PKG="$(get_foreground_pkg)"
    if [ -n "$FG_PKG" ] && [ -f "$GAMES_FILE" ]; then
        while IFS= read -r line; do
            case "$line" in
                ""|\#*) continue ;;
            esac
            if [ "$FG_PKG" = "$line" ]; then
                GAME_REASON="pkg:$FG_PKG"
                return 0
            fi
        done < "$GAMES_FILE"
    fi

    GAME_REASON="daily_app:${FG_PKG:-idle}"
    return 1
}

# Main loop
apply_common_baseline
CURRENT_PROFILE=""
LAST_SCREEN="1"

while true; do
    CFG_MODE="$(cat "$MODE_FILE" 2>/dev/null | tr -d ' \r\n')"
    [ -z "$CFG_MODE" ] && CFG_MODE="auto"

    if ! is_screen_on; then
        LAST_SCREEN="0"
        if [ "$CURRENT_PROFILE" != "daily" ]; then
            apply_daily_profile
            CURRENT_PROFILE="daily"
            log_status "$CFG_MODE" "daily" "screen_off"
        fi
        sleep 10
        continue
    fi

    SCREEN_WOKE="0"
    if [ "$LAST_SCREEN" = "0" ]; then
        LAST_SCREEN="1"
        SCREEN_WOKE="1"
    fi

    TARGET_PROFILE="daily"
    REASON="manual_daily"

    case "$CFG_MODE" in
        game)
            TARGET_PROFILE="game"
            REASON="manual_game"
            ;;
        daily)
            TARGET_PROFILE="daily"
            REASON="manual_daily"
            ;;
        *)
            CFG_MODE="auto"
            if detect_game_mode; then
                TARGET_PROFILE="game"
                REASON="$GAME_REASON"
            else
                TARGET_PROFILE="daily"
                REASON="$GAME_REASON"
            fi
            ;;
    esac

    if [ "$TARGET_PROFILE" != "$CURRENT_PROFILE" ]; then
        if [ "$TARGET_PROFILE" = "game" ]; then
            apply_game_profile
        else
            apply_daily_profile
        fi
        CURRENT_PROFILE="$TARGET_PROFILE"
        log_status "$CFG_MODE" "$CURRENT_PROFILE" "$REASON"
    elif [ "$SCREEN_WOKE" = "1" ] && [ "$CURRENT_PROFILE" = "game" ]; then
        # Xiaomi touch IC resets registers on display suspend; re-apply on wake
        [ -x "$TOUCHCTL" ] && "$TOUCHCTL" game >/dev/null 2>&1 || true
    fi

    sleep 3
done
