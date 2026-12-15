#!/system/bin/sh
# Nezha SM8850 Adaptive Tuner Daemon v2.0.0 (Event-Driven Route B+)
# - logcat -b events (wm_set_resumed_activity + screen_toggled) replaces dumpsys polling
# - Zero contention with Qualcomm Perf HAL / ADPF / LTPO / mi_thermald / PowerKeeper
# - KMI-Safe BBRv3 auto-detect + RPS (0x3f) + RFS (32768) + rescue profiles
# - UFS 4.1 dynamic path probe (soc/ & soc@0/) + RAM-aware MGLRU min_ttl_ms
# - nezha-w-oss calibrated touchctl (300Hz / wet / edge) with Game Turbo yield
# - Safe hardware probes: mi_disp (HBM/CABC/DC), focus_ring_bridge, battery charge limit

MODDIR="${0%/*}"
CFG_DIR="/data/adb/nezha_tuner"
CFG_FILE="$CFG_DIR/config.env"
GAMES_FILE="$CFG_DIR/games.list"
HEAVY_GAMES_FILE="$CFG_DIR/games_heavy.list"
VIDEOS_FILE="$CFG_DIR/videos.list"
TW_APPS_FILE="$CFG_DIR/tw_apps.list"
STATUS_FILE="$CFG_DIR/status.log"
GUARD_FILE="$CFG_DIR/boot_guard"
PID_FILE="$CFG_DIR/daemon.pid"
TOUCHCTL="$MODDIR/bin/nezha_touchctl"

mkdir -p "$CFG_DIR"
printf '%s\n' "$$" > "$PID_FILE"

[ -f "$GAMES_FILE" ] || cp -f "$MODDIR/games.list" "$GAMES_FILE" 2>/dev/null
[ -f "$HEAVY_GAMES_FILE" ] || cp -f "$MODDIR/games_heavy.list" "$HEAVY_GAMES_FILE" 2>/dev/null
[ -f "$VIDEOS_FILE" ] || cp -f "$MODDIR/videos.list" "$VIDEOS_FILE" 2>/dev/null
[ -f "$TW_APPS_FILE" ] || cp -f "$MODDIR/tw_apps.list" "$TW_APPS_FILE" 2>/dev/null

# Fast sysfs/procfs writer (no redundant chmod per call)
w() {
    [ -w "$1" ] && printf '%s\n' "$2" > "$1" 2>/dev/null || true
}

# Write uclamp across both legacy /dev/cpuctl and cgroup v2 /sys/fs/cgroup
w_uclamp() {
    grp="$1"
    node="$2"
    val="$3"
    w "/dev/cpuctl/$grp/$node" "$val"
    w "/sys/fs/cgroup/$grp/$node" "$val"
}

# Fast fixed-string package list lookup
pkg_in_list() {
    [ -n "$1" ] && [ -f "$2" ] && grep -Fxq "$1" "$2" 2>/dev/null
}

# Detect ROM environment once at startup
MIUI_VER="$(getprop ro.miui.ui.version.name 2>/dev/null)"
OS_VER="$(getprop ro.mi.os.version.name 2>/dev/null)"
if [ -n "$MIUI_VER" ] || [ -n "$OS_VER" ]; then
    ROM_TYPE="hyperos"
else
    ROM_TYPE="aosp"
fi

# Detect BBRv3 availability (fallback to native bbr)
if grep -qw 'bbr3' /proc/sys/net/ipv4/tcp_available_congestion_control 2>/dev/null; then
    BBR_ALGO="bbr3"
else
    BBR_ALGO="bbr"
fi

# Dynamically probe SM8850 UFS 4.1 controller path (soc/ vs soc@0/)
UFS_DIR=""
for cand in \
    /sys/devices/platform/soc/1d84000.ufshc \
    /sys/devices/platform/soc@0/1d84000.ufshc; do
    if [ -d "$cand" ]; then
        UFS_DIR="$cand"
        break
    fi
done

