#!/system/bin/sh
# Endfield 终末地优化器 · 公共函数库
# v1.2.0 重构要点：
#   1. policy / GPU 节点路径只在服务启动时解析一次并缓存（原来每轮每个核心都重新 readdir）
#   2. 写 sysfs 前先读回比较，值没变化就不写（减少每 3s 的无意义 echo）
#   3. /proc 全量扫描降级为兜底，默认 60s 才做一次（原来每轮 fork 上百个 cmdline）
#   4. 记录并恢复原始 governor，锁频写完后回读校验
#   5. GPU 可用频率表支持 kgsl / mali 多种节点

export PATH="/data/adb/ksu/bin:/data/adb/ap/bin:/data/adb/magisk:/sbin:/system/bin:/system/xbin:/vendor/bin:$PATH"

if [ -z "$MODDIR" ]; then
    if [ -d "/data/adb/modules/endfield_optimizer" ]; then
        MODDIR="/data/adb/modules/endfield_optimizer"
    elif [ -d "/data/adb/modules_update/endfield_optimizer" ]; then
        MODDIR="/data/adb/modules_update/endfield_optimizer"
    else
        MODDIR="$(CDPATH= cd -- "$(dirname -- "$0")/.." 2>/dev/null && pwd)"
    fi
fi

CONFIG_FILE="$MODDIR/config.conf"
STATUS_FILE="$MODDIR/status.json"
BACKUP_FILE="$MODDIR/freq_backup.conf"
LOG_DIR="$MODDIR/logs"
LOG_FILE="$LOG_DIR/service.log"

# 配置/日志/备份放到持久目录，模块升级（Magisk 会整个替换模块目录）不会把用户设置冲掉
PERSIST_DIR="/data/adb/endfield_optimizer"
if mkdir -p "$PERSIST_DIR" 2>/dev/null; then
    [ -f "$PERSIST_DIR/config.conf" ] || cp -f "$MODDIR/config.conf" "$PERSIST_DIR/config.conf" 2>/dev/null
    CONFIG_FILE="$PERSIST_DIR/config.conf"
    STATUS_FILE="$PERSIST_DIR/status.json"
    BACKUP_FILE="$PERSIST_DIR/freq_backup.conf"
    LOG_DIR="$PERSIST_DIR/logs"
    LOG_FILE="$LOG_DIR/service.log"
fi

SHARED_FLAG="/data/local/tmp/endfield_profile"
SHARED_FLAG_JSON="/data/local/tmp/endfield_profile.json"
LSP_STATUS_NAME="endfield_lsp_status.json"
FULLSCAN_STAMP="$PERSIST_DIR/.last_fullscan"

# ---------------------------------------------------------------- 基础工具

to_uint() {
    val=$(printf '%s' "$1" | tr -d '[:space:]')
    case "$val" in
        ''|*[!0-9]*) echo "0" ;;
        *) echo "$val" ;;
    esac
}

to_int() {
    val=$(printf '%s' "$1" | tr -d '[:space:]')
    case "$val" in
        '') echo "0" ;;
        -[0-9]*)
            rest="${val#-}"
            case "$rest" in ''|*[!0-9]*) echo "0" ;; *) echo "$val" ;; esac
            ;;
        *[!0-9]*) echo "0" ;;
        *) echo "$val" ;;
    esac
}

read_sys() {
    [ -r "$1" ] || return 1
    _line=""
    IFS= read -r _line < "$1" 2>/dev/null
    [ -n "$_line" ] || return 1
    printf '%s' "$_line"
}

json_escape() {
    printf '%s' "$1" | tr '\n\r\t' '   ' | sed 's/\\/\\\\/g; s/"/\\"/g'
}

mask_to_idx() {
    m=$(printf '%d' "0x$1" 2>/dev/null) || m=""
    [ -n "$m" ] || { echo ""; return 0; }
    i=0
    while [ "$m" -gt 0 ] 2>/dev/null; do
        if [ $((m & 1)) -eq 1 ]; then echo "$i"; return 0; fi
        m=$((m >> 1))
        i=$((i + 1))
    done
    echo ""
}

