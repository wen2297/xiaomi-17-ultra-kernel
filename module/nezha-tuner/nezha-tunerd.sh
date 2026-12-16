#!/system/bin/sh
# Nezha SM8850 Adaptive Tuner Daemon v2.1.0 (FIFO Event-Driven Route B+)
# - Zero-fork shell built-in reads + app-switch deduplication (skip redundant daily/status writes)
# - Named pipe (events.fifo) + exec 3<> avoids subshell variable loss & SIGUSR1 races
# - Fixes screen-off charge limit auto-resume on "Not charging" / LAST_CHARGE_SUSPENDED=1
# - Dynamic ADIOS 3 latency tuning (lat_target_read / read_lat_target)
# - Aggressive screen-off UFS 1.5ms hibern8 + batched VM writeback + smart cpuidle (keep qcom-lpm)
# - Hardware health telemetry: io_sched, adios_read_node, core_min_cpus, pstore_crash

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
CHILD_PIDS_FILE="$CFG_DIR/child.pids"
FIFO_PATH="$CFG_DIR/events.fifo"
TOUCHCTL="$MODDIR/bin/nezha_touchctl"

mkdir -p "$CFG_DIR"
printf '%s\n' "$$" > "$PID_FILE"

[ -f "$GAMES_FILE" ] || cp -f "$MODDIR/games.list" "$GAMES_FILE" 2>/dev/null
[ -f "$HEAVY_GAMES_FILE" ] || cp -f "$MODDIR/games_heavy.list" "$HEAVY_GAMES_FILE" 2>/dev/null
[ -f "$VIDEOS_FILE" ] || cp -f "$MODDIR/videos.list" "$VIDEOS_FILE" 2>/dev/null
[ -f "$TW_APPS_FILE" ] || cp -f "$MODDIR/tw_apps.list" "$TW_APPS_FILE" 2>/dev/null

# Safe sysfs/procfs writer: chmod 644 only when file exists and is not writable
w() {
    [ -e "$1" ] || return 0
    if [ ! -w "$1" ]; then
        chmod 644 "$1" 2>/dev/null || true
    fi
    [ -w "$1" ] && printf '%s\n' "$2" > "$1" 2>/dev/null || true
}

# Pure-shell single-line reader (zero fork+exec)
read_line() {
    _rl_out=""
    if [ -r "$1" ]; then
        IFS= read -r _rl_out < "$1" 2>/dev/null || true
    fi
    _rl_out="${_rl_out%$(printf '\r')}"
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

# Dynamically probe ADIOS 3 latency nodes (prefer lat_target_read, fallback read_lat_target)
ADIOS_READ_NODE="n/a"
ADIOS_HAS_WIN="0"
if [ -e /sys/block/sda/queue/iosched/lat_target_read ]; then
    ADIOS_READ_NODE="lat_target_read"
elif [ -e /sys/block/sda/queue/iosched/read_lat_target ]; then
    ADIOS_READ_NODE="read_lat_target"
fi
[ -e /sys/block/sda/queue/iosched/global_latency_window ] && ADIOS_HAS_WIN="1"

# Compute RAM-aware MGLRU min_ttl_ms (12GB -> 1000ms, 16GB+ -> 1500ms)
MEM_KB="$(awk '/^MemTotal:/ {print $2; exit}' /proc/meminfo 2>/dev/null)"
if [ -n "$MEM_KB" ] && [ "$MEM_KB" -ge 14500000 ]; then
    MGLRU_TTL_MS="1500"
else
    MGLRU_TTL_MS="1000"
fi

# Safe probe: mi_disp sysfs path (nezha-w-oss mi_disp_sysfs.c)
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
    if [ -e "$cn" ]; then
        CHARGE_NODE="$cn"
        CHARGE_NODE_TYPE="input_suspend"
        break
    fi
done
if [ -z "$CHARGE_NODE" ] && [ -e /sys/class/power_supply/battery/charging_enabled ]; then
    CHARGE_NODE="/sys/class/power_supply/battery/charging_enabled"
    CHARGE_NODE_TYPE="charging_enabled"
fi

# Pure-shell battery readers (zero fork+exec)
get_batt_temp_deci() {
    read_line /sys/class/power_supply/battery/temp
    case "$_rl_out" in
        ""|*[!0-9-]*) printf '0' ;;
        *)           printf '%s' "$_rl_out" ;;
    esac
}