# Compute RAM-aware MGLRU min_ttl_ms (12GB -> 1000ms, 16GB+ -> 1500ms, never 2500ms)
MEM_KB="$(awk '/^MemTotal:/ {print $2; exit}' /proc/meminfo 2>/dev/null)"
if [ -n "$MEM_KB" ] && [ "$MEM_KB" -ge 14500000 ]; then
    MGLRU_TTL_MS="1500"
else
    MGLRU_TTL_MS="1000"
fi

# Safe probe: mi_disp sysfs path (nezha-w-oss mi_disp_sysfs.c -> /sys/class/mi_display/disp-DSI-0/disp_param)
MI_DISP_PARAM=""
MI_DISP_PANEL=""
for d in /sys/class/mi_display/disp-DSI-0 /sys/class/mi_display/disp-DSI-1; do
    if [ -e "$d/disp_param" ]; then
        MI_DISP_PARAM="$d/disp_param"
        [ -r "$d/panel_info" ] && MI_DISP_PANEL="$d/panel_info"
        break
    fi
done

# Safe probe: Leica focus_ring_bridge driver/node
FOCUS_RING_NODE=""
for fr in \
    /sys/class/focus_ring/mode \
    /sys/devices/virtual/focus_ring/focus_ring_bridge/mode \
    /sys/module/focus_ring_bridge/parameters/mode \
    /proc/focus_ring_bridge/mode; do
    if [ -e "$fr" ]; then
        FOCUS_RING_NODE="$fr"
        break
    fi
done
if [ -n "$FOCUS_RING_NODE" ]; then
    FOCUS_RING_STATE="detected"
elif grep -qw 'focus_ring_bridge' /proc/modules 2>/dev/null; then
    FOCUS_RING_STATE="module_loaded"
else
    FOCUS_RING_STATE="unsupported"
fi

# Safe probe: battery input_suspend / charge control node
CHARGE_NODE=""
CHARGE_NODE_TYPE="none"
for cn in \
    /sys/class/qcom-battery/input_suspend \
    /sys/class/power_supply/battery/input_suspend \
    /sys/class/power_supply/usb/input_suspend; do
    if [ -w "$cn" ]; then
        CHARGE_NODE="$cn"
        CHARGE_NODE_TYPE="input_suspend"
        break
    fi
done
if [ -z "$CHARGE_NODE" ] && [ -w /sys/class/power_supply/battery/charging_enabled ]; then
    CHARGE_NODE="/sys/class/power_supply/battery/charging_enabled"
    CHARGE_NODE_TYPE="charging_enabled"
fi

# Read battery temperature in tenths of degC (e.g. 385 = 38.5C)
get_batt_temp_deci() {
    t="$(cat /sys/class/power_supply/battery/temp 2>/dev/null | tr -dc '0-9-')"
    [ -n "$t" ] && printf '%s' "$t" || printf '0'
}

get_batt_cap() {
    c="$(cat /sys/class/power_supply/battery/capacity 2>/dev/null | tr -dc '0-9')"
    [ -n "$c" ] && printf '%s' "$c" || printf '50'
}

# Load unified WebUI config.env with safe defaults
load_config() {
    MODE="auto"
    NET_RESCUE="auto"
    TOUCH_RATE="auto"
    TOUCH_WET="0"
    TOUCH_EDGE="1"
    DISP_HBM="0"
    DISP_CABC="0"
    DISP_DC="0"
    FOCUS_RING_MODE="off"
    CHARGE_LIMIT="0"
    CHARGE_BYPASS="0"

    if [ -f "$CFG_FILE" ]; then
        while IFS='=' read -r k v; do
            case "$k" in
                ""|\#*) continue ;;
                MODE)            MODE="$v" ;;
                NET_RESCUE)      NET_RESCUE="$v" ;;
                TOUCH_RATE)      TOUCH_RATE="$v" ;;
                TOUCH_WET)       TOUCH_WET="$v" ;;
                TOUCH_EDGE)      TOUCH_EDGE="$v" ;;
                DISP_HBM)        DISP_HBM="$v" ;;
                DISP_CABC)       DISP_CABC="$v" ;;
                DISP_DC)         DISP_DC="$v" ;;
                FOCUS_RING_MODE) FOCUS_RING_MODE="$v" ;;
                CHARGE_LIMIT)    CHARGE_LIMIT="$v" ;;
                CHARGE_BYPASS)   CHARGE_BYPASS="$v" ;;
            esac
        done < "$CFG_FILE"
    fi
}