idx_to_mask_hex() {
    case "$1" in ''|*[!0-9]*) echo "0" ;; *) printf '%x' $((1 << $1)) ;; esac
}

# ---------------------------------------------------------------- 日志

log_line() {
    [ "${LOG_ENABLED:-1}" = "1" ] || return 0
    mkdir -p "$LOG_DIR" 2>/dev/null
    printf '%s %s\n' "$(date '+%m-%d %H:%M:%S' 2>/dev/null)" "$*" >> "$LOG_FILE" 2>/dev/null
    lines=$(wc -l < "$LOG_FILE" 2>/dev/null)
    if [ "${lines:-0}" -gt 260 ] 2>/dev/null; then
        tail -n 200 "$LOG_FILE" > "$LOG_FILE.tmp" 2>/dev/null && mv -f "$LOG_FILE.tmp" "$LOG_FILE" 2>/dev/null
    fi
    return 0
}

# ---------------------------------------------------------------- 配置

load_config() {
    PROFILE=1
    TARGET_PKGS="com.gryphline.endfield.gp com.hypergryph.endfield"
    MAIN_CORE=""
    GFX_CORE=""
    MAIN_CORE_MASK=""
    GFX_CORE_MASK=""
    GPU_MIN_MHZ=300
    POLL_INTERVAL=3
    ENABLE_LSP=1
    LSP_MODE="height"
    LSP_WIDTH=2560
    LSP_HEIGHT=1440
    LSP_SCALE="1.0"
    CPU_GOVERNOR="performance"
    RENICE_BOOST=1
    FULLSCAN_INTERVAL=60
    LOG_ENABLED=1

    [ -f "$CONFIG_FILE" ] && . "$CONFIG_FILE"

    case "$PROFILE" in
        1|2) ;;
        *) PROFILE=1 ;;
    esac

    # 兼容 v1.1.x 的 *_CORE_MASK 配置
    if [ -z "$MAIN_CORE" ] && [ -n "$MAIN_CORE_MASK" ]; then
        MAIN_CORE=$(mask_to_idx "$MAIN_CORE_MASK")
    fi
    if [ -z "$GFX_CORE" ] && [ -n "$GFX_CORE_MASK" ]; then
        GFX_CORE=$(mask_to_idx "$GFX_CORE_MASK")
    fi
    [ -z "$MAIN_CORE" ] && MAIN_CORE=7
    [ -z "$GFX_CORE" ] && GFX_CORE=6

    MAIN_MASK_HEX=$(idx_to_mask_hex "$MAIN_CORE")
    GFX_MASK_HEX=$(idx_to_mask_hex "$GFX_CORE")

    GPU_MIN_MHZ=$(to_uint "$GPU_MIN_MHZ")
    POLL_INTERVAL=$(to_uint "$POLL_INTERVAL")
    [ "$POLL_INTERVAL" -ge 1 ] 2>/dev/null || POLL_INTERVAL=3
    FULLSCAN_INTERVAL=$(to_uint "$FULLSCAN_INTERVAL")
    [ "$FULLSCAN_INTERVAL" -ge 10 ] 2>/dev/null || FULLSCAN_INTERVAL=60
}

# ---------------------------------------------------------------- 节点解析（只做一次）

CPU_MAIN_POL=""
CPU_GFX_POL=""
GPU_DIR=""
GPU_AVAIL=""
GPU_IS_HZ=0
NR_CPU=0
SEEN_POLICY=""

