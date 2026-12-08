#!/system/bin/sh
# Nezha SM8850 Adaptive 3-Tier Kernel Tuner Daemon v1.1.0
# Pure POSIX /system/bin/sh (Android mksh compatible, zero JVM spawning in loop)
#
# Profiles:
#   - video: Ultra power-saving for video streaming/playback (no input_boost, Prime sleep, uclamp cap)
#   - daily: Smooth 120Hz power-saving for social apps, browsing, messaging, and standby
#   - game : High touch sampling rate + 跟手性, SM8850 WALT/UClamp frame pacing,
#            ADIOS 8ms/1ms I/O, BBR + live tc fq pacing + Wi-Fi low-latency mode

MODDIR="${0%/*}"
CFG_DIR="/data/adb/nezha_tuner"
MODE_FILE="$CFG_DIR/mode"
GAMES_FILE="$CFG_DIR/games.list"
VIDEOS_FILE="$CFG_DIR/videos.list"
STATUS_FILE="$CFG_DIR/status.log"
PID_FILE="$CFG_DIR/daemon.pid"
TOUCHCTL="$MODDIR/bin/nezha_touchctl"

mkdir -p "$CFG_DIR"
echo $$ > "$PID_FILE"

[ -f "$MODE_FILE" ] || echo "auto" > "$MODE_FILE"
[ -f "$GAMES_FILE" ] || cp -f "$MODDIR/games.list" "$GAMES_FILE" 2>/dev/null
[ -f "$VIDEOS_FILE" ] || cp -f "$MODDIR/videos.list" "$VIDEOS_FILE" 2>/dev/null

# Safe sysfs/procfs writer
w() {
    if [ -e "$1" ]; then
        chmod 0644 "$1" 2>/dev/null || true
        printf '%s\n' "$2" > "$1" 2>/dev/null || true
    fi
}

# Write uclamp across both legacy /dev/cpuctl and cgroup v2 /sys/fs/cgroup paths
w_uclamp() {
    grp="$1"
    node="$2"
    val="$3"
    w "/dev/cpuctl/$grp/$node" "$val"
    w "/sys/fs/cgroup/$grp/$node" "$val"
}

# Live-apply qdisc on active Wi-Fi / 5G mobile interfaces (sysctl default_qdisc alone
# does not re-attach qdiscs to already-UP interfaces!)
apply_live_qdisc() {
    qdisc="$1"
    w /proc/sys/net/core/default_qdisc "$qdisc"
    if command -v tc >/dev/null 2>&1; then
        for devpath in /sys/class/net/wlan* /sys/class/net/rmnet_data*; do
            [ -d "$devpath" ] || continue
            iface="${devpath##*/}"
            state="$(cat "$devpath/operstate" 2>/dev/null)"
            if [ "$state" = "up" ] || [ "$state" = "unknown" ]; then
                tc qdisc replace dev "$iface" root "$qdisc" >/dev/null 2>&1 || true
            fi
        done
    fi
}

# Toggle Wi-Fi power-save cleanly (supports both iw and Qualcomm wpa_cli)
set_wifi_powersave() {
    mode="$1" # "on" or "off"
    if command -v iw >/dev/null 2>&1; then
        iw dev wlan0 set power_save "$mode" >/dev/null 2>&1 || true
    fi
    if command -v wpa_cli >/dev/null 2>&1; then
        if [ "$mode" = "off" ]; then
            wpa_cli -i wlan0 driver SETPOWERMODE 0 >/dev/null 2>&1 || true
        else
            wpa_cli -i wlan0 driver SETPOWERMODE 1 >/dev/null 2>&1 || true
        fi
    fi
}