get_batt_cap() {
    read_line /sys/class/power_supply/battery/capacity
    case "$_rl_out" in
        ""|*[!0-9]*) printf '50' ;;
        *)           printf '%s' "$_rl_out" ;;
    esac
}

get_batt_status() {
    read_line /sys/class/power_supply/battery/status
    if [ -n "$_rl_out" ]; then
        printf '%s' "$_rl_out"
    else
        printf 'Unknown'
    fi
}

get_io_sched() {
    read_line /sys/block/sda/queue/scheduler
    case "$_rl_out" in
        *\[*\]*)
            _s="${_rl_out#*\[}"
            printf '%s' "${_s%%\]*}"
            ;;
        *)
            printf '%s' "${_rl_out:-n/a}"
            ;;
    esac
}

# Load unified WebUI config.env with mtime tracking
LAST_CFG_MTIME=""
load_config() {
    force_load="${1:-0}"
    cur_mtime=""
    if [ -f "$CFG_FILE" ]; then
        cur_mtime="$(stat -c '%Y' "$CFG_FILE" 2>/dev/null || echo '1')"
    fi
    if [ "$force_load" != "1" ] && [ -n "$LAST_CFG_MTIME" ] && [ "$cur_mtime" = "$LAST_CFG_MTIME" ]; then
        CFG_CHANGED="0"
        return 0
    fi
    CFG_CHANGED="1"
    LAST_CFG_MTIME="$cur_mtime"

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

# Delta-cached ADIOS 3 latency tuning across UFS sd* devices
LAST_ADIOS_SIG=""
apply_adios_tuning() {
    win_ns="$1"
    read_ns="$2"
    [ "$ADIOS_READ_NODE" = "n/a" ] && [ "$ADIOS_HAS_WIN" = "0" ] && return 0

    sig="${win_ns}|${read_ns}"
    [ "$sig" = "$LAST_ADIOS_SIG" ] && return 0

    for blk in /sys/block/sd*; do
        [ -d "$blk/queue/iosched" ] || continue
        [ "$ADIOS_HAS_WIN" = "1" ] && w "$blk/queue/iosched/global_latency_window" "$win_ns"
        [ "$ADIOS_READ_NODE" != "n/a" ] && w "$blk/queue/iosched/$ADIOS_READ_NODE" "$read_ns"
    done
    LAST_ADIOS_SIG="$sig"
}

# Delta-cached network stack: only re-apply tc qdisc when qdisc or cong actually changes
LAST_QDISC=""
LAST_CONG=""
apply_net_stack() {
    qdisc="$1"
    cong="$2"

    if [ "$qdisc" = "$LAST_QDISC" ] && [ "$cong" = "$LAST_CONG" ]; then
        return 0
    fi

    w /proc/sys/net/core/default_qdisc "$qdisc"
    w /proc/sys/net/ipv4/tcp_congestion_control "$cong"
    w /proc/sys/net/core/rps_sock_flow_entries 32768

    for devpath in /sys/class/net/wlan* /sys/class/net/rmnet_data*; do
        [ -d "$devpath" ] || continue
        iface="${devpath##*/}"
        read_line "$devpath/operstate"
        state="$_rl_out"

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

    LAST_QDISC="$qdisc"
    LAST_CONG="$cong"
}

# Delta-cached Wi-Fi power-save toggle across active wlan* interfaces
LAST_WIFI_PS=""
set_wifi_powersave() {
    ps_mode="$1" # "on" or "off"
    [ "$ps_mode" = "$LAST_WIFI_PS" ] && return 0

    for devpath in /sys/class/net/wlan*; do
        [ -d "$devpath" ] || continue
        iface="${devpath##*/}"
        read_line "$devpath/operstate"
        state="$_rl_out"
        [ "$state" = "up" ] || [ "$state" = "unknown" ] || continue

        if command -v iw >/dev/null 2>&1; then
            iw dev "$iface" set power_save "$ps_mode" >/dev/null 2>&1 || true
        fi
        if command -v wpa_cli >/dev/null 2>&1; then
            if [ "$ps_mode" = "off" ]; then
                wpa_cli -i "$iface" driver SETPOWERMODE 0 >/dev/null 2>&1 || true
            else
                wpa_cli -i "$iface" driver SETPOWERMODE 1 >/dev/null 2>&1 || true
            fi
        fi
    done
    LAST_WIFI_PS="$ps_mode"
}

# Check if HyperOS Game Turbo is actively controlling touch IC
is_game_turbo_active() {
    [ "$(getprop vendor.touch.game_mode 2>/dev/null)" = "1" ] || \
    [ "$(getprop persist.sys.miui.game.mode 2>/dev/null)" = "1" ]
}

# Delta-cached touch controls: avoids daily->300 reset-bounce on app switches
LAST_TOUCH_SIG=""
apply_touch_controls() {
    prof="$1"
    [ -x "$TOUCHCTL" ] || return 0

    if is_game_turbo_active; then
        TOUCH_OWNER="hyperos_game_turbo"
        LAST_TOUCH_SIG="game_turbo"
        return 0
    fi
    TOUCH_OWNER="nezha_touchctl"

    sig="${prof}|${TOUCH_RATE}|${TOUCH_WET}|${TOUCH_EDGE}"
    [ "$sig" = "$LAST_TOUCH_SIG" ] && return 0

    if [ "$prof" = "game" ]; then
        "$TOUCHCTL" game >/dev/null 2>&1 || true
    else
        case "$LAST_TOUCH_SIG" in
            game\|*|"") "$TOUCHCTL" daily >/dev/null 2>&1 || true ;;
        esac
        case "$TOUCH_RATE" in
            300|eco|auto) "$TOUCHCTL" rate "$TOUCH_RATE" >/dev/null 2>&1 || true ;;
        esac
    fi

    "$TOUCHCTL" wet "$TOUCH_WET" >/dev/null 2>&1 || true
    "$TOUCHCTL" edge "$TOUCH_EDGE" >/dev/null 2>&1 || true
    LAST_TOUCH_SIG="$sig"
}