find_gpu_devfreq() {
    for p in \
        /sys/class/kgsl/kgsl-3d0/devfreq \
        /sys/class/kgsl/kgsl-3d0/devfreq/* \
        /sys/class/devfreq/*gpu* \
        /sys/class/devfreq/*mali* \
        /sys/class/devfreq/*kgsl* \
        /sys/class/devfreq/*gpufreq \
        /sys/class/misc/mali0/device/devfreq/* \
        /sys/devices/platform/*.mali/devfreq/* \
        /sys/devices/platform/soc/*.kgsl-3d0/devfreq/* \
        /sys/devices/platform/soc/*.qcom,kgsl-3d0/devfreq/*
    do
        if [ -d "$p" ] && { [ -e "$p/cur_freq" ] || [ -e "$p/max_freq" ]; }; then
            echo "$p"
            return 0
        fi
    done
    return 1
}

get_policy_dir_for_cpu() {
    _cpu="$1"
    for pol in /sys/devices/system/cpu/cpufreq/policy*; do
        [ -d "$pol" ] || continue
        for list_file in "$pol/related_cpus" "$pol/affected_cpus"; do
            [ -r "$list_file" ] || continue
            cpus=$(cat "$list_file" 2>/dev/null)
            case " $cpus " in
                *" $_cpu "*) echo "$pol"; return 0 ;;
            esac
        done
    done
    if [ -d "/sys/devices/system/cpu/cpu${_cpu}/cpufreq" ]; then
        echo "/sys/devices/system/cpu/cpu${_cpu}/cpufreq"
        return 0
    fi
    return 1
}

resolve_paths() {
    NR_CPU=0
    for d in /sys/devices/system/cpu/cpu[0-9]*; do
        [ -d "$d" ] && NR_CPU=$((NR_CPU + 1))
    done

    # 配置里的核号超出实际核数（6 核设备写了 7）时自动回退，避免 taskset 到不存在的核
    if [ "$NR_CPU" -gt 0 ] 2>/dev/null; then
        remapped=""
        if [ "$MAIN_CORE" -ge "$NR_CPU" ] 2>/dev/null; then
            MAIN_CORE=$((NR_CPU - 1))
            remapped="1"
        fi
        if [ "$GFX_CORE" -ge "$NR_CPU" ] 2>/dev/null; then
            GFX_CORE=$((MAIN_CORE - 1))
            remapped="1"
        fi
        if [ "$GFX_CORE" -eq "$MAIN_CORE" ]; then
            GFX_CORE=$((MAIN_CORE - 1))
            remapped="1"
        fi
        [ "$GFX_CORE" -lt 0 ] && GFX_CORE=0
        MAIN_MASK_HEX=$(idx_to_mask_hex "$MAIN_CORE")
        GFX_MASK_HEX=$(idx_to_mask_hex "$GFX_CORE")
        [ -n "$remapped" ] && log_line "实际 ${NR_CPU} 核，主核回退为 CPU${MAIN_CORE} / 渲染核心 CPU${GFX_CORE}"
    fi

    CPU_MAIN_POL=$(get_policy_dir_for_cpu "$MAIN_CORE")
    CPU_GFX_POL=$(get_policy_dir_for_cpu "$GFX_CORE")
    SEEN_POLICY=""

    GPU_DIR=$(find_gpu_devfreq)
    GPU_AVAIL=""
    for f in \
        "$GPU_DIR/available_frequencies" \
        /sys/class/kgsl/kgsl-3d0/gpu_available_frequencies \
        /sys/class/kgsl/kgsl-3d0/devfreq/available_frequencies \
        /sys/class/misc/mali0/device/available_frequencies \
        /sys/class/devfreq/*gpu*/available_frequencies
    do
        [ -n "$f" ] && [ -r "$f" ] && { GPU_AVAIL="$f"; break; }
    done

    GPU_IS_HZ=0
    if [ -n "$GPU_DIR" ]; then
        gm=$(to_uint "$(read_sys "$GPU_DIR/max_freq" 2>/dev/null)")
        [ "$gm" -gt 10000000 ] 2>/dev/null && GPU_IS_HZ=1
    fi

    log_line "节点解析: MAIN=CPU${MAIN_CORE}(${CPU_MAIN_POL:-无}) GFX=CPU${GFX_CORE}(${CPU_GFX_POL:-无}) GPU=${GPU_DIR:-无} AVAIL=${GPU_AVAIL:-无}"
}