log_status() {
    NOW="$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null || echo 'unknown')"
    WLAN_QDISC="n/a"
    if command -v tc >/dev/null 2>&1; then
        WLAN_QDISC="$(tc qdisc show dev wlan0 2>/dev/null | head -n 1 | awk '{print $2}')"
    fi
    {
        echo "updated=$NOW"
        echo "config_mode=$1"
        echo "active_profile=$2"
        echo "reason=$3"
        echo "tcp_cong=$(cat /proc/sys/net/ipv4/tcp_congestion_control 2>/dev/null || echo n/a)"
        echo "default_qdisc=$(cat /proc/sys/net/core/default_qdisc 2>/dev/null || echo n/a)"
        echo "wlan0_qdisc=${WLAN_QDISC:-n/a}"
        echo "uclamp_topapp_min=$(cat /dev/cpuctl/top-app/cpu.uclamp.min 2>/dev/null || cat /sys/fs/cgroup/top-app/cpu.uclamp.min 2>/dev/null || echo n/a)"
        echo "uclamp_topapp_max=$(cat /dev/cpuctl/top-app/cpu.uclamp.max 2>/dev/null || cat /sys/fs/cgroup/top-app/cpu.uclamp.max 2>/dev/null || echo n/a)"
        echo "input_boost_ms=$(cat /proc/sys/walt/input_boost/input_boost_ms 2>/dev/null || echo n/a)"
        echo "kgsl_touch_wake=$(cat /sys/class/kgsl/kgsl-3d0/touch_wake 2>/dev/null || echo n/a)"
        echo "cpu0_min_cpus=$(cat /sys/devices/system/cpu/cpu0/core_ctl/min_cpus 2>/dev/null || echo n/a)"
        echo "cpu6_min_cpus=$(cat /sys/devices/system/cpu/cpu6/core_ctl/min_cpus 2>/dev/null || echo n/a)"
    } > "$STATUS_FILE"
}

# One-time boot baseline tuning
apply_common_baseline() {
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

    # Core TCP optimizations safe across all modes
    w /proc/sys/net/ipv4/tcp_fastopen 3
    w /proc/sys/net/ipv4/tcp_sack 1
    w /proc/sys/net/ipv4/tcp_timestamps 1
    w /proc/sys/net/ipv4/tcp_window_scaling 1
    w /proc/sys/net/ipv4/tcp_slow_start_after_idle 0
    w /proc/sys/net/ipv4/tcp_mtu_probing 1
}

# Common power-saving network, I/O, GPU & touch baseline shared by daily & video
apply_powersave_base() {
    w /sys/module/workqueue/parameters/power_efficient Y
    w /sys/class/kgsl/kgsl-3d0/touch_wake 0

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

    apply_live_qdisc fq_codel
    w /proc/sys/net/ipv4/tcp_congestion_control cubic
    w /proc/sys/net/ipv4/tcp_low_latency 0
    w /proc/sys/net/ipv4/tcp_notsent_lowat 131072
    w /proc/sys/net/ipv4/tcp_ecn 1
    w /proc/sys/net/core/netdev_budget 300
    set_wifi_powersave on

    [ -x "$TOUCHCTL" ] && "$TOUCHCTL" daily >/dev/null 2>&1 || true
}

