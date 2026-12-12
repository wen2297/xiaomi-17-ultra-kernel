#!/system/bin/sh
# Nezha SM8850 Adaptive 4-Tier Kernel Tuner Daemon v1.3.0
# Dual-ROM Auto-Detect (Official HyperOS 4 & AOSP / LineageOS / PixelOS / Evolution X)
# Wi-Fi 6/7 Stability + Chunghwa Telecom 4G LTE + MGLRU/VM/UFS4.0 + Taiwan Popular Apps
# Pure POSIX /system/bin/sh (Android mksh compatible, zero JVM spawning in loop)

MODDIR="${0%/*}"
CFG_DIR="/data/adb/nezha_tuner"
MODE_FILE="$CFG_DIR/mode"
GAMES_FILE="$CFG_DIR/games.list"
VIDEOS_FILE="$CFG_DIR/videos.list"
TW_APPS_FILE="$CFG_DIR/tw_apps.list"
STATUS_FILE="$CFG_DIR/status.log"
PID_FILE="$CFG_DIR/daemon.pid"
TOUCHCTL="$MODDIR/bin/nezha_touchctl"
UFS_HIBERN8="/sys/devices/platform/soc/1d84000.ufshc/auto_hibern8"

mkdir -p "$CFG_DIR"
echo $$ > "$PID_FILE"

[ -f "$MODE_FILE" ] || echo "auto" > "$MODE_FILE"
[ -f "$GAMES_FILE" ] || cp -f "$MODDIR/games.list" "$GAMES_FILE" 2>/dev/null
[ -f "$VIDEOS_FILE" ] || cp -f "$MODDIR/videos.list" "$VIDEOS_FILE" 2>/dev/null
[ -f "$TW_APPS_FILE" ] || cp -f "$MODDIR/tw_apps.list" "$TW_APPS_FILE" 2>/dev/null

# Detect ROM environment once at startup: Official HyperOS vs AOSP / Custom ROM
MIUI_VER="$(getprop ro.miui.ui.version.name 2>/dev/null)"
OS_VER="$(getprop ro.mi.os.version.name 2>/dev/null)"
if [ -n "$MIUI_VER" ] || [ -n "$OS_VER" ]; then
    ROM_TYPE="hyperos"
else
    ROM_TYPE="aosp"
fi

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

# Live-apply qdisc, Wi-Fi txqueuelen, and multi-core RPS steering (cpu0-5 = 0x3f)
# on active Wi-Fi (wlan*) and 4G LTE (rmnet_data*) interfaces
apply_live_netif_tuning() {
    qdisc="$1"
    wlan_txq="$2"
    w /proc/sys/net/core/default_qdisc "$qdisc"

    for devpath in /sys/class/net/wlan* /sys/class/net/rmnet_data*; do
        [ -d "$devpath" ] || continue
        iface="${devpath##*/}"
        state="$(cat "$devpath/operstate" 2>/dev/null)"

        # Tune Wi-Fi transmit queue length to prevent driver-level Wi-Fi bufferbloat
        case "$iface" in
            wlan*) w "$devpath/tx_queue_len" "$wlan_txq" ;;
        esac

        # Steer RX packet softirqs across 6 efficiency-perf cores (0x3f = cpu0-5),
        # keeping Prime cores (cpu6-7) interference-free for UI/game main threads
        for rps in "$devpath"/queues/rx-*/rps_cpus; do
            [ -e "$rps" ] || continue
            cur_rps="$(cat "$rps" 2>/dev/null | tr -d '0 \r\n')"
            if [ -z "$cur_rps" ]; then
                w "$rps" 3f
            fi
        done

        if [ "$state" = "up" ] || [ "$state" = "unknown" ]; then
            if command -v tc >/dev/null 2>&1; then
                tc qdisc replace dev "$iface" root "$qdisc" >/dev/null 2>&1 || true
            fi
        fi
    done
}