# ---------------------------------------------------------------- 频率读写

write_if_changed() {
    _target="$1"
    _val="$2"
    [ -n "$_val" ] || return 1
    [ -e "$_target" ] || return 1
    _cur=$(read_sys "$_target" 2>/dev/null)
    [ "$_cur" = "$_val" ] && return 0
    chmod 644 "$_target" 2>/dev/null
    printf '%s\n' "$_val" > "$_target" 2>/dev/null || return 1
    return 0
}

get_cpu_freq_pair() {
    _idx="$1"
    _online=1
    if [ -r "/sys/devices/system/cpu/cpu${_idx}/online" ]; then
        _online=$(to_uint "$(read_sys "/sys/devices/system/cpu/cpu${_idx}/online")")
    fi

    _cur=0
    _max=0
    _cdir="/sys/devices/system/cpu/cpu${_idx}/cpufreq"
    _pol=$(get_policy_dir_for_cpu "$_idx")

    for f in \
        "$_cdir/scaling_cur_freq" \
        "$_cdir/cpuinfo_cur_freq" \
        "$_pol/scaling_cur_freq" \
        "$_pol/cpuinfo_cur_freq"
    do
        [ -n "$f" ] && [ -r "$f" ] || continue
        v=$(to_uint "$(read_sys "$f")")
        if [ "$v" -gt 0 ] 2>/dev/null; then
            _cur="$v"
            break
        fi
    done

    for f in \
        "$_cdir/cpuinfo_max_freq" \
        "$_cdir/scaling_max_freq" \
        "$_pol/cpuinfo_max_freq" \
        "$_pol/scaling_max_freq"
    do
        [ -n "$f" ] && [ -r "$f" ] || continue
        v=$(to_uint "$(read_sys "$f")")
        if [ "$v" -gt 0 ] 2>/dev/null; then
            _max="$v"
            break
        fi
    done

    [ "$_max" -eq 0 ] && [ "$_cur" -gt 0 ] && _max="$_cur"
    echo "${_online}:${_cur}:${_max}"
}

# ---------------------------------------------------------------- 备份 / 恢复

backup_default_freqs() {
    [ -f "$BACKUP_FILE" ] && return 0
    {
        echo "# Endfield Optimizer 自动备份的默认频率与 governor"
        for spec in "MAIN:${CPU_MAIN_POL}" "GFX:${CPU_GFX_POL}"; do
            key="${spec%%:*}"
            pol="${spec#*:}"
            [ -n "$pol" ] && [ -d "$pol" ] || continue
            echo "${key}_POL=$pol"
            echo "${key}_MIN=$(to_uint "$(read_sys "$pol/cpuinfo_min_freq" 2>/dev/null)")"
            echo "${key}_MAX=$(to_uint "$(read_sys "$pol/cpuinfo_max_freq" 2>/dev/null)")"
            echo "${key}_GOV=$(read_sys "$pol/scaling_governor" 2>/dev/null)"
        done
        if [ -n "$GPU_DIR" ]; then
            echo "GPU_DIR=$GPU_DIR"
            echo "GPU_DEF_MIN=$(to_uint "$(read_sys "$GPU_DIR/min_freq" 2>/dev/null)")"
            echo "GPU_DEF_MAX=$(to_uint "$(read_sys "$GPU_DIR/max_freq" 2>/dev/null)")"
        fi
    } > "$BACKUP_FILE" 2>/dev/null
    log_line "已备份默认频率/调度器到 freq_backup.conf"
}

restore_policy() {
    _pol="$1"
    _gov="$2"
    _min="$3"
    _max="$4"
    [ -n "$_pol" ] && [ -d "$_pol" ] || return 0
    _max=$(to_uint "$_max")
    _min=$(to_uint "$_min")
    [ "$_max" -gt 0 ] && write_if_changed "$_pol/scaling_max_freq" "$_max"
    [ "$_min" -gt 0 ] && write_if_changed "$_pol/scaling_min_freq" "$_min"
    [ -n "$_gov" ] && [ -e "$_pol/scaling_governor" ] && write_if_changed "$_pol/scaling_governor" "$_gov"
    return 0
}

