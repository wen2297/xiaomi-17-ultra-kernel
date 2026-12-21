#!/system/bin/sh
# Nezha SM8850 Adaptive Tuner v2.3.0 — Lightweight One-Shot Apply & Focus-Ring Mapper
# Zero polling, zero charging/MCA control, zero app lists or ROM-overlapping tunables.
# Usage: nezha-tunerd.sh [--apply | --stop]

ACTION="${1:---apply}"
case "$ACTION" in
    --apply|--stop) ;;
    *)
        printf 'Usage: %s [--apply | --stop]\n' "$0" >&2
        exit 1
        ;;
esac

MODDIR="${0%/*}"
CFG_DIR="/data/adb/nezha_tuner"
CFG_FILE="$CFG_DIR/config.env"
STATUS_FILE="$CFG_DIR/status.log"
GUARD_FILE="$CFG_DIR/boot_guard"
ORIG_IO_SCHED_FILE="$CFG_DIR/orig_io_sched"
ORIG_NET_FILE="$CFG_DIR/orig_net.env"
DISP_STATE_FILE="$CFG_DIR/disp_state.env"
ZRAM_INIT_LOG="$CFG_DIR/zram_init.log"
RING_PID_FILE="$CFG_DIR/ring.pid"
RING_CAM_PID_FILE="$CFG_DIR/ring_cam.pid"
RING_PAUSED_FILE="$CFG_DIR/ring_paused"
LEGACY_PID_FILE="$CFG_DIR/daemon.pid"
LEGACY_CHILD_FILE="$CFG_DIR/child.pids"
LEGACY_FIFO_PATH="$CFG_DIR/events.fifo"
TOUCHCTL="$MODDIR/bin/nezha_touchctl"

mkdir -p "$CFG_DIR" 2>/dev/null || exit 1

# Pure-shell single-line reader (zero fork+exec)
read_line() {
    _rl_out=""
    if [ -r "$1" ]; then
        IFS= read -r _rl_out < "$1" 2>/dev/null || true
    fi
    _rl_out="${_rl_out%$(printf '\r')}"
}

# Safe sysfs/procfs writer (never used on MCA nodes)
w() {
    [ -e "$1" ] || return 0
    if [ ! -w "$1" ]; then
        chmod 644 "$1" 2>/dev/null || true
    fi
    [ -w "$1" ] && printf '%s\n' "$2" > "$1" 2>/dev/null || true
}

w_rc() {
    [ -e "$1" ] || return 1
    if [ ! -w "$1" ]; then
        chmod 644 "$1" 2>/dev/null || true
    fi
    [ -w "$1" ] || return 1
    printf '%s\n' "$2" > "$1" 2>/dev/null
}

extract_active_token() {
    case "$1" in
        *\[*\]*)
            _s="${1#*\[}"
            printf '%s' "${_s%%\]*}"
            ;;
        *)
            printf '%s' "${1:-n/a}"
            ;;
    esac
}

# Dynamically probe Leica focus_ring_bridge input event node
FOCUS_RING_EVENT=""
probe_focus_ring() {
    FOCUS_RING_EVENT=""
    _rin=0
    if [ -r /proc/bus/input/devices ]; then
        while IFS= read -r _l; do
            case "$_l" in
                N:*focus_ring_bridge*) _rin=1 ;;
                H:\ Handlers=*)
                    if [ "$_rin" = "1" ]; then
                        for _tok in ${_l#H: Handlers=}; do
                            case "$_tok" in event*) FOCUS_RING_EVENT="/dev/input/$_tok" ;; esac
                        done
                        _rin=0
                    fi
                    ;;
                "") _rin=0 ;;
            esac
        done < /proc/bus/input/devices
    fi
    if [ -z "$FOCUS_RING_EVENT" ]; then
        for _ev in /sys/devices/platform/soc/soc:xiaomi_focus_ring/input/input*/event*; do
            [ -e "$_ev" ] && FOCUS_RING_EVENT="/dev/input/${_ev##*/}" && break
        done
    fi
    if [ -n "$FOCUS_RING_EVENT" ]; then
        FOCUS_RING_STATE="detected"
    elif grep -qw 'focus_ring_bridge' /proc/modules 2>/dev/null; then
        FOCUS_RING_STATE="module_loaded"
    else
        FOCUS_RING_STATE="unsupported"
    fi
}