# Profile 1: Video Ultra Power-Saving (YouTube / Bilibili / Netflix / Local Video)
apply_video_profile() {
    apply_powersave_base

    # Keep Prime cores completely asleep & minimize active perf cores for HW video decode
    w /sys/devices/system/cpu/cpu0/core_ctl/min_cpus 2
    w /sys/devices/system/cpu/cpu6/core_ctl/min_cpus 0
    w /proc/sys/walt/sched_boost 0
    w /proc/sys/walt/sched_low_latency 0
    w /proc/sys/walt/sched_conservative_pl 1
    w /proc/sys/walt/sched_idle_enough 40
    w /proc/sys/walt/sched_min_task_util_for_boost 65
    w /proc/sys/walt/sched_min_task_util_for_colocation 40
    # Disable input boost during video playback so seekbar/volume taps don't spike clocks
    w /proc/sys/walt/input_boost/input_boost_ms 0

    w /proc/sys/walt/cluster0/sched_topapp_updownmigrate "98 90"
    w /proc/sys/walt/cluster0/sched_foreground_updownmigrate "98 90"
    w /proc/sys/walt/cluster0/sched_background_updownmigrate "99 95"

    w /sys/devices/system/cpu/cpufreq/policy0/walt/up_rate_limit_us 2000
    w /sys/devices/system/cpu/cpufreq/policy0/walt/down_rate_limit_us 4000
    w /sys/devices/system/cpu/cpufreq/policy0/walt/hispeed_load 92
    w /sys/devices/system/cpu/cpufreq/policy0/walt/hispeed_freq 960000
    w /sys/devices/system/cpu/cpufreq/policy0/walt/pl 0

    w /sys/devices/system/cpu/cpufreq/policy6/walt/up_rate_limit_us 4000
    w /sys/devices/system/cpu/cpufreq/policy6/walt/down_rate_limit_us 4000
    w /sys/devices/system/cpu/cpufreq/policy6/walt/hispeed_load 95
    w /sys/devices/system/cpu/cpufreq/policy6/walt/pl 0

    # Gentle uclamp ceiling: HW video decoder runs effortlessly while UI animations don't waste power
    w_uclamp top-app cpu.uclamp.min 0
    w_uclamp top-app cpu.uclamp.max 65
    w_uclamp top-app cpu.uclamp.latency_sensitive 0
    w_uclamp foreground cpu.uclamp.min 0
    w_uclamp background cpu.uclamp.max 25
    w_uclamp system-background cpu.uclamp.max 25
}

# Profile 2: Daily Smooth Power-Saving (Social Apps / Web / Messaging / Standby)
apply_daily_profile() {
    apply_powersave_base

    w /sys/devices/system/cpu/cpu0/core_ctl/min_cpus 4
    w /sys/devices/system/cpu/cpu6/core_ctl/min_cpus 0
    w /proc/sys/walt/sched_boost 0
    w /proc/sys/walt/sched_low_latency 0
    w /proc/sys/walt/sched_conservative_pl 1
    w /proc/sys/walt/sched_idle_enough 35
    w /proc/sys/walt/sched_min_task_util_for_boost 55
    w /proc/sys/walt/sched_min_task_util_for_colocation 35
    w /proc/sys/walt/input_boost/input_boost_ms 40

    w /proc/sys/walt/cluster0/sched_topapp_updownmigrate "95 85"
    w /proc/sys/walt/cluster0/sched_foreground_updownmigrate "95 85"
    w /proc/sys/walt/cluster0/sched_background_updownmigrate "98 90"

    w /sys/devices/system/cpu/cpufreq/policy0/walt/up_rate_limit_us 1000
    w /sys/devices/system/cpu/cpufreq/policy0/walt/down_rate_limit_us 5000
    w /sys/devices/system/cpu/cpufreq/policy0/walt/hispeed_load 90
    w /sys/devices/system/cpu/cpufreq/policy0/walt/hispeed_freq 1286400
    w /sys/devices/system/cpu/cpufreq/policy0/walt/pl 0

    w /sys/devices/system/cpu/cpufreq/policy6/walt/up_rate_limit_us 2000
    w /sys/devices/system/cpu/cpufreq/policy6/walt/down_rate_limit_us 5000
    w /sys/devices/system/cpu/cpufreq/policy6/walt/hispeed_load 92
    w /sys/devices/system/cpu/cpufreq/policy6/walt/pl 0

    w_uclamp top-app cpu.uclamp.min 0
    w_uclamp top-app cpu.uclamp.max max
    w_uclamp top-app cpu.uclamp.latency_sensitive 0
    w_uclamp foreground cpu.uclamp.min 0
    w_uclamp background cpu.uclamp.max 35
    w_uclamp system-background cpu.uclamp.max 35
}