restore_freqs() {
    MAIN_POL=""; MAIN_MIN=""; MAIN_MAX=""; MAIN_GOV=""
    GFX_POL=""; GFX_MIN=""; GFX_MAX=""; GFX_GOV=""
    GPU_DEF_MIN=""; GPU_DEF_MAX=""
    [ -f "$BACKUP_FILE" ] && . "$BACKUP_FILE"

    restore_policy "${MAIN_POL:-$CPU_MAIN_POL}" "$MAIN_GOV" "$MAIN_MIN" "$MAIN_MAX"
    restore_policy "${GFX_POL:-$CPU_GFX_POL}" "$GFX_GOV" "$GFX_MIN" "$GFX_MAX"

    # 兜底：按 cpuinfo 把 min/max 拉回硬件范围（governor 只按备份恢复，不强行改回 schedutil）
    for pol in "$CPU_MAIN_POL" "$CPU_GFX_POL"; do
        [ -n "$pol" ] && [ -d "$pol" ] || continue
        _minf=$(to_uint "$(read_sys "$pol/cpuinfo_min_freq" 2>/dev/null)")
        _maxf=$(to_uint "$(read_sys "$pol/cpuinfo_max_freq" 2>/dev/null)")
        [ "$_maxf" -gt 0 ] && write_if_changed "$pol/scaling_max_freq" "$_maxf"
        [ "$_minf" -gt 0 ] && write_if_changed "$pol/scaling_min_freq" "$_minf"
    done

    gdir="$GPU_DIR"
    [ -n "$gdir" ] || gdir=$(find_gpu_devfreq)
    if [ -n "$gdir" ]; then
        [ -n "$GPU_DEF_MAX" ] && [ "$(to_uint "$GPU_DEF_MAX")" -gt 0 ] && write_if_changed "$gdir/max_freq" "$GPU_DEF_MAX"
        [ -n "$GPU_DEF_MIN" ] && [ "$(to_uint "$GPU_DEF_MIN")" -gt 0 ] && write_if_changed "$gdir/min_freq" "$GPU_DEF_MIN"
    fi

    SEEN_POLICY=""
    CPU_LOCKED=0
    CPU_LOCK_FAILED=""
    GPU_LOCK_OK=0
    GOV_APPLIED=""
    return 0
}

# ---------------------------------------------------------------- 配置 1：锁最高频

CPU_LOCKED=0
CPU_LOCK_TARGET=0
CPU_LOCK_FAILED=""
GOV_APPLIED=""
GPU_LOCK_OK=0

apply_cpu_governor() {
    GOV_APPLIED=""
    [ "${CPU_GOVERNOR:-}" = "performance" ] || return 0
    for pol in "$CPU_MAIN_POL" "$CPU_GFX_POL"; do
        [ -n "$pol" ] && [ -d "$pol" ] || continue
        govf="$pol/scaling_governor"
        [ -e "$govf" ] || continue
        avail=$(read_sys "$pol/scaling_available_governors" 2>/dev/null)
        case " $avail " in
            *" performance "*)
                write_if_changed "$govf" "performance"
                GOV_APPLIED="$GOV_APPLIED ${pol##*/}"
                ;;
        esac
    done
    return 0
}