kill_verified_pid() {
    _kp="$1"
    case "$_kp" in ""|*[!0-9]*) return 0 ;; esac
    [ "$_kp" = "$$" ] && return 0
    if [ -r "/proc/$_kp/cmdline" ]; then
        _kcmd="$(tr '\0' ' ' < "/proc/$_kp/cmdline" 2>/dev/null)"
        case "$_kcmd" in
            *nezha-tunerd.sh*|*sh*|*getevent*|*logcat*|*sleep*)
                pkill -P "$_kp" getevent 2>/dev/null || true
                pkill -P "$_kp" logcat 2>/dev/null || true
                kill "$_kp" 2>/dev/null || true
                ;;
        esac
    fi
}

stop_ring_watchers() {
    if [ -f "$LEGACY_CHILD_FILE" ]; then
        while IFS= read -r _cpid || [ -n "$_cpid" ]; do
            kill_verified_pid "$_cpid"
        done < "$LEGACY_CHILD_FILE"
    fi
    for _pf in "$RING_PID_FILE" "$RING_CAM_PID_FILE" "$LEGACY_PID_FILE"; do
        if [ -f "$_pf" ]; then
            read_line "$_pf"
            kill_verified_pid "$_rl_out"
        fi
    done
    if [ -n "$FOCUS_RING_EVENT" ]; then
        pkill -f "getevent -q $FOCUS_RING_EVENT" 2>/dev/null || true
    fi
    rm -f "$RING_PID_FILE" "$RING_CAM_PID_FILE" "$RING_PAUSED_FILE" \
          "$LEGACY_PID_FILE" "$LEGACY_CHILD_FILE" "$LEGACY_FIFO_PATH"
}

# Parse 8-hex-digit 32-bit signed value safely on both 32-bit mksh and 64-bit sh
parse_s32_hex() {
    _h="$1"
    case "$_h" in
        [0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F]) ;;
        *) _s32=0; return 1 ;;
    esac
    _lo="$((0x${_h#????}))"
    _hi="$((0x${_h%????}))"
    if [ "$_hi" -ge 32768 ]; then
        _hi=$((_hi - 65536))
    fi
    _s32=$((_hi * 65536 + _lo))
    return 0
}

# Strict 12-key configuration loader
load_config() {
    TOUCH_RATE="auto"
    TOUCH_WET="0"
    TOUCH_EDGE="1"
    DISP_HBM="0"
    DISP_CABC="0"
    DISP_DC="0"
    FOCUS_RING_MODE="off"
    RING_CAMERA_RELEASE="1"
    DAILY_NET_PROFILE="bbr3_fq"
    CHT_TUNE="1"
    IO_SCHED_ADIOS="1"
    ZRAM_ALGO="lz4"

    if [ -r "$CFG_FILE" ]; then
        while IFS='=' read -r k v || [ -n "$k" ]; do
            case "$k" in
                ""|\#*) continue ;;
            esac
            v="${v%$(printf '\r')}"
            case "$k" in
                TOUCH_RATE)
                    case "$v" in auto|300|eco) TOUCH_RATE="$v" ;; esac
                    ;;
                TOUCH_WET)
                    case "$v" in 0|1) TOUCH_WET="$v" ;; esac
                    ;;
                TOUCH_EDGE)
                    case "$v" in 0|1|2|3) TOUCH_EDGE="$v" ;; esac
                    ;;
                DISP_HBM)
                    case "$v" in 0|1) DISP_HBM="$v" ;; esac
                    ;;
                DISP_CABC)
                    case "$v" in 0|1) DISP_CABC="$v" ;; esac
                    ;;
                DISP_DC)
                    case "$v" in 0|1) DISP_DC="$v" ;; esac
                    ;;
                FOCUS_RING_MODE)
                    case "$v" in off|scroll|volume|brightness) FOCUS_RING_MODE="$v" ;; esac
                    ;;
                RING_CAMERA_RELEASE)
                    case "$v" in 0|1) RING_CAMERA_RELEASE="$v" ;; esac
                    ;;
                DAILY_NET_PROFILE)
                    case "$v" in bbr3_fq|cubic_fq_codel|stock) DAILY_NET_PROFILE="$v" ;; esac
                    ;;
                CHT_TUNE)
                    case "$v" in 0|1) CHT_TUNE="$v" ;; esac
                    ;;
                IO_SCHED_ADIOS)
                    case "$v" in 0|1) IO_SCHED_ADIOS="$v" ;; esac
                    ;;
                ZRAM_ALGO)
                    case "$v" in lz4|lzo-rle|zstd|stock) ZRAM_ALGO="$v" ;; esac
                    ;;
            esac
        done < "$CFG_FILE"
    fi
}