# Delta-cached mi_disp controls: never writes 0 when feature was never enabled
LAST_DISP_HBM="0"
LAST_DISP_CABC="0"
LAST_DISP_DC="0"
apply_display_controls() {
    temp_deci="$1"
    [ -n "$MI_DISP_PARAM" ] || return 0

    eff_hbm="$DISP_HBM"
    if [ "$eff_hbm" = "1" ] && [ "$temp_deci" -ge 420 ]; then
        eff_hbm="0"
        HBM_THROTTLED="1"
    else
        HBM_THROTTLED="0"
    fi

    if [ "$eff_hbm" != "$LAST_DISP_HBM" ]; then
        w "$MI_DISP_PARAM" "1 ${eff_hbm}"
        LAST_DISP_HBM="$eff_hbm"
    fi
    if [ "$DISP_CABC" != "$LAST_DISP_CABC" ]; then
        w "$MI_DISP_PARAM" "28 ${DISP_CABC}"
        LAST_DISP_CABC="$DISP_CABC"
    fi
    if [ "$DISP_DC" != "$LAST_DISP_DC" ]; then
        w "$MI_DISP_PARAM" "8 ${DISP_DC}"
        LAST_DISP_DC="$DISP_DC"
    fi
}

# Delta-cached Leica focus_ring_bridge control (auto-restore native zoom in MiuiCamera)
LAST_FOCUS_RING="native"
apply_focus_ring_control() {
    fg="$1"
    [ -n "$FOCUS_RING_NODE" ] || return 0

    want_ring="native"
    case "$fg" in
        com.android.camera|com.miui.camera|com.xiaomi.camera*)
            want_ring="native"
            ;;
        *)
            case "$FOCUS_RING_MODE" in
                scroll|volume|brightness) want_ring="$FOCUS_RING_MODE" ;;
                *)                        want_ring="native" ;;
            esac
            ;;
    esac

    if [ "$want_ring" != "$LAST_FOCUS_RING" ]; then
        w "$FOCUS_RING_NODE" "$want_ring"
        LAST_FOCUS_RING="$want_ring"
    fi
}

# Delta-cached battery charge limit & bypass control (never writes 0 if never engaged)
LAST_CHARGE_SUSPENDED="0"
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
            want_suspend="$LAST_CHARGE_SUSPENDED"
        fi
    fi

    if [ "$want_suspend" != "$LAST_CHARGE_SUSPENDED" ]; then
        if [ "$CHARGE_NODE_TYPE" = "input_suspend" ]; then
            w "$CHARGE_NODE" "$want_suspend"
        elif [ "$CHARGE_NODE_TYPE" = "charging_enabled" ]; then
            if [ "$want_suspend" = "1" ]; then
                w "$CHARGE_NODE" "0"
            else
                w "$CHARGE_NODE" "1"
            fi
        fi
        LAST_CHARGE_SUSPENDED="$want_suspend"
    fi
}