# Apply RPS (cpu0-5 = 0x3f) + RFS (32768 flow entries) + live qdisc
apply_net_stack() {
    qdisc="$1"
    cong="$2"

    w /proc/sys/net/core/default_qdisc "$qdisc"
    w /proc/sys/net/ipv4/tcp_congestion_control "$cong"
    w /proc/sys/net/core/rps_sock_flow_entries 32768

    for devpath in /sys/class/net/wlan* /sys/class/net/rmnet_data*; do
        [ -d "$devpath" ] || continue
        iface="${devpath##*/}"
        state="$(cat "$devpath/operstate" 2>/dev/null)"

        # Count RX queues to divide RFS flow table evenly
        qcnt=0
        for rps in "$devpath"/queues/rx-*/rps_cpus; do
            [ -e "$rps" ] && qcnt=$((qcnt + 1))
        done
        [ "$qcnt" -lt 1 ] && qcnt=1
        flow_cnt=$((32768 / qcnt))

        for qdir in "$devpath"/queues/rx-*; do
            [ -d "$qdir" ] || continue
            w "$qdir/rps_cpus" 3f
            w "$qdir/rps_flow_cnt" "$flow_cnt"
        done

        if [ "$state" = "up" ] || [ "$state" = "unknown" ]; then
            if command -v tc >/dev/null 2>&1; then
                tc qdisc replace dev "$iface" root "$qdisc" >/dev/null 2>&1 || true
            fi
        fi
    done
}

# Check if HyperOS Game Turbo is actively controlling touch IC
is_game_turbo_active() {
    [ "$(getprop vendor.touch.game_mode 2>/dev/null)" = "1" ] || \
    [ "$(getprop persist.sys.miui.game.mode 2>/dev/null)" = "1" ]
}

# Apply nezha-w-oss calibrated touch controls (yielding when Game Turbo owns touch)
apply_touch_controls() {
    prof="$1"
    [ -x "$TOUCHCTL" ] || return 0

    if is_game_turbo_active; then
        TOUCH_OWNER="hyperos_game_turbo"
        return 0
    fi
    TOUCH_OWNER="nezha_touchctl"

    if [ "$prof" = "game" ]; then
        "$TOUCHCTL" game >/dev/null 2>&1 || true
    else
        "$TOUCHCTL" daily >/dev/null 2>&1 || true
        case "$TOUCH_RATE" in
            300|eco|auto) "$TOUCHCTL" rate "$TOUCH_RATE" >/dev/null 2>&1 || true ;;
        esac
    fi

    "$TOUCHCTL" wet "$TOUCH_WET" >/dev/null 2>&1 || true
    "$TOUCHCTL" edge "$TOUCH_EDGE" >/dev/null 2>&1 || true
}

# Safe mi_disp controls (decimal "<feature_id> <val>" per nezha-w-oss mi_disp_sysfs.c)
# DISP_FEATURE_HBM=1, DISP_FEATURE_DC=8, DISP_FEATURE_CABC=28
apply_display_controls() {
    temp_deci="$1"
    [ -n "$MI_DISP_PARAM" ] || return 0

    # Thermal safety: force HBM off above 42.0C (420 deci-C)
    eff_hbm="$DISP_HBM"
    if [ "$eff_hbm" = "1" ] && [ "$temp_deci" -ge 420 ]; then
        eff_hbm="0"
        HBM_THROTTLED="1"
    else
        HBM_THROTTLED="0"
    fi

    w "$MI_DISP_PARAM" "1 ${eff_hbm}"
    w "$MI_DISP_PARAM" "28 ${DISP_CABC}"
    w "$MI_DISP_PARAM" "8 ${DISP_DC}"
}