# Active default-route interface only (never iterate rmnet_data*: protects VoLTE/VoWiFi IMS)
get_active_iface() {
    _ai=""
    _out="$(ip route get 1.1.1.1 2>/dev/null)"
    [ -n "$_out" ] || _out="$(ip route show default 2>/dev/null)"
    _prev=""
    for _tok in $_out; do
        if [ "$_prev" = "dev" ]; then
            _ai="$_tok"
            break
        fi
        _prev="$_tok"
    done
    printf '%s' "$_ai"
}

cong_avail() {
    read_line /proc/sys/net/ipv4/tcp_available_congestion_control
    case " $_rl_out " in
        *" $1 "*) return 0 ;;
    esac
    return 1
}

probe_net_algos() {
    if cong_avail bbr3; then
        BBR_ALGO="bbr3"
    elif cong_avail bbr; then
        BBR_ALGO="bbr"
    else
        BBR_ALGO="cubic"
    fi
    CUBIC_ALGO="cubic"
    cong_avail cubic || CUBIC_ALGO="$BBR_ALGO"
}

ORIG_TCP_CONG="cubic"
ORIG_DEFAULT_QDISC="fq_codel"
ORIG_KA_TIME="7200"
ORIG_KA_INTVL="75"
ORIG_KA_PROBES="9"
ORIG_TCP_MTU_PROBING="0"
ORIG_TCP_ECN="2"
ORIG_TCP_SLOW_START="1"

load_orig_net() {
    [ -r "$ORIG_NET_FILE" ] || return 1
    while IFS='=' read -r _k _v || [ -n "$_k" ]; do
        _v="${_v%$(printf '\r')}"
        case "$_k" in
            ORIG_TCP_CONG)        [ -n "$_v" ] && ORIG_TCP_CONG="$_v" ;;
            ORIG_DEFAULT_QDISC)   [ -n "$_v" ] && ORIG_DEFAULT_QDISC="$_v" ;;
            ORIG_KA_TIME)         case "$_v" in ""|*[!0-9]*) ;; *) ORIG_KA_TIME="$_v" ;; esac ;;
            ORIG_KA_INTVL)        case "$_v" in ""|*[!0-9]*) ;; *) ORIG_KA_INTVL="$_v" ;; esac ;;
            ORIG_KA_PROBES)       case "$_v" in ""|*[!0-9]*) ;; *) ORIG_KA_PROBES="$_v" ;; esac ;;
            ORIG_TCP_MTU_PROBING) case "$_v" in ""|*[!0-9]*) ;; *) ORIG_TCP_MTU_PROBING="$_v" ;; esac ;;
            ORIG_TCP_ECN)         case "$_v" in ""|*[!0-9]*) ;; *) ORIG_TCP_ECN="$_v" ;; esac ;;
            ORIG_TCP_SLOW_START)  case "$_v" in ""|*[!0-9]*) ;; *) ORIG_TCP_SLOW_START="$_v" ;; esac ;;
        esac
    done < "$ORIG_NET_FILE"
    return 0
}

