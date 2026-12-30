#!/system/bin/sh
# 卸载：恢复默认频率/governor，并关闭 LSP 渲染修改（保留持久配置目录，方便重装后继续用）
MODDIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
if [ -f "$MODDIR/scripts/common.sh" ]; then
    . "$MODDIR/scripts/common.sh"
    load_config
    resolve_paths
    restore_freqs
fi

printf '0\n' > /data/local/tmp/endfield_profile 2>/dev/null
chmod 644 /data/local/tmp/endfield_profile 2>/dev/null
printf '{"enabled":0,"profile":2,"mode":"height","width":2560,"height":1440,"scale":1.0}\n' > /data/local/tmp/endfield_profile.json 2>/dev/null
chmod 644 /data/local/tmp/endfield_profile.json 2>/dev/null
rm -f /data/local/tmp/endfield_lsp_status.json 2>/dev/null