# Safe Leica focus_ring_bridge control (auto-restore native stepless zoom in MiuiCamera)
apply_focus_ring_control() {
    fg="$1"
    [ -n "$FOCUS_RING_NODE" ] || return 0

    case "$fg" in
        com.android.camera|com.miui.camera|com.xiaomi.camera*)
            w "$FOCUS_RING_NODE" "native"
            ;;
        *)
            case "$FOCUS_RING_MODE" in
                scroll|volume|brightness) w "$FOCUS_RING_NODE" "$FOCUS_RING_MODE" ;;
                *)                        w "$FOCUS_RING_NODE" "native" ;;
            esac
            ;;
    esac
}

# Safe battery charge limit (e.g. 80%) & bypass charging control
CHARGE_SUSPENDED="0"
apply_charge_control() {
    [ -n "$CHARGE_NODE" ] || return 0
    cap="$(get_batt_cap)"
    want_suspend="0"

    if [ "$CHARGE_BYPASS" = "1" ]; then
        want_suspend="1"
    elif [ "$CHARGE_LIMIT" -ge 50 ] 2>/dev/null && [ "$CHARGE_LIMIT" -le 95 ] 2>/dev/null; then
        resume_thresh=$((CHARGE_LIMIT - 3))
        if [ "$cap" -ge "$CHARGE_LIMIT" ]; then
            want_suspend="1"
        elif [ "$cap" -le "$resume_thresh" ]; then
            want_suspend="0"
        else
            want_suspend="$CHARGE_SUSPENDED"
        fi
    fi

    if [ "$CHARGE_NODE_TYPE" = "input_suspend" ]; then
        w "$CHARGE_NODE" "$want_suspend"
    elif [ "$CHARGE_NODE_TYPE" = "charging_enabled" ]; then
        if [ "$want_suspend" = "1" ]; then
            w "$CHARGE_NODE" "0"
        else
            w "$CHARGE_NODE" "1"
        fi
    fi
    CHARGE_SUSPENDED="$want_suspend"
}

# One-time boot baseline (preserve native Qualcomm cpuidle, mi_thermald & PowerKeeper)
apply_common_baseline() {
    # Kernel logging/tracing overhead reduction
    w /proc/sys/kernel/sched_schedstats 0
    w /proc/sys/kernel/printk_devkmsg off
    w /sys/kernel/tracing/tracing_on 0

    # Anti-stutter VM & RAM-aware MGLRU working-set protection
    w /proc/sys/vm/page-cluster 0
    w /proc/sys/vm/stat_interval 15
    w /proc/sys/vm/compaction_proactiveness 0
    w /proc/sys/vm/watermark_boost_factor 0
    w /proc/sys/vm/watermark_scale_factor 40
    w /sys/kernel/mm/lru_gen/min_ttl_ms "$MGLRU_TTL_MS"

    # SM8850 UFS 4.1 dynamic controller power saving
    if [ -n "$UFS_DIR" ]; then
        w "$UFS_DIR/clkgate_enable" 1
        w "$UFS_DIR/clkscale_enable" 1
        w "$UFS_DIR/auto_hibern8" 5000
    fi

    for blk in /sys/block/sd* /sys/block/dm-*; do
        [ -d "$blk/queue" ] || continue
        w "$blk/queue/iostats" 0
        w "$blk/queue/add_random" 0
    done

    # Conservative, proven TCP/UDP/IPv6 baseline (Chunghwa 4G LTE + Wi-Fi 6/7)
    w /proc/sys/net/core/rmem_default 524288
    w /proc/sys/net/core/wmem_default 524288
    w /proc/sys/net/ipv4/udp_rmem_min 16384
    w /proc/sys/net/ipv4/udp_wmem_min 16384
    w /proc/sys/net/netfilter/nf_conntrack_tcp_be_liberal 1
    w /proc/sys/net/netfilter/nf_conntrack_udp_timeout 45
    w /proc/sys/net/netfilter/nf_conntrack_udp_timeout_stream 180
    w /proc/sys/net/ipv4/ip_no_pmtu_disc 0
    w /proc/sys/net/ipv4/tcp_mtu_probing 1
    w /proc/sys/net/ipv6/conf/all/optimistic_dad 1
    w /proc/sys/net/ipv6/conf/default/optimistic_dad 1
    w /proc/sys/net/ipv6/conf/all/use_optimistic 1
    w /proc/sys/net/ipv6/conf/default/use_optimistic 1
    w /proc/sys/net/ipv4/tcp_frto 2
    w /proc/sys/net/ipv4/tcp_recovery 1
    w /proc/sys/net/ipv4/tcp_fastopen 3
    w /proc/sys/net/ipv4/tcp_sack 1
    w /proc/sys/net/ipv4/tcp_dsack 1
    w /proc/sys/net/ipv4/tcp_timestamps 1
    w /proc/sys/net/ipv4/tcp_window_scaling 1
    w /proc/sys/net/ipv4/tcp_slow_start_after_idle 0
    w /proc/sys/net/ipv4/tcp_keepalive_time 600
    w /proc/sys/net/ipv4/tcp_fin_timeout 15
    w /proc/sys/net/ipv4/tcp_tw_reuse 1
    w /proc/sys/net/core/rmem_max 4194304
    w /proc/sys/net/core/wmem_max 2097152
}

