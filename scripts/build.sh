#!/bin/zsh
set -euo pipefail

# PDF2Img 一键构建与打包脚本（Universal Binary: arm64 + x86_64）

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
BUILD_WF="$ROOT_DIR/build/PDF 转图片.workflow"
RES_DIR="$BUILD_WF/Contents/Resources"
PKG_DIR="$ROOT_DIR/dist/PDF2Img-macOS"
ZIP_PATH="$ROOT_DIR/dist/PDF2Img-macOS-universal.zip"

echo "=== 1/4 准备 .workflow 模板 ==="
rm -rf "$BUILD_WF"
mkdir -p "$RES_DIR"
cp "$ROOT_DIR/workflow/PDF 转图片.workflow/Contents/Info.plist" "$BUILD_WF/Contents/"
cp "$ROOT_DIR/workflow/PDF 转图片.workflow/Contents/document.wflow" "$BUILD_WF/Contents/"

echo "=== 2/4 编译 Universal Swift 主程序（arm64 + x86_64）==="
swiftc -O -parse-as-library -target arm64-apple-macos13.0 \
  "$ROOT_DIR/src/PDF2Img.swift" \
  -o "$ROOT_DIR/build/PDF2Img-arm64"
swiftc -O -parse-as-library -target x86_64-apple-macos13.0 \
  "$ROOT_DIR/src/PDF2Img.swift" \
  -o "$ROOT_DIR/build/PDF2Img-x86_64"
/usr/bin/lipo -create \
  "$ROOT_DIR/build/PDF2Img-arm64" \
  "$ROOT_DIR/build/PDF2Img-x86_64" \
  -output "$RES_DIR/PDF2Img"
/usr/bin/codesign --force --sign - "$RES_DIR/PDF2Img"

echo "=== 3/4 生成应用图标与访达菜单自定图标 ==="
swift "$ROOT_DIR/src/generate_icon.swift" "$RES_DIR/AppIcon.png"

# 生成多分辨率 workflowIcon.icns，并写入 document.wflow 自定图标数据
ICONSET_DIR="$ROOT_DIR/build/workflowIcon.iconset"
rm -rf "$ICONSET_DIR"
mkdir -p "$ICONSET_DIR"
for sz in 16 32 128 256 512; do
  /usr/bin/sips -z $sz $sz "$RES_DIR/AppIcon.png" --out "$ICONSET_DIR/icon_${sz}x${sz}.png" >/dev/null
  if [ "$sz" -lt 512 ]; then
    sz2=$((sz * 2))
    /usr/bin/sips -z $sz2 $sz2 "$RES_DIR/AppIcon.png" --out "$ICONSET_DIR/icon_${sz}x${sz}@2x.png" >/dev/null
  fi
done
/usr/bin/iconutil -c icns "$ICONSET_DIR" -o "$RES_DIR/workflowIcon.icns"

/usr/bin/python3 - "$BUILD_WF/Contents/document.wflow" "$RES_DIR/AppIcon.png" <<'PY'
import pathlib, plistlib, sys
wflow_path = pathlib.Path(sys.argv[1])
png_bytes = pathlib.Path(sys.argv[2]).read_bytes()
doc = plistlib.loads(wflow_path.read_bytes())
meta = doc.setdefault("workflowMetaData", {})
meta["customImageFileData"] = png_bytes
meta["customImageFileExtension"] = "png"
meta.pop("systemImageName", None)
wflow_path.write_bytes(plistlib.dumps(doc))
PY

echo "=== 4/4 组装分发包与压缩归档 ==="
rm -rf "$PKG_DIR" "$ZIP_PATH"
mkdir -p "$PKG_DIR"
/usr/bin/ditto "$BUILD_WF" "$PKG_DIR/PDF 转图片.workflow"
cp "$ROOT_DIR/installer/点我安装.command" "$PKG_DIR/"
cp "$ROOT_DIR/installer/点我卸载.command" "$PKG_DIR/"
cp "$ROOT_DIR/installer/使用说明.txt" "$PKG_DIR/"
chmod +x "$PKG_DIR/点我安装.command" "$PKG_DIR/点我卸载.command"

/usr/bin/ditto -c -k --sequesterRsrc --keepParent "$PKG_DIR" "$ZIP_PATH"

echo ""
echo "✅ 构建完成！"
echo "   二进制架构：$(/usr/bin/lipo -info "$RES_DIR/PDF2Img")"
echo "   分发目录：  $PKG_DIR"
echo "   压缩包：    $ZIP_PATH ($(du -h "$ZIP_PATH" | awk '{print $1}'))"