# Toggle Wi-Fi power-save & DTIM/suspend behavior cleanly (Qualcomm FastConnect 7900)
set_wifi_powersave() {
    mode="$1" # "on" or "off"
    if command -v iw >/dev/null 2>&1; then
        iw dev wlan0 set power_save "$mode" >/dev/null 2>&1 || true
    fi
    if command -v wpa_cli >/dev/null 2>&1; then
        if [ "$mode" = "off" ]; then
            wpa_cli -i wlan0 driver SETPOWERMODE 0 >/dev/null 2>&1 || true
            wpa_cli -i wlan0 driver SETSUSPENDMODE 0 >/dev/null 2>&1 || true
        else
            wpa_cli -i wlan0 driver SETPOWERMODE 1 >/dev/null 2>&1 || true
        fi
    fi
}

log_status() {
    NOW="$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null || echo 'unknown')"
    WLAN_QDISC="n/a"
    RMNET_QDISC="n/a"
    if command -v tc >/dev/null 2>&1; then
        WLAN_QDISC="$(tc qdisc show dev wlan0 2>/dev/null | head -n 1 | awk '{print $2}')"
        for rmdev in /sys/class/net/rmnet_data*; do
            [ -d "$rmdev" ] || continue
            rname="${rmdev##*/}"
            rstate="$(cat "$rmdev/operstate" 2>/dev/null)"
            if [ "$rstate" = "up" ] || [ "$rstate" = "unknown" ]; then
                RMNET_QDISC="${rname}:$(tc qdisc show dev "$rname" 2>/dev/null | head -n 1 | awk '{print $2}')"
                break
            fi
        done
    fi
    {
        echo "updated=$NOW"
        echo "rom_type=$ROM_TYPE"
        echo "config_mode=$1"
        echo "active_profile=$2"
        echo "reason=$3"
        echo "cpuidle_gov=$(cat /sys/devices/system/cpu/cpuidle/current_governor 2>/dev/null || echo n/a)"
        echo "mglru_min_ttl_ms=$(cat /sys/kernel/mm/lru_gen/min_ttl_ms 2>/dev/null || echo n/a)"
        echo "ufs_auto_hibern8=$(cat "$UFS_HIBERN8" 2>/dev/null || echo n/a)"
        echo "tcp_cong=$(cat /proc/sys/net/ipv4/tcp_congestion_control 2>/dev/null || echo n/a)"
        echo "default_qdisc=$(cat /proc/sys/net/core/default_qdisc 2>/dev/null || echo n/a)"
        echo "wlan0_qdisc=${WLAN_QDISC:-n/a}"
        echo "wlan0_txqlen=$(cat /sys/class/net/wlan0/tx_queue_len 2>/dev/null || echo n/a)"
        echo "rmnet_4g_qdisc=${RMNET_QDISC:-n/a}"
        echo "udp_rmem_default=$(cat /proc/sys/net/core/rmem_default 2>/dev/null || echo n/a)"
        echo "tcp_limit_output_bytes=$(cat /proc/sys/net/ipv4/tcp_limit_output_bytes 2>/dev/null || echo n/a)"
        echo "conntrack_be_liberal=$(cat /proc/sys/net/netfilter/nf_conntrack_tcp_be_liberal 2>/dev/null || echo n/a)"
        echo "tcp_ecn=$(cat /proc/sys/net/ipv4/tcp_ecn 2>/dev/null || echo n/a)"
        echo "tcp_autocorking=$(cat /proc/sys/net/ipv4/tcp_autocorking 2>/dev/null || echo n/a)"
        echo "uclamp_topapp_min=$(cat /dev/cpuctl/top-app/cpu.uclamp.min 2>/dev/null || cat /sys/fs/cgroup/top-app/cpu.uclamp.min 2>/dev/null || echo n/a)"
        echo "uclamp_topapp_max=$(cat /dev/cpuctl/top-app/cpu.uclamp.max 2>/dev/null || cat /sys/fs/cgroup/top-app/cpu.uclamp.max 2>/dev/null || echo n/a)"
        echo "input_boost_ms=$(cat /proc/sys/walt/input_boost/input_boost_ms 2>/dev/null || echo n/a)"
        echo "kgsl_touch_wake=$(cat /sys/class/kgsl/kgsl-3d0/touch_wake 2>/dev/null || echo n/a)"
        echo "cpu0_min_cpus=$(cat /sys/devices/system/cpu/cpu0/core_ctl/min_cpus 2>/dev/null || echo n/a)"
        echo "cpu6_min_cpus=$(cat /sys/devices/system/cpu/cpu6/core_ctl/min_cpus 2>/dev/null || echo n/a)"
    } > "$STATUS_FILE"
}

