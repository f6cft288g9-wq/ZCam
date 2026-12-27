#!/bin/zsh
# 编译 Mac 端「Z录相机.app」（Release），放到 02_安装包（如果存在），并可选复制到「应用程序」文件夹。
# 用法：./Scripts/build_mac.sh [--install]
set -euo pipefail
cd "$(dirname "$0")/.."
ROOT="$(cd .. && pwd)"
BUILD="$HOME/Library/Developer/ZCamBuild"
LOG="$(mktemp -t zcam_mac_build)"
trap 'rm -f "$LOG"' EXIT

if [ -x ./Tools/bin/xcodegen_dist/bin/xcodegen ]; then
  ./Tools/bin/xcodegen_dist/bin/xcodegen generate --spec project.yml --quiet
elif command -v xcodegen >/dev/null 2>&1; then
  xcodegen generate --spec project.yml --quiet
fi

echo "正在编译 Mac 端 Z录相机（Release）…"
if ! xcodebuild -project ZCam.xcodeproj -scheme ZCamMac -configuration Release \
  SYMROOT="$BUILD" build >"$LOG" 2>&1; then
  echo "❌ 编译失败，错误详情："
  grep -E "error:|BUILD FAILED" "$LOG" || tail -n 40 "$LOG"
  exit 1
fi

APP="$BUILD/Release/ZCam.app"
[ -d "$APP" ] || { echo "❌ 编译产物不存在：$APP"; exit 1; }
OUT_DIR="dist"
if [ -d "$ROOT/02_安装包" ]; then
  OUT_DIR="$ROOT/02_安装包"
fi
mkdir -p "$OUT_DIR"
rm -rf "$OUT_DIR/Z录相机.app"
ditto "$APP" "$OUT_DIR/Z录相机.app"
echo "✅ 已生成：$OUT_DIR/Z录相机.app"

if [[ "${1:-}" == "--install" ]]; then
  pkill -x ZCam 2>/dev/null || true
  rm -rf "/Applications/Z录相机.app"
  ditto "$APP" "/Applications/Z录相机.app"
  echo "✅ 已安装到：/Applications/Z录相机.app"
fi