save_orig_net() {
    if load_orig_net; then
        return 0
    fi
    read_line /proc/sys/net/ipv4/tcp_congestion_control
    [ -n "$_rl_out" ] && ORIG_TCP_CONG="$_rl_out"
    read_line /proc/sys/net/core/default_qdisc
    [ -n "$_rl_out" ] && ORIG_DEFAULT_QDISC="$_rl_out"
    read_line /proc/sys/net/ipv4/tcp_keepalive_time
    case "$_rl_out" in ""|*[!0-9]*) ;; *) ORIG_KA_TIME="$_rl_out" ;; esac
    read_line /proc/sys/net/ipv4/tcp_keepalive_intvl
    case "$_rl_out" in ""|*[!0-9]*) ;; *) ORIG_KA_INTVL="$_rl_out" ;; esac
    read_line /proc/sys/net/ipv4/tcp_keepalive_probes
    case "$_rl_out" in ""|*[!0-9]*) ;; *) ORIG_KA_PROBES="$_rl_out" ;; esac
    read_line /proc/sys/net/ipv4/tcp_mtu_probing
    case "$_rl_out" in ""|*[!0-9]*) ;; *) ORIG_TCP_MTU_PROBING="$_rl_out" ;; esac
    read_line /proc/sys/net/ipv4/tcp_ecn
    case "$_rl_out" in ""|*[!0-9]*) ;; *) ORIG_TCP_ECN="$_rl_out" ;; esac
    read_line /proc/sys/net/ipv4/tcp_slow_start_after_idle
    case "$_rl_out" in ""|*[!0-9]*) ;; *) ORIG_TCP_SLOW_START="$_rl_out" ;; esac

    {
        printf 'ORIG_TCP_CONG=%s\n' "$ORIG_TCP_CONG"
        printf 'ORIG_DEFAULT_QDISC=%s\n' "$ORIG_DEFAULT_QDISC"
        printf 'ORIG_KA_TIME=%s\n' "$ORIG_KA_TIME"
        printf 'ORIG_KA_INTVL=%s\n' "$ORIG_KA_INTVL"
        printf 'ORIG_KA_PROBES=%s\n' "$ORIG_KA_PROBES"
        printf 'ORIG_TCP_MTU_PROBING=%s\n' "$ORIG_TCP_MTU_PROBING"
        printf 'ORIG_TCP_ECN=%s\n' "$ORIG_TCP_ECN"
        printf 'ORIG_TCP_SLOW_START=%s\n' "$ORIG_TCP_SLOW_START"
    } > "${ORIG_NET_FILE}.tmp" 2>/dev/null && mv -f "${ORIG_NET_FILE}.tmp" "$ORIG_NET_FILE" 2>/dev/null || true
}

apply_qdisc_active_iface() {
    _qd="$1"
    if [ -n "$ACTIVE_IFACE" ] && command -v tc >/dev/null 2>&1; then
        tc qdisc replace dev "$ACTIVE_IFACE" root "$_qd" >/dev/null 2>&1 || true
    fi
}

apply_net_policy() {
    save_orig_net
    probe_net_algos
    ACTIVE_IFACE="$(get_active_iface)"

    case "$DAILY_NET_PROFILE" in
        cubic_fq_codel)
            _want_cong="$CUBIC_ALGO"
            _want_qdisc="fq_codel"
            ;;
        stock)
            _want_cong="$ORIG_TCP_CONG"
            _want_qdisc="$ORIG_DEFAULT_QDISC"
            ;;
        *)
            _want_cong="$BBR_ALGO"
            _want_qdisc="fq"
            ;;
    esac

    w /proc/sys/net/core/default_qdisc "$_want_qdisc"
    w /proc/sys/net/ipv4/tcp_congestion_control "$_want_cong"
    apply_qdisc_active_iface "$_want_qdisc"

    if [ "$CHT_TUNE" = "1" ]; then
        w /proc/sys/net/ipv4/tcp_keepalive_time 240
        w /proc/sys/net/ipv4/tcp_keepalive_intvl 30
        w /proc/sys/net/ipv4/tcp_keepalive_probes 4
        w /proc/sys/net/ipv4/tcp_mtu_probing 1
        w /proc/sys/net/ipv4/tcp_ecn 2
        w /proc/sys/net/ipv4/tcp_slow_start_after_idle 0
    else
        w /proc/sys/net/ipv4/tcp_keepalive_time "$ORIG_KA_TIME"
        w /proc/sys/net/ipv4/tcp_keepalive_intvl "$ORIG_KA_INTVL"
        w /proc/sys/net/ipv4/tcp_keepalive_probes "$ORIG_KA_PROBES"
        w /proc/sys/net/ipv4/tcp_mtu_probing "$ORIG_TCP_MTU_PROBING"
        w /proc/sys/net/ipv4/tcp_ecn "$ORIG_TCP_ECN"
        w /proc/sys/net/ipv4/tcp_slow_start_after_idle "$ORIG_TCP_SLOW_START"
    fi
}