# One-time boot baseline tuning (SM8850 + Wi-Fi 6/7 Stability + Chunghwa Telecom 4G LTE)
apply_common_baseline() {
    # 1. Switch cpuidle governor to TEO for deeper C-state efficiency
    if grep -qw 'teo' /sys/devices/system/cpu/cpuidle/available_governors 2>/dev/null; then
        w /sys/devices/system/cpu/cpuidle/current_governor teo
    fi

    # 2. Reduce kernel debug & scheduling stats overhead
    w /proc/sys/kernel/sched_schedstats 0
    w /proc/sys/kernel/printk_devkmsg off
    w /sys/kernel/tracing/tracing_on 0

    # 3. Anti-stutter VM & ZRAM baseline:
    #    - page-cluster=0 avoids multi-page readahead latency on ZRAM
    #    - compaction_proactiveness=0 stops background kcompactd0 CPU/frame spikes
    #    - watermark_boost_factor=0 avoids premature kswapd reclaim storms
    w /proc/sys/vm/page-cluster 0
    w /proc/sys/vm/stat_interval 15
    w /proc/sys/vm/compaction_proactiveness 0
    w /proc/sys/vm/watermark_boost_factor 0
    w /proc/sys/vm/watermark_scale_factor 40

    # 4. Disable unnecessary block device entropy & iostats overhead on UFS
    for blk in /sys/block/sd* /sys/block/dm-*; do
        [ -d "$blk/queue" ] || continue
        w "$blk/queue/iostats" 0
        w "$blk/queue/add_random" 0
    done

    # 5. Wi-Fi 6 / Wi-Fi 7 (MLO / A-MPDU) Stability & QUIC / Gaming UDP Optimization
    #    - 512KB default socket buffers prevent silent UDP packet drops in HTTP/3 QUIC
    #      (YouTube/IG/Threads/Shopee) and real-time UDP games (全明星街球派對/傳說對決)
    w /proc/sys/net/core/rmem_default 524288
    w /proc/sys/net/core/wmem_default 524288
    w /proc/sys/net/ipv4/udp_rmem_min 16384
    w /proc/sys/net/ipv4/udp_wmem_min 16384

    #    - Tolerate out-of-order ACKs from Wi-Fi 6/7 frame aggregation so conntrack
    #      never falsely drops healthy high-speed Wi-Fi streams
    w /proc/sys/net/netfilter/nf_conntrack_tcp_be_liberal 1
    w /proc/sys/net/netfilter/nf_conntrack_udp_timeout 45
    w /proc/sys/net/netfilter/nf_conntrack_udp_timeout_stream 180

    #    - Clean dual-interface (Wi-Fi + 4G) ARP isolation & Mesh Wi-Fi roaming stability
    w /proc/sys/net/ipv4/conf/all/arp_ignore 1
    w /proc/sys/net/ipv4/conf/default/arp_ignore 1
    w /proc/sys/net/ipv4/neigh/default/gc_stale_time 120
    w /proc/sys/net/ipv4/neigh/default/base_reachable_time_ms 60000
    w /proc/sys/net/ipv6/neigh/default/gc_stale_time 120
    w /proc/sys/net/ipv6/neigh/default/base_reachable_time_ms 60000

    # 6. Chunghwa Telecom (中華電信 4G LTE & HiNet Wi-Fi) Core Baseline
    w /proc/sys/net/ipv4/ip_no_pmtu_disc 0
    w /proc/sys/net/ipv4/tcp_mtu_probing 1

    # Instant IPv6 handover between CHT 4G and Wi-Fi (Optimistic DAD)
    w /proc/sys/net/ipv6/conf/all/optimistic_dad 1
    w /proc/sys/net/ipv6/conf/default/optimistic_dad 1
    w /proc/sys/net/ipv6/conf/all/use_optimistic 1
    w /proc/sys/net/ipv6/conf/default/use_optimistic 1

    # Wireless handover & MRT/HSR/elevator latency spike resilience (F-RTO + RACK-TLP)
    w /proc/sys/net/ipv4/tcp_frto 2
    w /proc/sys/net/ipv4/tcp_recovery 1
    w /proc/sys/net/ipv4/tcp_early_retrans 3
    w /proc/sys/net/ipv4/tcp_fastopen 3
    w /proc/sys/net/ipv4/tcp_sack 1
    w /proc/sys/net/ipv4/tcp_dsack 1
    w /proc/sys/net/ipv4/tcp_timestamps 1
    w /proc/sys/net/ipv4/tcp_window_scaling 1
    w /proc/sys/net/ipv4/tcp_slow_start_after_idle 0

    # CHT 4G RRC modem power-saving & fast short-connection reuse
    w /proc/sys/net/ipv4/tcp_keepalive_time 600
    w /proc/sys/net/ipv4/tcp_keepalive_intvl 60
    w /proc/sys/net/ipv4/tcp_keepalive_probes 5
    w /proc/sys/net/ipv4/tcp_fin_timeout 15
    w /proc/sys/net/ipv4/tcp_tw_reuse 1

    # Buffer ceilings calibrated for Wi-Fi + CHT 4G LTE without uplink bufferbloat
    w /proc/sys/net/core/rmem_max 4194304
    w /proc/sys/net/core/wmem_max 2097152
}