apply_cpu_lock_max() {
    CPU_LOCKED=0
    CPU_LOCK_TARGET=0
    CPU_LOCK_FAILED=""
    for pol in "$CPU_MAIN_POL" "$CPU_GFX_POL"; do
        [ -n "$pol" ] && [ -d "$pol" ] || continue
        case " $SEEN_POLICY " in *" $pol "*) continue ;; esac
        SEEN_POLICY="$SEEN_POLICY $pol"
        CPU_LOCK_TARGET=$((CPU_LOCK_TARGET + 1))
        maxf=$(to_uint "$(read_sys "$pol/cpuinfo_max_freq" 2>/dev/null)")
        if [ "$maxf" -le 0 ] 2>/dev/null; then
            CPU_LOCK_FAILED="$CPU_LOCK_FAILED ${pol##*/}:无max节点"
            continue
        fi
        write_if_changed "$pol/scaling_max_freq" "$maxf"
        write_if_changed "$pol/scaling_min_freq" "$maxf"
        rb=$(to_uint "$(read_sys "$pol/scaling_min_freq" 2>/dev/null)")
        if [ "$rb" = "$maxf" ]; then
            CPU_LOCKED=$((CPU_LOCKED + 1))
        else
            CPU_LOCK_FAILED="$CPU_LOCK_FAILED ${pol##*/}:回读不一致"
        fi
    done
    return 0
}

# ---------------------------------------------------------------- 配置 1：GPU 动态

apply_gpu_dynamic() {
    _min_mhz="${1:-300}"
    GPU_LOCK_OK=0
    [ -n "$GPU_DIR" ] || return 1

    cur_max=$(to_uint "$(read_sys "$GPU_DIR/max_freq" 2>/dev/null)")
    avail_raw=""
    if [ -n "$GPU_AVAIL" ] && [ -r "$GPU_AVAIL" ]; then
        avail_raw=$(tr ',' ' ' < "$GPU_AVAIL" 2>/dev/null)
    fi
    [ -z "$avail_raw" ] && [ -r "$GPU_DIR/available_frequencies" ] && avail_raw=$(tr ',' ' ' < "$GPU_DIR/available_frequencies" 2>/dev/null)

    highest=0
    target_min=0

    if [ -n "$avail_raw" ]; then
        sorted=$(printf '%s\n' $avail_raw | grep -E '^[0-9]+$' | sort -n | uniq)
        highest=$(printf '%s\n' "$sorted" | tail -n 1)
        highest=$(to_uint "$highest")
        if [ "$highest" -gt 10000000 ] 2>/dev/null; then
            want=$((_min_mhz * 1000000))
        else
            want=$((_min_mhz * 1000))
        fi
        first=""
        for f in $sorted; do
            [ -z "$first" ] && first="$f"
            if [ "$f" -ge "$want" ] 2>/dev/null; then
                target_min="$f"
                break
            fi
        done
        [ "$target_min" -eq 0 ] && [ -n "$first" ] && target_min="$first"
    fi

    [ "$highest" -eq 0 ] && highest="$cur_max"

    if [ "$highest" -gt 0 ] 2>/dev/null; then
        write_if_changed "$GPU_DIR/max_freq" "$highest"
        rb=$(to_uint "$(read_sys "$GPU_DIR/max_freq" 2>/dev/null)")
        [ "$rb" = "$highest" ] && GPU_LOCK_OK=1
    fi
    [ "$target_min" -gt 0 ] 2>/dev/null && write_if_changed "$GPU_DIR/min_freq" "$target_min"
    return 0
}

# ---------------------------------------------------------------- LSP 标志同步