restore_orig_net() {
    load_orig_net || return 0
    ACTIVE_IFACE="$(get_active_iface)"
    w /proc/sys/net/core/default_qdisc "$ORIG_DEFAULT_QDISC"
    w /proc/sys/net/ipv4/tcp_congestion_control "$ORIG_TCP_CONG"
    apply_qdisc_active_iface "$ORIG_DEFAULT_QDISC"
    w /proc/sys/net/ipv4/tcp_keepalive_time "$ORIG_KA_TIME"
    w /proc/sys/net/ipv4/tcp_keepalive_intvl "$ORIG_KA_INTVL"
    w /proc/sys/net/ipv4/tcp_keepalive_probes "$ORIG_KA_PROBES"
    w /proc/sys/net/ipv4/tcp_mtu_probing "$ORIG_TCP_MTU_PROBING"
    w /proc/sys/net/ipv4/tcp_ecn "$ORIG_TCP_ECN"
    w /proc/sys/net/ipv4/tcp_slow_start_after_idle "$ORIG_TCP_SLOW_START"
    rm -f "$ORIG_NET_FILE"
}

# I/O scheduler: save orig_io_sched & switch to adios FIRST, then probe ADIOS metadata
ADIOS_READ_NODE="n/a"
ADIOS_VERSION="n/a"
probe_adios_nodes() {
    ADIOS_READ_NODE="n/a"
    ADIOS_VERSION="n/a"
    for _ad in /sys/block/sda/queue/iosched /sys/block/sd*/queue/iosched; do
        [ -d "$_ad" ] || continue
        if [ "$ADIOS_READ_NODE" = "n/a" ]; then
            if [ -e "$_ad/lat_target_read" ]; then
                ADIOS_READ_NODE="lat_target_read"
            elif [ -e "$_ad/read_lat_target" ]; then
                ADIOS_READ_NODE="read_lat_target"
            fi
        fi
        if [ "$ADIOS_VERSION" = "n/a" ] && [ -r "$_ad/adios_version" ]; then
            read_line "$_ad/adios_version"
            [ -n "$_rl_out" ] && ADIOS_VERSION="$_rl_out"
        fi
        if [ "$ADIOS_READ_NODE" != "n/a" ] && [ "$ADIOS_VERSION" != "n/a" ]; then
            break
        fi
    done
}

save_orig_io_sched() {
    _dev="$1"
    _cur="$2"
    [ -n "$_dev" ] && [ -n "$_cur" ] && [ "$_cur" != "n/a" ] || return 0
    if [ -f "$ORIG_IO_SCHED_FILE" ] && grep -q "^${_dev}=" "$ORIG_IO_SCHED_FILE" 2>/dev/null; then
        return 0
    fi
    printf '%s=%s\n' "$_dev" "$_cur" >> "$ORIG_IO_SCHED_FILE" 2>/dev/null || true
}

restore_io_sched() {
    [ -r "$ORIG_IO_SCHED_FILE" ] || return 0
    while IFS='=' read -r _dev _sched || [ -n "$_dev" ]; do
        case "$_dev" in sd[a-z]*) ;; *) continue ;; esac
        _sched="${_sched%$(printf '\r')}"
        case "$_sched" in ""|*[!a-zA-Z0-9._-]*) continue ;; esac
        _qsched="/sys/block/${_dev}/queue/scheduler"
        [ -r "$_qsched" ] || continue
        read_line "$_qsched"
        _avail="$(printf '%s' "$_rl_out" | tr -d '[]')"
        case " $_avail " in
            *" $_sched "*)
                w_rc "$_qsched" "$_sched" || true
                ;;
        esac
    done < "$ORIG_IO_SCHED_FILE"
    rm -f "$ORIG_IO_SCHED_FILE"
}