# Common power-saving network, I/O, MGLRU, UFS4.0, GPU & touch baseline
apply_powersave_base() {
    w /sys/module/workqueue/parameters/power_efficient Y
    w /sys/class/kgsl/kgsl-3d0/touch_wake 0

    # Protect 1000ms working-set pages via MGLRU to prevent app reload thrashing
    w /sys/kernel/mm/lru_gen/min_ttl_ms 1000
    # Fast 5ms UFS 4.0 link hibernation for idle/video power savings
    w "$UFS_HIBERN8" 5000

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

    # Wi-Fi (txq=1000) + CHT 4G LTE Daily/Video network: CUBIC + live fq_codel + passive ECN (2)
    apply_live_netif_tuning fq_codel 1000
    w /proc/sys/net/ipv4/tcp_congestion_control cubic
    w /proc/sys/net/ipv4/tcp_low_latency 0
    w /proc/sys/net/ipv4/tcp_autocorking 1
    w /proc/sys/net/ipv4/tcp_notsent_lowat 65536
    w /proc/sys/net/ipv4/tcp_limit_output_bytes 262144
    w /proc/sys/net/ipv4/tcp_ecn 2
    w /proc/sys/net/core/netdev_budget 300
    w /proc/sys/net/core/netdev_max_backlog 2048
    w /proc/sys/net/ipv4/tcp_rmem "4096 87380 4194304"
    w /proc/sys/net/ipv4/tcp_wmem "4096 32768 2097152"
    set_wifi_powersave on

    [ -x "$TOUCHCTL" ] && "$TOUCHCTL" daily >/dev/null 2>&1 || true
}