sync_profile_flag() {
    load_config
    active=0
    if [ "$PROFILE" = "1" ] && [ "${ENABLE_LSP:-1}" = "1" ]; then
        active=1
    fi

    mkdir -p /data/local/tmp 2>/dev/null

    _cur=$(read_sys "$SHARED_FLAG" 2>/dev/null)
    if [ "$_cur" != "$active" ]; then
        printf '%s\n' "$active" > "$SHARED_FLAG" 2>/dev/null
        chmod 644 "$SHARED_FLAG" 2>/dev/null
    fi

    _mode="${LSP_MODE:-height}"
    _w=$(to_uint "$LSP_WIDTH"); [ "$_w" -gt 0 ] || _w=2560
    _h=$(to_uint "$LSP_HEIGHT"); [ "$_h" -gt 0 ] || _h=1440
    _scale="${LSP_SCALE:-1.0}"
    case "$_scale" in ''|*[!0-9.]*) _scale="1.0" ;; esac

    _json=$(printf '{"enabled":%s,"profile":%s,"mode":"%s","width":%s,"height":%s,"scale":%s,"updated":%s}' \
        "$active" "$PROFILE" "$_mode" "$_w" "$_h" "$_scale" "$(date +%s 2>/dev/null)")
    _curj=$(read_sys "$SHARED_FLAG_JSON" 2>/dev/null)
    # updated 字段会一直变，比较时去掉它再判断是否需要重写
    if [ "${_curj%%,\"updated\"*}" != "${_json%%,\"updated\"*}" ]; then
        _tmp="${SHARED_FLAG_JSON}.tmp"
        printf '%s\n' "$_json" > "$_tmp" 2>/dev/null && mv -f "$_tmp" "$SHARED_FLAG_JSON" 2>/dev/null
        chmod 644 "$SHARED_FLAG_JSON" 2>/dev/null
    fi
    return 0
}

read_lsp_status() {
    LSP_STATUS_JSON="null"
    for p in \
        "/data/data/com.gryphline.endfield.gp/files/$LSP_STATUS_NAME" \
        "/data/data/com.hypergryph.endfield/files/$LSP_STATUS_NAME" \
        "/data/user/0/com.gryphline.endfield.gp/files/$LSP_STATUS_NAME" \
        "/data/user/0/com.hypergryph.endfield/files/$LSP_STATUS_NAME" \
        "/data/local/tmp/$LSP_STATUS_NAME"
    do
        [ -r "$p" ] || continue
        _raw=$(tr -d '\r\n' < "$p" 2>/dev/null)
        case "$_raw" in
            \{*\}) LSP_STATUS_JSON="$_raw"; return 0 ;;
        esac
    done
    return 1
}

# ---------------------------------------------------------------- 进程发现

proc_state() {
    _st=$(read_sys "/proc/$1/stat" 2>/dev/null) || { echo ""; return 0; }
    _st="${_st##*) }"
    echo "${_st%% *}"
}

collect_pids() {
    _pkg="$1"
    _out=""
    _raw=$(pidof "$_pkg" 2>/dev/null)
    if [ -n "$_raw" ]; then
        for one in $_raw; do
            _out="$_out $one"
        done
    fi

    if [ -z "$_out" ]; then
        # 全量扫描代价高，用时间戳文件做节流（函数常在 $( ) 子 shell 里调用，变量存不住）
        now=$(to_uint "$(date +%s 2>/dev/null)")
        last=$(to_uint "$(read_sys "$FULLSCAN_STAMP" 2>/dev/null)")
        interval=$(to_uint "${FULLSCAN_INTERVAL:-60}")
        [ "$interval" -ge 10 ] 2>/dev/null || interval=60
        if [ $((now - last)) -ge "$interval" ] 2>/dev/null; then
            printf '%s\n' "$now" > "$FULLSCAN_STAMP" 2>/dev/null
            for cmd_file in /proc/[0-9]*/cmdline; do
                [ -r "$cmd_file" ] || continue
                _cmd=$(tr '\0' ' ' < "$cmd_file" 2>/dev/null)
                case "$_cmd" in
                    "$_pkg"|"$_pkg "*)
                        _d="${cmd_file%/cmdline}"
                        _out="$_out ${_d#/proc/}"
                        ;;
                esac
            done
        fi
    fi

    # 过滤僵尸进程
    _alive=""
    for one in $_out; do
        case "$one" in ''|*[!0-9]*) continue ;; esac
        [ -d "/proc/$one" ] || continue
        _s=$(proc_state "$one")
        [ "$_s" = "Z" ] && continue
        _alive="$_alive $one"
    done
    printf '%s' "$(printf '%s' "$_alive" | sed 's/^ *//')"
}

find_first_pid() {
    _pids=$(collect_pids "$1")
    for one in $_pids; do
        echo "$one"
        return 0
    done
    return 1
}