# One-time boot baseline + cache stock core_ctl & TCP values + smart cpuidle fallback
ORIG_CPU0_MIN="0"
ORIG_CPU6_MIN="0"
ORIG_NOTSENT_LOWAT="131072"
ORIG_LIMIT_OUT="262144"

apply_common_baseline() {
    # Cache stock defaults BEFORE any game profile ever modifies them
    read_line /sys/devices/system/cpu/cpu0/core_ctl/min_cpus
    case "$_rl_out" in ""|*[!0-9]*) ;; *) ORIG_CPU0_MIN="$_rl_out" ;; esac
    read_line /sys/devices/system/cpu/cpu6/core_ctl/min_cpus
    case "$_rl_out" in ""|*[!0-9]*) ;; *) ORIG_CPU6_MIN="$_rl_out" ;; esac
    read_line /proc/sys/net/ipv4/tcp_notsent_lowat
    case "$_rl_out" in ""|*[!0-9]*) ;; *) ORIG_NOTSENT_LOWAT="$_rl_out" ;; esac
    read_line /proc/sys/net/ipv4/tcp_limit_output_bytes
    case "$_rl_out" in ""|*[!0-9]*) ;; *) ORIG_LIMIT_OUT="$_rl_out" ;; esac

    # Smart cpuidle governor: upgrade generic "menu" -> "teo", strictly preserve "qcom-lpm"
    read_line /sys/devices/system/cpu/cpuidle/current_governor
    if [ "$_rl_out" = "menu" ] && grep -qw 'teo' /sys/devices/system/cpu/cpuidle/available_governors 2>/dev/null; then
        w /sys/devices/system/cpu/cpuidle/current_governor teo
    fi

    w /proc/sys/kernel/sched_schedstats 0
    w /proc/sys/kernel/printk_devkmsg off
    w /sys/kernel/tracing/tracing_on 0

    w /proc/sys/vm/page-cluster 0
    w /proc/sys/vm/stat_interval 30
    w /proc/sys/vm/compaction_proactiveness 0
    w /proc/sys/vm/watermark_boost_factor 0
    w /proc/sys/vm/watermark_scale_factor 40
    w /sys/kernel/mm/lru_gen/min_ttl_ms "$MGLRU_TTL_MS"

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

restore_stock_core_and_tcp() {
    w /sys/devices/system/cpu/cpu0/core_ctl/min_cpus "$ORIG_CPU0_MIN"
    w /sys/devices/system/cpu/cpu6/core_ctl/min_cpus "$ORIG_CPU6_MIN"
    w /proc/sys/net/ipv4/tcp_notsent_lowat "$ORIG_NOTSENT_LOWAT"
    w /proc/sys/net/ipv4/tcp_limit_output_bytes "$ORIG_LIMIT_OUT"
}

# Screen-off deep sleep profile: aggressive 1.5ms UFS hibern8 + batched VM writeback
apply_sleep_profile() {
    restore_stock_core_and_tcp
    w /sys/module/workqueue/parameters/power_efficient Y
    [ -n "$UFS_DIR" ] && w "$UFS_DIR/auto_hibern8" 1500
    w /proc/sys/vm/stat_interval 60
    w /proc/sys/vm/dirty_writeback_centisecs 6000
    w /proc/sys/vm/dirty_expire_centisecs 3000
    apply_adios_tuning 20000000 2000000
    w_uclamp background cpu.uclamp.max 15
    w_uclamp system-background cpu.uclamp.max 15
    apply_net_stack fq_codel cubic
    set_wifi_powersave on
    apply_touch_controls daily
}

# Screen-on Daily profile: hands top-app/walt/core_ctl back to Qualcomm Perf HAL / ADPF / LTPO
apply_daily_profile() {
    net_override="$1"
    restore_stock_core_and_tcp
    w /sys/module/workqueue/parameters/power_efficient Y
    [ -n "$UFS_DIR" ] && w "$UFS_DIR/auto_hibern8" 5000
    w /proc/sys/vm/stat_interval 30
    w /proc/sys/vm/dirty_writeback_centisecs 1500
    w /proc/sys/vm/dirty_expire_centisecs 3000
    w /sys/kernel/mm/lru_gen/min_ttl_ms "$MGLRU_TTL_MS"
    apply_adios_tuning 20000000 2000000
    w_uclamp background cpu.uclamp.max 30
    w_uclamp system-background cpu.uclamp.max 30

    case "$net_override" in
        weak_signal) apply_net_stack fq_codel westwood ;;
        crowded)     apply_net_stack cake "$BBR_ALGO" ;;
        *)           apply_net_stack fq_codel cubic ;;
    esac
    w /proc/sys/net/ipv4/tcp_ecn 2
    w /proc/sys/net/ipv4/tcp_autocorking 1
    set_wifi_powersave on
    apply_touch_controls daily
}