apply_io_sched_policy() {
    if [ "$IO_SCHED_ADIOS" = "1" ]; then
        for _blk in /sys/block/sd*; do
            _qsched="$_blk/queue/scheduler"
            [ -r "$_qsched" ] || continue
            read_line "$_qsched"
            _avail="$(printf '%s' "$_rl_out" | tr -d '[]')"
            case " $_avail " in
                *" adios "*) ;;
                *) continue ;;
            esac
            _cur="$(extract_active_token "$_rl_out")"
            _dev="${_blk##*/}"
            if [ "$_cur" != "adios" ]; then
                save_orig_io_sched "$_dev" "$_cur"
                w_rc "$_qsched" adios || true
            fi
        done
    else
        restore_io_sched
    fi
    probe_adios_nodes
}

# One-shot touch controls (yields to HyperOS Game Turbo)
TOUCH_OWNER="nezha_touchctl"
apply_touch_controls() {
    if [ ! -x "$TOUCHCTL" ]; then
        TOUCH_OWNER="unavailable"
        return 0
    fi
    if [ "$(getprop vendor.touch.game_mode 2>/dev/null)" = "1" ] || \
       [ "$(getprop persist.sys.miui.game.mode 2>/dev/null)" = "1" ]; then
        TOUCH_OWNER="hyperos_game_turbo"
        return 0
    fi
    TOUCH_OWNER="nezha_touchctl"
    "$TOUCHCTL" rate "$TOUCH_RATE" >/dev/null 2>&1 || true
    "$TOUCHCTL" wet "$TOUCH_WET" >/dev/null 2>&1 || true
    "$TOUCHCTL" edge "$TOUCH_EDGE" >/dev/null 2>&1 || true
}

# One-shot manual mi_disp controls (no thermal polling)
MI_DISP_PARAM=""
MI_DISP_PANEL=""
probe_display() {
    MI_DISP_PARAM=""
    MI_DISP_PANEL=""
    for _d in /sys/class/mi_display/disp-DSI-0 /sys/class/mi_display/disp-DSI-1; do
        if [ -e "$_d/disp_param" ]; then
            MI_DISP_PARAM="$_d/disp_param"
            [ -r "$_d/panel_info" ] && MI_DISP_PANEL="$_d/panel_info"
            break
        fi
    done
}

apply_display_controls() {
    probe_display
    [ -n "$MI_DISP_PARAM" ] || return 0

    _prev_hbm="0"
    _prev_cabc="0"
    _prev_dc="0"
    if [ -r "$DISP_STATE_FILE" ]; then
        while IFS='=' read -r _k _v || [ -n "$_k" ]; do
            _v="${_v%$(printf '\r')}"
            case "$_k" in
                HBM)  case "$_v" in 0|1) _prev_hbm="$_v" ;; esac ;;
                CABC) case "$_v" in 0|1) _prev_cabc="$_v" ;; esac ;;
                DC)   case "$_v" in 0|1) _prev_dc="$_v" ;; esac ;;
            esac
        done < "$DISP_STATE_FILE"
    fi

    if [ "$DISP_HBM" != "$_prev_hbm" ]; then
        w "$MI_DISP_PARAM" "1 ${DISP_HBM}"
    fi
    if [ "$DISP_CABC" != "$_prev_cabc" ]; then
        w "$MI_DISP_PARAM" "28 ${DISP_CABC}"
    fi
    if [ "$DISP_DC" != "$_prev_dc" ]; then
        w "$MI_DISP_PARAM" "8 ${DISP_DC}"
    fi

    {
        printf 'HBM=%s\n' "$DISP_HBM"
        printf 'CABC=%s\n' "$DISP_CABC"
        printf 'DC=%s\n' "$DISP_DC"
    } > "${DISP_STATE_FILE}.tmp" 2>/dev/null && mv -f "${DISP_STATE_FILE}.tmp" "$DISP_STATE_FILE" 2>/dev/null || true
}

# Optional focus-ring camera auto-release watcher (blocking logcat, zero polling)
ring_cam_watcher() {
    rm -f "$RING_PAUSED_FILE"
    while true; do
        logcat -b events -T 1 -v brief -s wm_set_resumed_activity 2>/dev/null | while IFS= read -r _line; do
            case "$_line" in
                *wm_set_resumed_activity*)
                    _pkg="$(printf '%s' "$_line" | sed -n 's/.*\[\([0-9a-fA-F]*,\)\{1,4\}\([a-zA-Z0-9_.]*\)\/.*/\2/p')"
                    [ -n "$_pkg" ] || continue
                    case "$_pkg" in
                        com.android.camera|com.miui.camera|com.xiaomi.camera*)
                            : > "$RING_PAUSED_FILE" 2>/dev/null || true
                            ;;
                        *)
                            rm -f "$RING_PAUSED_FILE" 2>/dev/null || true
                            ;;
                    esac
                    ;;
            esac
        done
        sleep 2
    done
}