# Screen-off deep sleep profile (only place we constrain background aggressively)
apply_sleep_profile() {
    w /sys/module/workqueue/parameters/power_efficient Y
    [ -n "$UFS_DIR" ] && w "$UFS_DIR/auto_hibern8" 5000
    w_uclamp background cpu.uclamp.max 15
    w_uclamp system-background cpu.uclamp.max 15
    apply_net_stack fq_codel cubic
    apply_touch_controls daily
}

# Screen-on Daily / Video / TW Eco profile:
# Hands top-app/walt/core_ctl back to Qualcomm Perf HAL, ADPF & LTPO!
# Only gently caps background cgroups and tunes network/UFS/MGLRU.
apply_daily_profile() {
    net_override="$1"
    w /sys/module/workqueue/parameters/power_efficient Y
    [ -n "$UFS_DIR" ] && w "$UFS_DIR/auto_hibern8" 5000
    w /sys/kernel/mm/lru_gen/min_ttl_ms "$MGLRU_TTL_MS"
    w_uclamp background cpu.uclamp.max 30
    w_uclamp system-background cpu.uclamp.max 30

    case "$net_override" in
        weak_signal)
            apply_net_stack fq_codel westwood
            ;;
        crowded)
            apply_net_stack cake "$BBR_ALGO"
            ;;
        *)
            apply_net_stack fq_codel cubic
            ;;
    esac
    w /proc/sys/net/ipv4/tcp_ecn 2
    w /proc/sys/net/ipv4/tcp_autocorking 1
    apply_touch_controls daily
}

# Game profile with light/mid vs heavy 3D core tiering + thermal step-down (>41.5C)
apply_game_profile() {
    game_tier="$1"    # "light" or "heavy"
    temp_deci="$2"
    net_override="$3"

    [ -n "$UFS_DIR" ] && w "$UFS_DIR/auto_hibern8" 20000
    w /sys/kernel/mm/lru_gen/min_ttl_ms "$MGLRU_TTL_MS"
    w_uclamp background cpu.uclamp.max 20
    w_uclamp system-background cpu.uclamp.max 20

    # Thermal protection: above 41.5C (415 deci-C), step down Prime cores smoothly
    if [ "$temp_deci" -ge 415 ]; then
        w /sys/devices/system/cpu/cpu0/core_ctl/min_cpus 4
        w /sys/devices/system/cpu/cpu6/core_ctl/min_cpus 0
        THERMAL_STATE="step_down"
    elif [ "$game_tier" = "heavy" ]; then
        w /sys/devices/system/cpu/cpu0/core_ctl/min_cpus 6
        w /sys/devices/system/cpu/cpu6/core_ctl/min_cpus 2
        THERMAL_STATE="heavy_full"
    else
        # Light/mid games (e.g. 全明星街球派對 / 傳說對決): cap Prime cores for cool thermals
        w /sys/devices/system/cpu/cpu0/core_ctl/min_cpus 4
        w /sys/devices/system/cpu/cpu6/core_ctl/min_cpus 1
        THERMAL_STATE="light_capped"
    fi

    case "$net_override" in
        weak_signal) apply_net_stack fq_codel westwood ;;
        crowded)     apply_net_stack cake "$BBR_ALGO" ;;
        *)           apply_net_stack fq "$BBR_ALGO" ;;
    esac
    w /proc/sys/net/ipv4/tcp_ecn 0
    w /proc/sys/net/ipv4/tcp_autocorking 0
    w /proc/sys/net/ipv4/tcp_notsent_lowat 16384
    w /proc/sys/net/ipv4/tcp_limit_output_bytes 131072
    apply_touch_controls game
}

