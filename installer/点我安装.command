#!/bin/zsh
set -e

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SRC_WF="$SCRIPT_DIR/PDF 转图片.workflow"
DEST_DIR="$HOME/Library/Services"
DEST_WF="$DEST_DIR/PDF 转图片.workflow"

echo "======================================"
echo "   PDF2Img（PDF 转图片）- Mac 安装"
echo "======================================"
echo ""

if [ ! -d "$SRC_WF" ]; then
  echo "❌ 找不到安装包内的「PDF 转图片.workflow」，请确保先完整解压压缩包。"
  echo ""
  read -k 1 "?按任意键退出..."
  exit 1
fi

echo "正在安装到：$DEST_WF"
mkdir -p "$DEST_DIR"
rm -rf "$DEST_WF"
/usr/bin/ditto "$SRC_WF" "$DEST_WF"

echo "正在解除系统下载安全隔离标记..."
/usr/bin/xattr -dr com.apple.quarantine "$DEST_WF" 2>/dev/null || true

echo "正在启用访达右键快速操作并刷新缓存..."
/usr/bin/python3 - <<'PY' 2>/dev/null || true
import plistlib, subprocess
raw = subprocess.check_output(["defaults", "export", "pbs", "-"])
data = plistlib.loads(raw)
status = data.setdefault("NSServicesStatus", {})
status["(null) - PDF 转图片 - runWorkflowAsService"] = {
    "enabled_context_menu": True,
    "enabled_services_menu": True,
    "presentation_modes": {
        "ContextMenu": True,
        "FinderPreview": True,
        "ServicesMenu": True,
        "TouchBar": False,
    },
}
subprocess.run(["defaults", "import", "pbs", "-"], input=plistlib.dumps(data), check=True)
PY
/System/Library/CoreServices/pbs -flush >/dev/null 2>&1 || true
/System/Library/CoreServices/pbs -update >/dev/null 2>&1 || true

echo ""
echo "✅ 安装完成！"
echo ""
echo "使用方法："
echo "  1. 在「访达」中选中 1 份或多份 PDF 文件"
echo "  2. 右键 →「快速操作」→「PDF 转图片」"
echo "  3. 单页 PDF 直接在原目录输出高清 JPG；多页 PDF 自动新建「原文件名_图片」文件夹按页号存放"
echo ""
echo "💡 如果「快速操作」子菜单里暂未显示，点一下「快速操作 → 自定义…」勾选即可。"
echo ""

read -r "ANS?是否立即重启一次访达（Finder）以立刻刷新图标与菜单？[y/N] "
case "$ANS" in
  [yY]|[yY][eE][sS])
    killall Finder 2>/dev/null || true
    echo "已刷新访达。"
    ;;
  *)
    echo "跳过重启访达。"
    ;;
esac

echo ""
read -k 1 "?按任意键关闭此窗口..."
echo ""