# Game profile: core tiering + >41.5C thermal step-down + ADIOS 8ms/1ms + Wi-Fi zero-sleep
apply_game_profile() {
    game_tier="$1"
    temp_deci="$2"
    net_override="$3"

    [ -n "$UFS_DIR" ] && w "$UFS_DIR/auto_hibern8" 20000
    w /proc/sys/vm/stat_interval 15
    w /proc/sys/vm/dirty_writeback_centisecs 1500
    w /proc/sys/vm/dirty_expire_centisecs 3000
    w /sys/kernel/mm/lru_gen/min_ttl_ms "$MGLRU_TTL_MS"
    apply_adios_tuning 8000000 1000000
    w_uclamp background cpu.uclamp.max 20
    w_uclamp system-background cpu.uclamp.max 20

    if [ "$temp_deci" -ge 415 ]; then
        w /sys/devices/system/cpu/cpu0/core_ctl/min_cpus 4
        w /sys/devices/system/cpu/cpu6/core_ctl/min_cpus 0
        THERMAL_STATE="step_down"
    elif [ "$game_tier" = "heavy" ]; then
        w /sys/devices/system/cpu/cpu0/core_ctl/min_cpus 6
        w /sys/devices/system/cpu/cpu6/core_ctl/min_cpus 2
        THERMAL_STATE="heavy_full"
    else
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
    set_wifi_powersave off
    apply_touch_controls game
}

write_status() {
    NOW="$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null || echo 'unknown')"
    TEMP_DECI="$(get_batt_temp_deci)"
    TEMP_C="$((TEMP_DECI / 10)).$(( (TEMP_DECI < 0 ? -TEMP_DECI : TEMP_DECI) % 10 ))"
    BATT_CAP="$(get_batt_cap)"

    read_line "$GUARD_FILE"
    GUARD_VAL="${_rl_out:-0}"

    read_line /proc/sys/net/ipv4/tcp_congestion_control
    CUR_TCP="${_rl_out:-n/a}"
    read_line /proc/sys/net/core/default_qdisc
    CUR_QDISC="${_rl_out:-n/a}"
    read_line /proc/sys/net/core/rps_sock_flow_entries
    CUR_RFS="${_rl_out:-n/a}"
    read_line /sys/devices/system/cpu/cpuidle/current_governor
    CUR_IDLE="${_rl_out:-n/a}"
    read_line /sys/kernel/mm/lru_gen/min_ttl_ms
    CUR_MGLRU="${_rl_out:-n/a}"

    CUR_H8="n/a"
    if [ -n "$UFS_DIR" ]; then
        read_line "$UFS_DIR/auto_hibern8"
        CUR_H8="${_rl_out:-n/a}"
    fi

    read_line /sys/devices/system/cpu/cpu0/core_ctl/min_cpus
    C0_MIN="${_rl_out:-n/a}"
    read_line /sys/devices/system/cpu/cpu6/core_ctl/min_cpus
    C6_MIN="${_rl_out:-n/a}"

    IO_SCHED="$(get_io_sched)"
    if [ -s /sys/fs/pstore/console-ramoops-0 ]; then
        PSTORE_CRASH="detected"
    else
        PSTORE_CRASH="clean"
    fi

    PANEL_STR="n/a"
    if [ -n "$MI_DISP_PANEL" ]; then
        read_line "$MI_DISP_PANEL"
        PANEL_STR="${_rl_out:-n/a}"
    fi

    {
        echo "updated=$NOW"
        echo "version=2.1.0"
        echo "rom_type=$ROM_TYPE"
        echo "config_mode=$MODE"
        echo "active_profile=$CURRENT_PROFILE"
        echo "reason=$CURRENT_REASON"
        echo "screen_on=$SCREEN_ON"
        echo "fg_pkg=${CURRENT_FG:-idle}"
        echo "batt_temp_c=$TEMP_C"
        echo "batt_cap=$BATT_CAP"
        echo "thermal_state=${THERMAL_STATE:-normal}"
        echo "tcp_cong=$CUR_TCP"
        echo "bbr_algo=$BBR_ALGO"
        echo "default_qdisc=$CUR_QDISC"
        echo "wifi_powersave=${LAST_WIFI_PS:-n/a}"
        echo "rfs_entries=$CUR_RFS"
        echo "io_sched=$IO_SCHED"
        echo "adios_read_node=$ADIOS_READ_NODE"
        echo "core_min_cpus=${C0_MIN}/${C6_MIN}"
        echo "cpuidle_gov=$CUR_IDLE"
        echo "mglru_min_ttl_ms=$CUR_MGLRU"
        echo "ufs_path=${UFS_DIR:-unsupported}"
        echo "ufs_auto_hibern8=$CUR_H8"
        echo "touch_owner=${TOUCH_OWNER:-nezha_touchctl}"
        echo "mi_disp_support=$( [ -n "$MI_DISP_PARAM" ] && echo supported || echo unsupported )"
        echo "panel_info=$PANEL_STR"
        echo "hbm_throttled=${HBM_THROTTLED:-0}"
        echo "focus_ring_state=$FOCUS_RING_STATE"
        echo "charge_control=$( [ -n "$CHARGE_NODE" ] && echo "$CHARGE_NODE_TYPE" || echo unsupported )"
        echo "charge_suspended=$LAST_CHARGE_SUSPENDED"
        echo "pstore_crash=$PSTORE_CRASH"
        echo "boot_guard=$GUARD_VAL"
    } > "$STATUS_FILE"
}