# Profile 1: Video Ultra Power-Saving (YouTube / Hami Video / 動畫瘋 / LINE TV / Netflix / Local)
apply_video_profile() {
    apply_powersave_base

    w /sys/devices/system/cpu/cpu0/core_ctl/min_cpus 2
    w /sys/devices/system/cpu/cpu6/core_ctl/min_cpus 0
    w /proc/sys/walt/sched_boost 0
    w /proc/sys/walt/sched_low_latency 0
    w /proc/sys/walt/sched_conservative_pl 1
    w /proc/sys/walt/sched_idle_enough 40
    w /proc/sys/walt/sched_min_task_util_for_boost 65
    w /proc/sys/walt/sched_min_task_util_for_colocation 40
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

    w_uclamp top-app cpu.uclamp.min 0
    w_uclamp top-app cpu.uclamp.max 65
    w_uclamp top-app cpu.uclamp.latency_sensitive 0
    w_uclamp foreground cpu.uclamp.min 0
    w_uclamp background cpu.uclamp.max 25
    w_uclamp system-background cpu.uclamp.max 25
}

# Profile 2: Taiwan High-Frequency Daily Apps Eco (LINE / Threads / IG / Shopee / momo / Dcard / PTT / Banks)
apply_tw_eco_profile() {
    apply_powersave_base

    w /sys/devices/system/cpu/cpu0/core_ctl/min_cpus 3
    w /sys/devices/system/cpu/cpu6/core_ctl/min_cpus 0
    w /proc/sys/walt/sched_boost 0
    w /proc/sys/walt/sched_low_latency 0
    w /proc/sys/walt/sched_conservative_pl 1
    w /proc/sys/walt/sched_idle_enough 38
    w /proc/sys/walt/sched_min_task_util_for_boost 60
    w /proc/sys/walt/sched_min_task_util_for_colocation 38
    w /proc/sys/walt/input_boost/input_boost_ms 25

    w /proc/sys/walt/cluster0/sched_topapp_updownmigrate "97 88"
    w /proc/sys/walt/cluster0/sched_foreground_updownmigrate "97 88"
    w /proc/sys/walt/cluster0/sched_background_updownmigrate "99 92"

    w /sys/devices/system/cpu/cpufreq/policy0/walt/up_rate_limit_us 1500
    w /sys/devices/system/cpu/cpufreq/policy0/walt/down_rate_limit_us 4500
    w /sys/devices/system/cpu/cpufreq/policy0/walt/hispeed_load 90
    w /sys/devices/system/cpu/cpufreq/policy0/walt/hispeed_freq 1152000
    w /sys/devices/system/cpu/cpufreq/policy0/walt/pl 0

    w /sys/devices/system/cpu/cpufreq/policy6/walt/up_rate_limit_us 3000
    w /sys/devices/system/cpu/cpufreq/policy6/walt/down_rate_limit_us 4000
    w /sys/devices/system/cpu/cpufreq/policy6/walt/hispeed_load 94
    w /sys/devices/system/cpu/cpufreq/policy6/walt/pl 0

    w_uclamp top-app cpu.uclamp.min 0
    w_uclamp top-app cpu.uclamp.max 75
    w_uclamp top-app cpu.uclamp.latency_sensitive 0
    w_uclamp foreground cpu.uclamp.min 0
    w_uclamp background cpu.uclamp.max 25
    w_uclamp system-background cpu.uclamp.max 25
}

# Profile 3: Daily Smooth Power-Saving (General Apps & Standby)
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

