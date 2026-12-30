#!/system/bin/sh
# Endfield 终末地优化器 · 实时遥测
SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
MODDIR="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
. "$MODDIR/scripts/common.sh"

load_config
resolve_paths
UID_NUM=$(to_int "$(id -u 2>/dev/null)")

cpu_json=""
cpu_count=0
for cpupath in /sys/devices/system/cpu/cpu[0-9]*; do
    [ -d "$cpupath" ] || continue
    cname="${cpupath##*/}"
    idx="${cname#cpu}"
    case "$idx" in ''|*[!0-9]*) continue ;; esac
    pair=$(get_cpu_freq_pair "$idx")
    IFS=: read -r online cur max <<EOF
$pair
EOF
    online=$(to_uint "$online")
    cur=$(to_uint "$cur")
    max=$(to_uint "$max")
    if [ "$max" -eq 0 ] && [ "$cur" -eq 0 ] && [ ! -d "$cpupath/cpufreq" ]; then
        continue
    fi
    item=$(printf '{"cpu":%s,"online":%s,"cur_khz":%s,"max_khz":%s}' "$idx" "$online" "$cur" "$max")
    if [ -n "$cpu_json" ]; then
        cpu_json="${cpu_json},${item}"
    else
        cpu_json="$item"
    fi
    cpu_count=$((cpu_count + 1))
done

gpu_cur=0
gpu_min=0
gpu_max=0
gpu_unit="Hz"
gpu_node=""
gdir="$GPU_DIR"
[ -n "$gdir" ] || gdir=$(find_gpu_devfreq)
if [ -n "$gdir" ]; then
    gpu_node="$(json_escape "$gdir")"
    gpu_cur=$(to_uint "$(read_sys "$gdir/cur_freq" 2>/dev/null)")
    gpu_min=$(to_uint "$(read_sys "$gdir/min_freq" 2>/dev/null)")
    gpu_max=$(to_uint "$(read_sys "$gdir/max_freq" 2>/dev/null)")
    if [ "$gpu_cur" -eq 0 ] && [ -r /sys/class/kgsl/kgsl-3d0/gpuclk ]; then
        gpu_cur=$(to_uint "$(read_sys /sys/class/kgsl/kgsl-3d0/gpuclk 2>/dev/null)")
    fi
    if [ "$gpu_max" -eq 0 ] && [ -r /sys/class/kgsl/kgsl-3d0/max_gpuclk ]; then
        gpu_max=$(to_uint "$(read_sys /sys/class/kgsl/kgsl-3d0/max_gpuclk 2>/dev/null)")
    fi
    if [ "$gpu_max" -gt 0 ] && [ "$gpu_max" -le 10000000 ] 2>/dev/null; then
        gpu_unit="kHz"
    fi
fi

bat_temp_mc=0
for bpath in /sys/class/power_supply/battery/temp /sys/class/power_supply/bms/temp; do
    if [ -r "$bpath" ]; then
        raw=$(to_int "$(read_sys "$bpath" 2>/dev/null)")
        if [ "$raw" -gt 0 ] 2>/dev/null; then
            if [ "$raw" -gt 1000 ]; then
                bat_temp_mc="$raw"
            elif [ "$raw" -gt 100 ]; then
                bat_temp_mc=$((raw * 100))
            else
                bat_temp_mc=$((raw * 1000))
            fi
            break
        fi
    fi
done

soc_temp_mc=0
fallback_temp_mc=0
for tz in /sys/class/thermal/thermal_zone*; do
    [ -r "$tz/temp" ] || continue
    ttype=$(read_sys "$tz/type" 2>/dev/null | tr 'A-Z' 'a-z')
    tval=$(to_int "$(read_sys "$tz/temp" 2>/dev/null)")
    [ "$tval" -gt 0 ] 2>/dev/null || continue
    if [ "$tval" -lt 150 ]; then
        tval=$((tval * 1000))
    elif [ "$tval" -lt 1500 ]; then
        tval=$((tval * 100))
    fi
    [ "$tval" -ge 10000 ] && [ "$tval" -le 130000 ] || continue

    case "$ttype" in
        *cpu*|*soc*|*tsens*|*skin*|*ap*|*mtktscpu*|*big*|*prime*|*little*|*cluster*|*quiet*)
            [ "$tval" -gt "$soc_temp_mc" ] && soc_temp_mc="$tval"
            ;;
        *battery*|*bms*)
            [ "$bat_temp_mc" -eq 0 ] && bat_temp_mc="$tval"
            ;;
        *)
            [ "$tval" -gt "$fallback_temp_mc" ] && fallback_temp_mc="$tval"
            ;;
    esac
done
[ "$soc_temp_mc" -eq 0 ] && soc_temp_mc="$fallback_temp_mc"

status_json=$(printf '{"state":"waiting","progress":15,"message":"等待守护服务写入状态…","profile":%s,"package":"","pid":"","main_tids":"","gfx_tids":"","cpu_main":"CPU%s","cpu_gfx":"CPU%s","cpu_locked":0,"cpu_lock_failed":"","governor":"","gpu_locked":0,"gpu_dir":"","lsp":null,"updated_at":""}' "$PROFILE" "$MAIN_CORE" "$GFX_CORE")
if [ -r "$STATUS_FILE" ] && [ -s "$STATUS_FILE" ]; then
    raw_st=$(tr -d '\r\n' < "$STATUS_FILE" 2>/dev/null)
    case "$raw_st" in
        \{*\}) status_json="$raw_st" ;;
    esac
fi
read_lsp_status

gov_cur=""
[ -n "$CPU_MAIN_POL" ] && gov_cur=$(read_sys "$CPU_MAIN_POL/scaling_governor" 2>/dev/null)

payload=$(printf '{"ok":true,"uid":%s,"moddir":"%s","cpu_count":%s,"config_profile":%s,"status":%s,"cpus":[%s],"gpu":{"cur":%s,"min":%s,"max":%s,"unit":"%s","node":"%s"},"temp":{"battery_mc":%s,"soc_mc":%s},"governor":"%s","cores":{"main":%s,"gfx":%s},"lsp_config":{"mode":"%s","width":%s,"height":%s,"scale":%s,"enabled":%s}}' \
    "$UID_NUM" "$(json_escape "$MODDIR")" "$cpu_count" "$PROFILE" "$status_json" "$cpu_json" \
    "$gpu_cur" "$gpu_min" "$gpu_max" "$gpu_unit" "$gpu_node" \
    "$bat_temp_mc" "$soc_temp_mc" "$(json_escape "$gov_cur")" "$MAIN_CORE" "$GFX_CORE" \
    "${LSP_MODE:-height}" "$(to_uint "$LSP_WIDTH")" "$(to_uint "$LSP_HEIGHT")" "${LSP_SCALE:-1.0}" "$(to_uint "$ENABLE_LSP")")
printf '__EF_BEGIN__%s__EF_END__\n' "$payload"