LAST_APPLIED_PROFILE=""
LAST_APPLIED_NET_OV=""

reconcile_state() {
    force_apply="${1:-0}"
    load_config "$force_apply"

    if [ "$SCREEN_ON" = "0" ]; then
        if [ "$LAST_APPLIED_PROFILE" != "sleep" ] || [ "$force_apply" = "1" ]; then
            temp_deci="$(get_batt_temp_deci)"
            apply_charge_control
            apply_display_controls "$temp_deci"
            CURRENT_PROFILE="sleep"
            CURRENT_REASON="screen_off"
            THERMAL_STATE="sleep"
            apply_sleep_profile
            LAST_APPLIED_PROFILE="sleep"
            LAST_APPLIED_NET_OV="sleep"
            write_status
        fi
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

    # App-switch deduplication: when profile, net override & config are unchanged,
    # only update focus_ring_bridge and skip redundant sysfs/status.log writes!
    if [ "$force_apply" != "1" ] && [ "$CFG_CHANGED" = "0" ] && \
       [ "$target" = "$LAST_APPLIED_PROFILE" ] && [ "$net_ov" = "$LAST_APPLIED_NET_OV" ]; then
        apply_focus_ring_control "$CURRENT_FG"
        return 0
    fi

    temp_deci="$(get_batt_temp_deci)"
    apply_charge_control
    apply_display_controls "$temp_deci"
    apply_focus_ring_control "$CURRENT_FG"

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
    LAST_APPLIED_PROFILE="$target"
    LAST_APPLIED_NET_OV="$net_ov"
    write_status
}