# Profile 3: Game Mode (High Touch Sampling Rate + 跟手性 + Low-Jitter Network)
apply_game_profile() {
    # 1. Hardware Touch Sampling Rate & 跟手性 (via SM8850 /dev/xiaomi-touch ioctl)
    [ -x "$TOUCHCTL" ] && "$TOUCHCTL" game >/dev/null 2>&1 || true

    # 2. GPU immediate touch wake
    w /sys/class/kgsl/kgsl-3d0/touch_wake 1

    # 3. SM8850 (6+2 Oryon) WALT & core_ctl low-latency gaming profile
    w /sys/devices/system/cpu/cpu0/core_ctl/min_cpus 6
    w /sys/devices/system/cpu/cpu6/core_ctl/min_cpus 2
    w /proc/sys/walt/sched_boost 1
    w /proc/sys/walt/sched_low_latency 1
    w /proc/sys/walt/sched_conservative_pl 0
    w /proc/sys/walt/sched_idle_enough 15
    w /proc/sys/walt/sched_min_task_util_for_boost 15
    w /proc/sys/walt/sched_min_task_util_for_colocation 15
    w /proc/sys/walt/input_boost/input_boost_ms 120

    w /proc/sys/walt/cluster0/sched_topapp_updownmigrate "65 50"
    w /proc/sys/walt/cluster0/sched_foreground_updownmigrate "75 60"
    w /proc/sys/walt/cluster0/sched_background_updownmigrate "98 90"

    w /sys/devices/system/cpu/cpufreq/policy0/walt/up_rate_limit_us 0
    w /sys/devices/system/cpu/cpufreq/policy0/walt/down_rate_limit_us 20000
    w /sys/devices/system/cpu/cpufreq/policy0/walt/hispeed_load 75
    w /sys/devices/system/cpu/cpufreq/policy0/walt/pl 1

    w /sys/devices/system/cpu/cpufreq/policy6/walt/up_rate_limit_us 0
    w /sys/devices/system/cpu/cpufreq/policy6/walt/down_rate_limit_us 20000
    w /sys/devices/system/cpu/cpufreq/policy6/walt/hispeed_load 80
    w /sys/devices/system/cpu/cpufreq/policy6/walt/pl 1

    w_uclamp top-app cpu.uclamp.min 20
    w_uclamp top-app cpu.uclamp.max max
    w_uclamp top-app cpu.uclamp.latency_sensitive 1
    w_uclamp background cpu.uclamp.max 20
    w_uclamp system-background cpu.uclamp.max 20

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

    # 5. Network Stability & Anti-Jitter (BBR + live tc fq pacing + 16KB anti-bufferbloat)
    apply_live_qdisc fq
    w /proc/sys/net/ipv4/tcp_congestion_control bbr
    w /proc/sys/net/ipv4/tcp_low_latency 1
    w /proc/sys/net/ipv4/tcp_notsent_lowat 16384
    w /proc/sys/net/ipv4/tcp_ecn 0
    w /proc/sys/net/core/netdev_budget 600
    w /proc/sys/net/core/netdev_max_backlog 4096
    w /proc/sys/net/ipv4/tcp_rmem "4096 131072 6291456"
    w /proc/sys/net/ipv4/tcp_wmem "4096 131072 6291456"
    set_wifi_powersave off
}