write_status() {
    NOW="$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null || echo 'unknown')"
    TEMP_DECI="$(get_batt_temp_deci)"
    TEMP_C="$((TEMP_DECI / 10)).$(( (TEMP_DECI < 0 ? -TEMP_DECI : TEMP_DECI) % 10 ))"
    BATT_CAP="$(get_batt_cap)"
    GUARD_VAL="$(cat "$GUARD_FILE" 2>/dev/null | tr -dc '0-9')"
    [ -z "$GUARD_VAL" ] && GUARD_VAL="0"

    PANEL_STR="n/a"
    [ -n "$MI_DISP_PANEL" ] && PANEL_STR="$(head -n 1 "$MI_DISP_PANEL" 2>/dev/null | tr -d '\r\n')"

    {
        echo "updated=$NOW"
        echo "version=2.0.0"
        echo "rom_type=$ROM_TYPE"
        echo "config_mode=$MODE"
        echo "active_profile=$CURRENT_PROFILE"
        echo "reason=$CURRENT_REASON"
        echo "screen_on=$SCREEN_ON"
        echo "fg_pkg=${CURRENT_FG:-idle}"
        echo "batt_temp_c=$TEMP_C"
        echo "batt_cap=$BATT_CAP"
        echo "thermal_state=${THERMAL_STATE:-normal}"
        echo "tcp_cong=$(cat /proc/sys/net/ipv4/tcp_congestion_control 2>/dev/null || echo n/a)"
        echo "bbr_algo=$BBR_ALGO"
        echo "default_qdisc=$(cat /proc/sys/net/core/default_qdisc 2>/dev/null || echo n/a)"
        echo "rfs_entries=$(cat /proc/sys/net/core/rps_sock_flow_entries 2>/dev/null || echo n/a)"
        echo "cpuidle_gov=$(cat /sys/devices/system/cpu/cpuidle/current_governor 2>/dev/null || echo n/a)"
        echo "mglru_min_ttl_ms=$(cat /sys/kernel/mm/lru_gen/min_ttl_ms 2>/dev/null || echo n/a)"
        echo "ufs_path=${UFS_DIR:-unsupported}"
        echo "ufs_auto_hibern8=$( [ -n "$UFS_DIR" ] && cat "$UFS_DIR/auto_hibern8" 2>/dev/null || echo n/a )"
        echo "touch_owner=${TOUCH_OWNER:-nezha_touchctl}"
        echo "mi_disp_support=$( [ -n "$MI_DISP_PARAM" ] && echo supported || echo unsupported )"
        echo "panel_info=$PANEL_STR"
        echo "hbm_throttled=${HBM_THROTTLED:-0}"
        echo "focus_ring_state=$FOCUS_RING_STATE"
        echo "charge_control=$( [ -n "$CHARGE_NODE" ] && echo "$CHARGE_NODE_TYPE" || echo unsupported )"
        echo "charge_suspended=$CHARGE_SUSPENDED"
        echo "boot_guard=$GUARD_VAL"
    } > "$STATUS_FILE"
}