# Profile 4: Game Mode (High Touch Sampling + 跟手性 + Wi-Fi Zero-Sleep + CHT 4G Anti-Bufferbloat)
apply_game_profile() {
    # 1. Hardware Touch Sampling Rate & 跟手性 (works on both HyperOS & AOSP /dev/xiaomi-touch)
    [ -x "$TOUCHCTL" ] && "$TOUCHCTL" game >/dev/null 2>&1 || true

    # 2. GPU immediate touch wake & MGLRU 2500ms game asset protection + UFS 4.0 20ms hold
    w /sys/class/kgsl/kgsl-3d0/touch_wake 1
    w /sys/kernel/mm/lru_gen/min_ttl_ms 2500
    w "$UFS_HIBERN8" 20000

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

    # 5. Wi-Fi (txq=500 + zero-sleep) & CHT 4G LTE (rmnet_data*) Anti-Bufferbloat Gaming Network
    apply_live_netif_tuning fq 500
    w /proc/sys/net/ipv4/tcp_congestion_control bbr
    w /proc/sys/net/ipv4/tcp_low_latency 1
    w /proc/sys/net/ipv4/tcp_autocorking 0
    w /proc/sys/net/ipv4/tcp_notsent_lowat 16384
    w /proc/sys/net/ipv4/tcp_limit_output_bytes 131072
    w /proc/sys/net/ipv4/tcp_ecn 0
    w /proc/sys/net/core/netdev_budget 600
    w /proc/sys/net/core/netdev_max_backlog 2048
    w /proc/sys/net/ipv4/tcp_rmem "4096 87380 2097152"
    w /proc/sys/net/ipv4/tcp_wmem "4096 32768 1048576"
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
    # 1. Zero-overhead HyperOS Game Turbo & AOSP touch/game mode property checks
    if [ "$(getprop vendor.touch.game_mode 2>/dev/null)" = "1" ] || \
       [ "$(getprop persist.sys.miui.game.mode 2>/dev/null)" = "1" ] || \
       [ "$(getprop sys.perf.game_mode 2>/dev/null)" = "1" ] || \
       [ "$(getprop debug.game.mode 2>/dev/null)" = "1" ] || \
       [ "$(getprop persist.vendor.powerhal.gamemode 2>/dev/null)" = "1" ]; then
        AUTO_PROFILE="game"
        AUTO_REASON="${ROM_TYPE}_game_prop"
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

    if pkg_in_list "$FG_PKG" "$TW_APPS_FILE"; then
        AUTO_PROFILE="tw_eco"
        AUTO_REASON="tw_app:$FG_PKG"
        return 0
    fi

    AUTO_PROFILE="daily"
    AUTO_REASON="app:${FG_PKG:-idle}"
    return 0
}

# Main loop with anti-bounce hysteresis & live Wi-Fi <-> 4G handover tracking
apply_common_baseline
CURRENT_PROFILE=""
LAST_SCREEN="1"
LAST_NET_SIG=""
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

    NET_SIG="$(cat /sys/class/net/wlan*/operstate /sys/class/net/rmnet_data*/operstate 2>/dev/null | tr -d ' \r\n')"

    TARGET_PROFILE="daily"
    REASON="manual_daily"

    case "$CFG_MODE" in
        game)
            TARGET_PROFILE="game"
            REASON="manual_game"
            GAME_EXIT_STREAK=0
            ;;
        tw_eco)
            TARGET_PROFILE="tw_eco"
            REASON="manual_tw_eco"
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
            game)   apply_game_profile ;;
            video)  apply_video_profile ;;
            tw_eco) apply_tw_eco_profile ;;
            *)      apply_daily_profile ;;
        esac
        CURRENT_PROFILE="$TARGET_PROFILE"
        LAST_NET_SIG="$NET_SIG"
        log_status "$CFG_MODE" "$CURRENT_PROFILE" "$REASON"
    else
        if [ "$SCREEN_WOKE" = "1" ] && [ "$CURRENT_PROFILE" = "game" ]; then
            [ -x "$TOUCHCTL" ] && "$TOUCHCTL" game >/dev/null 2>&1 || true
        fi
        if [ "$NET_SIG" != "$LAST_NET_SIG" ]; then
            LAST_NET_SIG="$NET_SIG"
            if [ "$CURRENT_PROFILE" = "game" ]; then
                apply_live_netif_tuning fq 500
                set_wifi_powersave off
            else
                apply_live_netif_tuning fq_codel 1000
                set_wifi_powersave on
            fi
            log_status "$CFG_MODE" "$CURRENT_PROFILE" "${REASON}+net_handover"
        fi
    fi

    if [ "$CURRENT_PROFILE" = "game" ]; then
        sleep 4
    else
        sleep 6
    fi
done