is_screen_on() {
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

# Lightweight top resumed package extraction (ignores transient notification shade / overlays)
get_foreground_pkg() {
    pkg="$(dumpsys activity activities 2>/dev/null \
        | grep -m 1 'topResumedActivity' \
        | sed -n 's/.* \([a-zA-Z0-9_.]*\)\/.*/\1/p')"
    if [ -z "$pkg" ]; then
        pkg="$(dumpsys window displays 2>/dev/null \
            | grep -m 1 'mCurrentFocus' \
            | sed -n 's/.* \([a-zA-Z0-9_.]*\)\/.*/\1/p')"
    fi
    printf '%s' "$pkg"
}

pkg_in_list() {
    pkg="$1"
    listfile="$2"
    [ -n "$pkg" ] && [ -f "$listfile" ] || return 1
    while IFS= read -r line; do
        case "$line" in
            ""|\#*) continue ;;
        esac
        if [ "$pkg" = "$line" ]; then
            return 0
        fi
    done < "$listfile"
    return 1
}

detect_auto_profile() {
    # 1. Zero-overhead HyperOS / vendor game mode property check (no JVM spawn)
    if [ "$(getprop vendor.touch.game_mode 2>/dev/null)" = "1" ] || \
       [ "$(getprop persist.sys.miui.game.mode 2>/dev/null)" = "1" ] || \
       [ "$(getprop sys.perf.game_mode 2>/dev/null)" = "1" ] || \
       [ "$(getprop debug.game.mode 2>/dev/null)" = "1" ]; then
        AUTO_PROFILE="game"
        AUTO_REASON="hyperos_game_prop"
        return 0
    fi

    FG_PKG="$(get_foreground_pkg)"
    if pkg_in_list "$FG_PKG" "$GAMES_FILE"; then
        AUTO_PROFILE="game"
        AUTO_REASON="game_pkg:$FG_PKG"
        return 0
    fi

    if pkg_in_list "$FG_PKG" "$VIDEOS_FILE"; then
        AUTO_PROFILE="video"
        AUTO_REASON="video_pkg:$FG_PKG"
        return 0
    fi

    AUTO_PROFILE="daily"
    AUTO_REASON="app:${FG_PKG:-idle}"
    return 0
}

# Main loop with anti-bounce hysteresis
apply_common_baseline
CURRENT_PROFILE=""
LAST_SCREEN="1"
GAME_EXIT_STREAK=0

while true; do
    CFG_MODE="$(cat "$MODE_FILE" 2>/dev/null | tr -d ' \r\n')"
    [ -z "$CFG_MODE" ] && CFG_MODE="auto"

    if ! is_screen_on; then
        LAST_SCREEN="0"
        GAME_EXIT_STREAK=0
        if [ "$CURRENT_PROFILE" != "daily" ]; then
            apply_daily_profile
            CURRENT_PROFILE="daily"
            log_status "$CFG_MODE" "daily" "screen_off"
        fi
        sleep 15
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
            GAME_EXIT_STREAK=0
            ;;
        video)
            TARGET_PROFILE="video"
            REASON="manual_video"
            GAME_EXIT_STREAK=0
            ;;
        daily)
            TARGET_PROFILE="daily"
            REASON="manual_daily"
            GAME_EXIT_STREAK=0
            ;;
        *)
            CFG_MODE="auto"
            detect_auto_profile
            TARGET_PROFILE="$AUTO_PROFILE"
            REASON="$AUTO_REASON"
            # Hysteresis: require 2 consecutive non-game ticks before leaving Game Mode
            # so brief floating chat / Game Turbo sidebar checks don't drop touch rate
            if [ "$CURRENT_PROFILE" = "game" ] && [ "$TARGET_PROFILE" != "game" ]; then
                GAME_EXIT_STREAK=$((GAME_EXIT_STREAK + 1))
                if [ "$GAME_EXIT_STREAK" -lt 2 ]; then
                    TARGET_PROFILE="game"
                    REASON="game_hold_debounce"
                fi
            else
                GAME_EXIT_STREAK=0
            fi
            ;;
    esac

    if [ "$TARGET_PROFILE" != "$CURRENT_PROFILE" ]; then
        case "$TARGET_PROFILE" in
            game)  apply_game_profile ;;
            video) apply_video_profile ;;
            *)     apply_daily_profile ;;
        esac
        CURRENT_PROFILE="$TARGET_PROFILE"
        log_status "$CFG_MODE" "$CURRENT_PROFILE" "$REASON"
    elif [ "$SCREEN_WOKE" = "1" ] && [ "$CURRENT_PROFILE" = "game" ]; then
        # Xiaomi touch IC resets registers on panel suspend; re-apply on wake
        [ -x "$TOUCHCTL" ] && "$TOUCHCTL" game >/dev/null 2>&1 || true
    fi

    if [ "$CURRENT_PROFILE" = "game" ]; then
        sleep 4
    else
        sleep 6
    fi
done
