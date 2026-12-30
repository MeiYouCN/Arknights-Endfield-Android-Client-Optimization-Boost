#!/system/bin/sh
# Endfield 终末地优化器 · 后台守护
MODDIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
. "$MODDIR/scripts/common.sh"

trap 'restore_freqs; log_line "service 收到退出信号，已恢复默认频率"; exit 0' TERM INT

# 等待开机完成（最多 180s）
waited=0
while [ "$(getprop sys.boot_completed 2>/dev/null)" != "1" ]; do
    sleep 2
    waited=$((waited + 2))
    [ "$waited" -ge 180 ] && break
done
sleep 5

load_config
resolve_paths
backup_default_freqs
sync_profile_flag
write_status "waiting" 20 "守护服务已启动：UnityMain→CPU${MAIN_CORE} / 渲染线程→CPU${GFX_CORE}，等待终末地启动…" "" "" "" ""
log_line "service start: MAIN=CPU${MAIN_CORE} GFX=CPU${GFX_CORE} profile=${PROFILE}"

LAST_ACTIVE_PKG=""
LAST_PROFILE=""
LAST_STATE=""

while true; do
    load_config

    FOUND_PKG=""
    FOUND_PID=""
    for p in $TARGET_PKGS; do
        pid=$(find_first_pid "$p")
        if [ -n "$pid" ]; then
            FOUND_PKG="$p"
            FOUND_PID="$pid"
            break
        fi
    done

    if [ -n "$FOUND_PID" ]; then
        # 同一包名的所有进程都绑核（Unity 有时会拆出渲染子进程）
        for one in $(collect_pids "$FOUND_PKG"); do
            lock_game_threads "$one" "$MAIN_MASK_HEX" "$GFX_MASK_HEX"
        done

        if [ "$PROFILE" = "1" ]; then
            apply_cpu_governor
            apply_cpu_lock_max
            apply_gpu_dynamic "${GPU_MIN_MHZ:-300}"
            sync_profile_flag
            gpu_desc="GPU 动态 ${GPU_MIN_MHZ:-300}MHz~最高频"
            write_status "active" 100 \
                "配置1运行中：Main×${BOUND_MAIN}→CPU${MAIN_CORE}、Gfx×${BOUND_GFX}→CPU${GFX_CORE}，CPU 锁频 ${CPU_LOCKED}/${CPU_LOCK_TARGET}，${gpu_desc}" \
                "$FOUND_PKG" "$FOUND_PID" "$MAIN_TIDS_FOUND" "$GFX_TIDS_FOUND"
            if [ "$LAST_STATE" != "active1" ]; then
                log_line "profile1 active: pkg=$FOUND_PKG pid=$FOUND_PID main=[$MAIN_TIDS_FOUND] gfx=[$GFX_TIDS_FOUND] cpu_lock=${CPU_LOCKED}/${CPU_LOCK_TARGET} gpu_ok=${GPU_LOCK_OK} fail=[${CPU_LOCK_FAILED}]"
                LAST_STATE="active1"
            fi
        else
            if [ "$LAST_PROFILE" != "2" ] || [ -z "$LAST_ACTIVE_PKG" ]; then
                restore_freqs
            fi
            sync_profile_flag
            write_status "active" 100 \
                "配置2运行中：Main×${BOUND_MAIN}→CPU${MAIN_CORE}、Gfx×${BOUND_GFX}→CPU${GFX_CORE}，频率交由设备自主调度" \
                "$FOUND_PKG" "$FOUND_PID" "$MAIN_TIDS_FOUND" "$GFX_TIDS_FOUND"
            if [ "$LAST_STATE" != "active2" ]; then
                log_line "profile2 active: pkg=$FOUND_PKG pid=$FOUND_PID"
                LAST_STATE="active2"
            fi
        fi

        LAST_ACTIVE_PKG="$FOUND_PKG"
        LAST_PROFILE="$PROFILE"
    else
        if [ -n "$LAST_ACTIVE_PKG" ]; then
            restore_freqs
            log_line "游戏退出，频率/governor 已恢复"
            LAST_ACTIVE_PKG=""
        fi
        if [ "$LAST_STATE" != "waiting" ]; then
            write_status "waiting" 25 "待机监控中：未检测到游戏进程，CPU/GPU 已恢复默认" "" "" "" ""
            LAST_STATE="waiting"
        fi
        LAST_PROFILE=""
    fi

    sleep "${POLL_INTERVAL:-3}"
done