# ---------------------------------------------------------------- 线程绑核

MAIN_TIDS_FOUND=""
GFX_TIDS_FOUND=""
BOUND_MAIN=0
BOUND_GFX=0

lock_game_threads() {
    _pid="$1"
    _main_mask="$2"
    _gfx_mask="$3"
    [ -d "/proc/$_pid/task" ] || return 1

    _main=""
    _gfx=""
    for comm_path in /proc/"$_pid"/task/*/comm; do
        [ -r "$comm_path" ] || continue
        _tdir="${comm_path%/comm}"
        _tid="${_tdir##*/}"
        _tname=$(read_sys "$comm_path")
        case "$_tname" in
            UnityMain*)
                taskset -p "$_main_mask" "$_tid" >/dev/null 2>&1 && _main="$_main $_tid"
                ;;
            UnityGfxDeviceW*|UnityGfxDeviceV*|GfxDevice*)
                taskset -p "$_gfx_mask" "$_tid" >/dev/null 2>&1 && _gfx="$_gfx $_tid"
                ;;
        esac
    done

    if [ "${RENICE_BOOST:-1}" = "1" ] && command -v renice >/dev/null 2>&1; then
        for _tid in $_main $_gfx; do
            renice -n -20 -p "$_tid" >/dev/null 2>&1
        done
    fi

    MAIN_TIDS_FOUND=$(printf '%s' "$_main" | sed 's/^ *//')
    GFX_TIDS_FOUND=$(printf '%s' "$_gfx" | sed 's/^ *//')
    BOUND_MAIN=$(printf '%s\n' $MAIN_TIDS_FOUND | grep -c . 2>/dev/null)
    BOUND_GFX=$(printf '%s\n' $GFX_TIDS_FOUND | grep -c . 2>/dev/null)
    [ -n "$MAIN_TIDS_FOUND" ] || BOUND_MAIN=0
    [ -n "$GFX_TIDS_FOUND" ] || BOUND_GFX=0
    return 0
}

# ---------------------------------------------------------------- 状态文件

write_status() {
    state=$(json_escape "$1")
    progress=$(to_uint "$2")
    message=$(json_escape "$3")
    pkg=$(json_escape "$4")
    pid=$(json_escape "$5")
    main_tids=$(json_escape "$6")
    gfx_tids=$(json_escape "$7")

    # 只补全缺失的配置，不覆盖 resolve_paths 里算好的主核/渲染核
    [ -n "${PROFILE:-}" ] || load_config
    read_lsp_status

    gov=""
    [ -n "$CPU_MAIN_POL" ] && gov=$(read_sys "$CPU_MAIN_POL/scaling_governor" 2>/dev/null)
    ts=$(date "+%Y-%m-%d %H:%M:%S" 2>/dev/null)

    _tmp="${STATUS_FILE}.tmp"
    cat > "$_tmp" 2>/dev/null <<EOF
{
  "state": "$state",
  "progress": $progress,
  "message": "$message",
  "profile": $PROFILE,
  "package": "$pkg",
  "pid": "$pid",
  "main_tids": "$main_tids",
  "gfx_tids": "$gfx_tids",
  "cpu_main": "CPU${MAIN_CORE}",
  "cpu_gfx": "CPU${GFX_CORE}",
  "cpu_locked": $(to_uint "${CPU_LOCKED:-0}"),
  "cpu_lock_failed": "$(json_escape "${CPU_LOCK_FAILED:-}")",
  "governor": "$(json_escape "$gov")",
  "gpu_locked": $(to_uint "${GPU_LOCK_OK:-0}"),
  "gpu_dir": "$(json_escape "${GPU_DIR:-}")",
  "lsp": $LSP_STATUS_JSON,
  "updated_at": "$ts"
}
EOF
    [ -s "$_tmp" ] && mv -f "$_tmp" "$STATUS_FILE" 2>/dev/null
    chmod 644 "$STATUS_FILE" 2>/dev/null
    return 0
}
