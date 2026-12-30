#!/system/bin/sh
# Endfield 终末地优化器 · 模块操作按钮（KernelSU / APatch 的“执行”）
MODDIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
. "$MODDIR/scripts/common.sh"

load_config
if [ "$PROFILE" = "1" ]; then
    NEXT=2
else
    NEXT=1
fi

OUT=$(sh "$MODDIR/scripts/apply_profile.sh" "$NEXT" 2>/dev/null)
case "$OUT" in
    *'"ok":true'*)
        echo "已切换至配置 ${NEXT}"
        ;;
    *)
        echo "切换失败：$OUT"
        ;;
esac

load_config
echo "当前配置：${PROFILE}（1=2K 性能 / 2=默认均衡）"
echo "节点：Main=CPU${MAIN_CORE} Gfx=CPU${GFX_CORE} GPU=${GPU_DIR:-未识别}"
echo "LSP 配置：mode=${LSP_MODE} 长边/宽=${LSP_HEIGHT} 目标宽=${LSP_WIDTH}"