# Re-evaluate active profile & hardware controls (called on event, timer, or SIGUSR1)
reconcile_state() {
    load_config
    temp_deci="$(get_batt_temp_deci)"
    apply_charge_control
    apply_display_controls "$temp_deci"
    apply_focus_ring_control "$CURRENT_FG"

    if [ "$SCREEN_ON" = "0" ]; then
        if [ "$CURRENT_PROFILE" != "sleep" ]; then
            CURRENT_PROFILE="sleep"
            CURRENT_REASON="screen_off"
            THERMAL_STATE="sleep"
            apply_sleep_profile
        fi
        write_status
        return 0
    fi

    net_ov="$NET_RESCUE"
    case "$MODE" in
        weak_signal|crowded)
            net_ov="$MODE"
            target="daily"
            reason="rescue_${MODE}"
            ;;
        game)
            target="game_heavy"
            reason="manual_game"
            ;;
        daily)
            target="daily"
            reason="manual_daily"
            ;;
        *)
            if is_game_turbo_active || pkg_in_list "$CURRENT_FG" "$HEAVY_GAMES_FILE"; then
                if pkg_in_list "$CURRENT_FG" "$HEAVY_GAMES_FILE"; then
                    target="game_heavy"
                    reason="heavy_game:${CURRENT_FG}"
                elif pkg_in_list "$CURRENT_FG" "$GAMES_FILE"; then
                    target="game_light"
                    reason="light_game:${CURRENT_FG}"
                else
                    target="game_light"
                    reason="game_turbo"
                fi
            elif pkg_in_list "$CURRENT_FG" "$GAMES_FILE"; then
                target="game_light"
                reason="light_game:${CURRENT_FG}"
            elif pkg_in_list "$CURRENT_FG" "$VIDEOS_FILE"; then
                target="daily"
                reason="video:${CURRENT_FG}"
            elif pkg_in_list "$CURRENT_FG" "$TW_APPS_FILE"; then
                target="daily"
                reason="tw_app:${CURRENT_FG}"
            else
                target="daily"
                reason="app:${CURRENT_FG:-idle}"
            fi
            ;;
    esac

    CURRENT_PROFILE="$target"
    CURRENT_REASON="$reason"
    case "$target" in
        game_heavy) apply_game_profile heavy "$temp_deci" "$net_ov" ;;
        game_light) apply_game_profile light "$temp_deci" "$net_ov" ;;
        *)
            THERMAL_STATE="normal"
            apply_daily_profile "$net_ov"
            ;;
    esac
    write_status
}

# Handle SIGUSR1 from WebUI / action.sh for immediate reload
RELOAD_FLAG=0
on_usr1() {
    RELOAD_FLAG=1
}
trap on_usr1 USR1

SCREEN_ON="1"
CURRENT_FG=""
CURRENT_PROFILE=""
CURRENT_REASON="boot_init"
THERMAL_STATE="normal"
TOUCH_OWNER="nezha_touchctl"
HBM_THROTTLED="0"

apply_common_baseline
reconcile_state

# Background lightweight 20s heartbeat for battery thermal / charge limit / WebUI USR1
(
    while true; do
        sleep 20
        kill -USR1 "$$" 2>/dev/null || exit 0
    done
) >/dev/null 2>&1 &

# Route B+ Event-Driven Main Loop via logcat -b events (zero dumpsys polling!)
while true; do
    logcat -b events -T 1 -v brief -s wm_set_resumed_activity screen_toggled 2>/dev/null | \
    while IFS= read -r line; do
        if [ "$RELOAD_FLAG" = "1" ]; then
            RELOAD_FLAG=0
            reconcile_state
        fi
        case "$line" in
            *screen_toggled*)
                # screen_toggled: 0 = off / AOD, 1 = on, 2 = unlocked
                val="${line##*screen_toggled: }"
                val="$(printf '%s' "$val" | tr -dc '0-9')"
                if [ "$val" = "0" ]; then
                    SCREEN_ON="0"
                else
                    SCREEN_ON="1"
                fi
                reconcile_state
                ;;
            *wm_set_resumed_activity*)
                # Format: [0,12345,com.pkg.name/.Activity,reason]
                pkg="$(printf '%s' "$line" | sed -n 's/.*,\([a-zA-Z0-9_.]*\)\/.*/\1/p')"
                if [ -n "$pkg" ] && [ "$pkg" != "$CURRENT_FG" ]; then
                    CURRENT_FG="$pkg"
                    reconcile_state
                fi
                ;;
        esac
    done
    # If logcat exits or is interrupted by USR1, reconcile and re-attach cleanly
    RELOAD_FLAG=0
    reconcile_state
    sleep 1
done