# Lightweight TICK handler (45s):
# - Screen-off: zero wakeup when Discharging & not suspended; always run charge control on
#   Charging / Full / "Not charging" / LAST_CHARGE_SUSPENDED=1 so auto-resume works reliably!
handle_tick() {
    if [ "$SCREEN_ON" = "0" ]; then
        bstat="$(get_batt_status)"
        if [ "$bstat" = "Discharging" ] && [ "$LAST_CHARGE_SUSPENDED" = "0" ]; then
            return 0
        fi
        case "$bstat" in
            Charging|Full|"Not charging")
                prev_chg="$LAST_CHARGE_SUSPENDED"
                apply_charge_control
                [ "$LAST_CHARGE_SUSPENDED" != "$prev_chg" ] && write_status
                ;;
            *)
                if [ "$LAST_CHARGE_SUSPENDED" = "1" ]; then
                    prev_chg="$LAST_CHARGE_SUSPENDED"
                    apply_charge_control
                    [ "$LAST_CHARGE_SUSPENDED" != "$prev_chg" ] && write_status
                fi
                ;;
        esac
        return 0
    fi

    temp_deci="$(get_batt_temp_deci)"
    prev_hbm="$LAST_DISP_HBM"
    prev_chg="$LAST_CHARGE_SUSPENDED"
    prev_therm="$THERMAL_STATE"

    apply_charge_control
    apply_display_controls "$temp_deci"

    if [ "$CURRENT_PROFILE" = "game_heavy" ] || [ "$CURRENT_PROFILE" = "game_light" ]; then
        if [ "$temp_deci" -ge 415 ] && [ "$THERMAL_STATE" != "step_down" ]; then
            w /sys/devices/system/cpu/cpu0/core_ctl/min_cpus 4
            w /sys/devices/system/cpu/cpu6/core_ctl/min_cpus 0
            THERMAL_STATE="step_down"
        elif [ "$temp_deci" -lt 400 ] && [ "$THERMAL_STATE" = "step_down" ]; then
            if [ "$CURRENT_PROFILE" = "game_heavy" ]; then
                w /sys/devices/system/cpu/cpu0/core_ctl/min_cpus 6
                w /sys/devices/system/cpu/cpu6/core_ctl/min_cpus 2
                THERMAL_STATE="heavy_full"
            else
                w /sys/devices/system/cpu/cpu0/core_ctl/min_cpus 4
                w /sys/devices/system/cpu/cpu6/core_ctl/min_cpus 1
                THERMAL_STATE="light_capped"
            fi
        fi
    fi

    if [ "$LAST_DISP_HBM" != "$prev_hbm" ] || \
       [ "$LAST_CHARGE_SUSPENDED" != "$prev_chg" ] || \
       [ "$THERMAL_STATE" != "$prev_therm" ]; then
        write_status
    fi
}

# Setup named pipe (FIFO) and background producers with clean teardown
rm -f "$FIFO_PATH"
mkfifo "$FIFO_PATH"
chmod 600 "$FIFO_PATH"
exec 3<>"$FIFO_PATH"

LOGCAT_WRITER_PID=""
TICK_WRITER_PID=""

cleanup() {
    [ -n "$LOGCAT_WRITER_PID" ] && kill "$LOGCAT_WRITER_PID" 2>/dev/null || true
    [ -n "$TICK_WRITER_PID" ] && kill "$TICK_WRITER_PID" 2>/dev/null || true
    rm -f "$CHILD_PIDS_FILE" "$FIFO_PATH"
}
trap cleanup EXIT TERM INT

SCREEN_ON="1"
CURRENT_FG=""
CURRENT_PROFILE=""
CURRENT_REASON="boot_init"
THERMAL_STATE="normal"
TOUCH_OWNER="nezha_touchctl"
HBM_THROTTLED="0"
CFG_CHANGED="1"

apply_common_baseline
reconcile_state 1

# Producer 1: auto-reconnecting logcat events writer -> FIFO
(
    while true; do
        logcat -b events -T 1 -v brief -s wm_set_resumed_activity screen_toggled 2>/dev/null >&3
        sleep 2
    done
) >/dev/null 2>&1 &
LOGCAT_WRITER_PID=$!

# Producer 2: 45-second lightweight heartbeat -> FIFO
(
    while true; do
        sleep 45
        printf 'TICK\n' >&3 2>/dev/null || exit 0
    done
) >/dev/null 2>&1 &
TICK_WRITER_PID=$!

printf '%s\n%s\n' "$LOGCAT_WRITER_PID" "$TICK_WRITER_PID" > "$CHILD_PIDS_FILE"

# Main zero-polling blocking event loop reading directly from FD 3
while IFS= read -r line <&3; do
    case "$line" in
        RELOAD)
            reconcile_state 1
            ;;
        TICK)
            handle_tick
            ;;
        *screen_toggled*)
            val="${line##*screen_toggled: }"
            val="$(printf '%s' "$val" | tr -dc '0-9')"
            if [ "$val" = "0" ]; then
                SCREEN_ON="0"
            else
                SCREEN_ON="1"
            fi
            reconcile_state 1
            ;;
        *wm_set_resumed_activity*)
            pkg="$(printf '%s' "$line" | sed -n 's/.*\[\([0-9]*,\)\{1,2\}\([a-zA-Z0-9_.]*\)\/.*/\2/p')"
            if [ -n "$pkg" ] && [ "$pkg" != "$CURRENT_FG" ]; then
                CURRENT_FG="$pkg"
                reconcile_state 0
            fi
            ;;
    esac
done