# Optional focus-ring input mapper (blocking getevent -q, zero polling)
ring_mapper() {
    _rdev="$1"
    _rmode="$2"
    getevent -q "$_rdev" 2>/dev/null | while read -r f1 f2 f3 f4; do
        [ -f "$RING_PAUSED_FILE" ] && continue
        case "$f1" in
            /dev/*:) _rtype="$f2"; _rcode="$f3"; _rval="$f4" ;;
            *)       _rtype="$f1"; _rcode="$f2"; _rval="$f3" ;;
        esac
        [ "$_rtype" = "0002" ] || continue
        case "$_rcode" in
            0000|0001|0006|0007|0008) ;;
            *) continue ;;
        esac
        parse_s32_hex "$_rval" || continue
        _delta="$_s32"
        [ "$_delta" -eq 0 ] && continue
        [ "$_delta" -gt 5 ] && _delta=5
        [ "$_delta" -lt -5 ] && _delta=-5
        case "$_rmode" in
            volume)
                if [ "$_delta" -gt 0 ]; then
                    _kcode=24; _steps="$_delta"
                else
                    _kcode=25; _steps=$((-_delta))
                fi
                _i=0
                while [ "$_i" -lt "$_steps" ]; do
                    input keyevent "$_kcode"
                    _i=$((_i + 1))
                done
                ;;
            scroll)
                if [ "$_delta" -gt 0 ]; then
                    _dist=$((_delta * 300))
                    [ "$_dist" -gt 900 ] && _dist=900
                    input swipe 540 1100 540 $((1100 + _dist)) 60
                else
                    _dist=$((-_delta * 300))
                    [ "$_dist" -gt 900 ] && _dist=900
                    input swipe 540 1400 540 $((1400 - _dist)) 60
                fi
                ;;
            brightness)
                _cur="$(settings get system screen_brightness 2>/dev/null)"
                case "$_cur" in ""|*[!0-9]*) continue ;; esac
                _cur=$((_cur + _delta * 12))
                [ "$_cur" -lt 1 ] && _cur=1
                [ "$_cur" -gt 255 ] && _cur=255
                settings put system screen_brightness "$_cur" >/dev/null 2>&1
                ;;
        esac
    done
}

RING_WATCHER="stopped"
start_ring_watcher_if_enabled() {
    RING_WATCHER="stopped"
    if [ "$FOCUS_RING_MODE" = "off" ] || [ -z "$FOCUS_RING_EVENT" ]; then
        return 0
    fi
    if ! command -v getevent >/dev/null 2>&1; then
        RING_WATCHER="no_getevent"
        return 0
    fi
    if [ "$RING_CAMERA_RELEASE" = "1" ] && command -v logcat >/dev/null 2>&1; then
        ring_cam_watcher </dev/null >/dev/null 2>&1 &
        printf '%s\n' "$!" > "$RING_CAM_PID_FILE"
    fi
    ring_mapper "$FOCUS_RING_EVENT" "$FOCUS_RING_MODE" </dev/null >/dev/null 2>&1 &
    printf '%s\n' "$!" > "$RING_PID_FILE"
    RING_WATCHER="running:${FOCUS_RING_MODE}"
}

write_status() {
    _now="$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null || echo 'unknown')"
    read_line "$GUARD_FILE"
    _guard="${_rl_out:-0}"

    read_line /proc/sys/net/ipv4/tcp_congestion_control
    _cur_tcp="${_rl_out:-n/a}"
    read_line /proc/sys/net/core/default_qdisc
    _cur_qdisc="${_rl_out:-n/a}"
    read_line /proc/sys/net/ipv4/tcp_keepalive_time
    _cur_ka="${_rl_out:-n/a}"

    _active_qdisc="$_cur_qdisc"
    if [ -n "$ACTIVE_IFACE" ] && command -v tc >/dev/null 2>&1; then
        _tc_out="$(tc qdisc show dev "$ACTIVE_IFACE" 2>/dev/null | head -n 1)"
        _tc_q="$(printf '%s\n' "$_tc_out" | awk '$1 == "qdisc" && $2 != "" { print $2; exit }')"
        [ -n "$_tc_q" ] && _active_qdisc="$_tc_q"
    fi

    _io_sched="n/a"
    if [ -r /sys/block/sda/queue/scheduler ]; then
        read_line /sys/block/sda/queue/scheduler
        _io_sched="$(extract_active_token "$_rl_out")"
    fi

    _zram_active="n/a"
    if [ -r /sys/block/zram0/comp_algorithm ]; then
        read_line /sys/block/zram0/comp_algorithm
        _zram_active="$(extract_active_token "$_rl_out")"
    fi
    _zram_init="n/a"
    if [ -r "$ZRAM_INIT_LOG" ]; then
        _zr="$(sed -n 's/^zram_set=//p' "$ZRAM_INIT_LOG" 2>/dev/null | head -n 1)"
        _zr="${_zr%$(printf '\r')}"
        [ -n "$_zr" ] && _zram_init="$_zr"
    fi

    _panel="n/a"
    if [ -n "$MI_DISP_PANEL" ]; then
        read_line "$MI_DISP_PANEL"
        _panel="${_rl_out:-n/a}"
    fi

    _pstore="clean"
    for _pf in /sys/fs/pstore/console-ramoops-* /sys/fs/pstore/dmesg-ramoops-*; do
        if [ -s "$_pf" ]; then
            _pstore="detected"
            break
        fi
    done

    _tmp="${STATUS_FILE}.tmp"
    {
        printf 'updated=%s\n' "$_now"
        printf 'version=2.3.0\n'
        printf 'active_iface=%s\n' "${ACTIVE_IFACE:-n/a}"
        printf 'tcp_cong=%s\n' "$_cur_tcp"
        printf 'default_qdisc=%s\n' "$_cur_qdisc"
        printf 'active_qdisc=%s\n' "$_active_qdisc"
        printf 'bbr_algo=%s\n' "${BBR_ALGO:-cubic}"
        printf 'daily_net_profile=%s\n' "$DAILY_NET_PROFILE"
        printf 'cht_tune=%s\n' "$CHT_TUNE"
        printf 'cht_keepalive=%s\n' "$_cur_ka"
        printf 'io_sched=%s\n' "$_io_sched"
        printf 'io_sched_adios=%s\n' "$IO_SCHED_ADIOS"
        printf 'adios_version=%s\n' "$ADIOS_VERSION"
        printf 'adios_read_node=%s\n' "$ADIOS_READ_NODE"
        printf 'zram_algo=%s\n' "$ZRAM_ALGO"
        printf 'zram_active_algo=%s\n' "$_zram_active"
        printf 'zram_init_status=%s\n' "$_zram_init"
        printf 'touch_owner=%s\n' "$TOUCH_OWNER"
        printf 'mi_disp_support=%s\n' "$( [ -n "$MI_DISP_PARAM" ] && echo supported || echo unsupported )"
        printf 'panel_info=%s\n' "$_panel"
        printf 'focus_ring_state=%s\n' "$FOCUS_RING_STATE"
        printf 'focus_ring_event=%s\n' "${FOCUS_RING_EVENT:-n/a}"
        printf 'ring_watcher=%s\n' "$RING_WATCHER"
        printf 'pstore_crash=%s\n' "$_pstore"
        printf 'boot_guard=%s\n' "$_guard"
    } > "$_tmp" && mv -f "$_tmp" "$STATUS_FILE"
}

probe_focus_ring

if [ "$ACTION" = "--stop" ]; then
    stop_ring_watchers
    restore_io_sched
    restore_orig_net
    exit 0
fi

# --apply: one-shot apply & exit (spawns ring watcher ONLY if FOCUS_RING_MODE != off)
load_config
stop_ring_watchers
apply_touch_controls
apply_display_controls
apply_net_policy
apply_io_sched_policy
start_ring_watcher_if_enabled
write_status
exit 0
