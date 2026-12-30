#!/system/bin/sh
# Endfield 终末地优化器 · WebUI 配置切换
SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
MODDIR="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
. "$MODDIR/scripts/common.sh"

emit_json() {
    printf '__EF_BEGIN__%s__EF_END__\n' "$1"
}

NEW_PROFILE="$1"
case "$NEW_PROFILE" in
    1|2) ;;
    *)
        emit_json '{"ok":false,"error":"invalid_profile"}'
        exit 1
        ;;
esac

UID_NUM=$(to_int "$(id -u 2>/dev/null)")
if [ "$UID_NUM" != "0" ]; then
    emit_json "$(printf '{"ok":false,"error":"not_root","uid":"%s"}' "$UID_NUM")"
    exit 1
fi

load_config
resolve_paths

TMP_CFG="${CONFIG_FILE}.tmp"
cat > "$TMP_CFG" 2>/dev/null <<EOF
# Endfield 终末地优化器配置
# mode: fixed=固定宽高 / height=固定短边(默认1440) / width=固定宽度 / scale=按倍数
PROFILE=$NEW_PROFILE
TARGET_PKGS="$TARGET_PKGS"
MAIN_CORE=$MAIN_CORE
GFX_CORE=$GFX_CORE
GPU_MIN_MHZ=$GPU_MIN_MHZ
POLL_INTERVAL=$POLL_INTERVAL
CPU_GOVERNOR=$CPU_GOVERNOR
RENICE_BOOST=$RENICE_BOOST
FULLSCAN_INTERVAL=$FULLSCAN_INTERVAL
LOG_ENABLED=$LOG_ENABLED
ENABLE_LSP=$ENABLE_LSP
LSP_MODE=$LSP_MODE
LSP_WIDTH=$LSP_WIDTH
LSP_HEIGHT=$LSP_HEIGHT
LSP_SCALE=$LSP_SCALE
EOF

if [ ! -s "$TMP_CFG" ] || ! mv -f "$TMP_CFG" "$CONFIG_FILE" 2>/dev/null; then
    rm -f "$TMP_CFG" 2>/dev/null
    emit_json '{"ok":false,"error":"config_write_failed"}'
    exit 1
fi
chmod 644 "$CONFIG_FILE" 2>/dev/null

# 读回校验，避免只读挂载导致“假成功”
RB=$(sed -n 's/^PROFILE=//p' "$CONFIG_FILE" 2>/dev/null | tr -d '[:space:]')
if [ "$RB" != "$NEW_PROFILE" ]; then
    emit_json '{"ok":false,"error":"config_readback_mismatch"}'
    exit 1
fi

backup_default_freqs
sync_profile_flag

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
    for one in $(collect_pids "$FOUND_PKG"); do
        lock_game_threads "$one" "$MAIN_MASK_HEX" "$GFX_MASK_HEX"
    done
    if [ "$NEW_PROFILE" = "1" ]; then
        apply_cpu_governor
        apply_cpu_lock_max
        apply_gpu_dynamic "${GPU_MIN_MHZ:-300}"
        write_status "active" 100 \
            "已切换至配置1：CPU 锁频 ${CPU_LOCKED}/${CPU_LOCK_TARGET}，GPU 动态 ${GPU_MIN_MHZ:-300}MHz~最高频，2K 渲染已通知 LSP" \
            "$FOUND_PKG" "$FOUND_PID" "$MAIN_TIDS_FOUND" "$GFX_TIDS_FOUND"
    else
        restore_freqs
        write_status "active" 100 \
            "已切换至配置2：保持绑核，频率交由设备自主调度，LSP 渲染修改已关闭" \
            "$FOUND_PKG" "$FOUND_PID" "$MAIN_TIDS_FOUND" "$GFX_TIDS_FOUND"
    fi
else
    restore_freqs
    write_status "waiting" 30 "已保存配置${NEW_PROFILE}，将在游戏启动后自动生效" "" "" "" ""
fi

log_line "WebUI 切换配置 -> ${NEW_PROFILE}"
emit_json "$(printf '{"ok":true,"profile":%s}' "$NEW_PROFILE")"
