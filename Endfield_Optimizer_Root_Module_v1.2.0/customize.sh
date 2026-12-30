#!/system/bin/sh
ui_print "****************************************"
ui_print "  Endfield 终末地性能优化器 v1.2.0"
ui_print "  支持: Magisk / KernelSU / APatch"
ui_print "  WebUI: KernelSU / APatch / MMRL / WebUI X"
ui_print "****************************************"

set_perm_recursive "$MODPATH" 0 0 0755 0644
for f in service.sh action.sh uninstall.sh; do
    [ -f "$MODPATH/$f" ] && set_perm "$MODPATH/$f" 0 0 0755
done
set_perm_recursive "$MODPATH/scripts" 0 0 0755 0755
[ -f "$MODPATH/config.conf" ] && set_perm "$MODPATH/config.conf" 0 0 0644
[ -f "$MODPATH/webroot/index.html" ] && set_perm "$MODPATH/webroot/index.html" 0 0 0644

mkdir -p /data/local/tmp
mkdir -p /data/adb/endfield_optimizer/logs
chmod 755 /data/adb/endfield_optimizer /data/adb/endfield_optimizer/logs 2>/dev/null

# 首次安装才落地默认配置；升级时保留用户已有设置
if [ ! -f /data/adb/endfield_optimizer/config.conf ]; then
    cp -f "$MODPATH/config.conf" /data/adb/endfield_optimizer/config.conf 2>/dev/null
    chmod 644 /data/adb/endfield_optimizer/config.conf 2>/dev/null
fi

CFG=/data/adb/endfield_optimizer/config.conf
[ -f "$CFG" ] || CFG="$MODPATH/config.conf"

if [ -f "$CFG" ]; then
    . "$CFG"
    if [ "${PROFILE:-1}" = "1" ] && [ "${ENABLE_LSP:-1}" = "1" ]; then
        ACTIVE=1
    else
        ACTIVE=0
    fi
    echo "$ACTIVE" > /data/local/tmp/endfield_profile
    chmod 644 /data/local/tmp/endfield_profile

    printf '{"enabled":%s,"profile":%s,"mode":"%s","width":%s,"height":%s,"scale":%s,"updated":%s}\n' \
        "$ACTIVE" "${PROFILE:-1}" "${LSP_MODE:-height}" "${LSP_WIDTH:-2560}" "${LSP_HEIGHT:-1440}" "${LSP_SCALE:-1.0}" "$(date +%s 2>/dev/null)" \
        > /data/local/tmp/endfield_profile.json
    chmod 644 /data/local/tmp/endfield_profile.json
fi

ui_print "- 安装完成，重启设备后后台守护生效。"
ui_print "- v1.2.0：节点缓存、写前比较、全量扫描降频、governor 备份恢复、LSP 状态联动。"
ui_print "- 配置持久化在 /data/adb/endfield_optimizer/config.conf，升级不再重置。"
