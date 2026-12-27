#!/bin/zsh
# 编译 iPhone 端「Z录相机」并安装到用 USB 连接的 iPhone。
# 前提：已在 Config/Local.xcconfig 配置 DEVELOPMENT_TEAM，Xcode 已登录开发者账号，iPhone 已开启开发者模式并信任此电脑。
# 用法：./Scripts/install_iphone.sh [设备UDID]
set -euo pipefail
cd "$(dirname "$0")/.."
BUILD="$HOME/Library/Developer/ZCamBuild"
LOG="$(mktemp -t zcam_ios_build)"
trap 'rm -f "$LOG"' EXIT

DEVICE="${1:-}"
if [[ -z "$DEVICE" ]]; then
  LIST="$(xcrun devicectl list devices 2>/dev/null || true)"
  # 优先选择当前 USB/活跃 connected 的 iPhone/iPad，其次 available (paired)
  DEVICE="$(print -r -- "$LIST" | awk '/[[:space:]]connected[[:space:]]/ && /iPhone|iPad/ {for(i=1;i<=NF;i++) if ($i ~ /^[0-9A-Fa-f]{8}-[0-9A-Fa-f]{16}$/) {print $i; exit}}')"
  if [[ -z "$DEVICE" ]]; then
    DEVICE="$(print -r -- "$LIST" | awk '/available \(paired\)/ && /iPhone|iPad/ {for(i=1;i<=NF;i++) if ($i ~ /^[0-9A-Fa-f]{8}-[0-9A-Fa-f]{16}$/) {print $i; exit}}')"
  fi
fi
if [[ -z "$DEVICE" ]]; then
  echo "❌ 没有找到已连接的 iPhone，请用数据线连接并解锁手机后重试。"
  echo "当前系统识别到的设备："
  xcrun devicectl list devices 2>/dev/null || true
  exit 1
fi
echo "📱 目标设备 UDID：$DEVICE"

if [ -x ./Tools/bin/xcodegen_dist/bin/xcodegen ]; then
  ./Tools/bin/xcodegen_dist/bin/xcodegen generate --spec project.yml --quiet
elif command -v xcodegen >/dev/null 2>&1; then
  xcodegen generate --spec project.yml --quiet
fi
echo "正在编译并签名 iPhone 端 Z录相机（Release）…"
# 优先使用本机已缓存的描述文件（无需联网/账号会话）；若尚未签发再尝试自动签发
if ! xcodebuild -project ZCam.xcodeproj -scheme ZCamPhone -configuration Release \
  -destination "id=$DEVICE" SYMROOT="$BUILD" build >"$LOG" 2>&1; then
  if ! xcodebuild -project ZCam.xcodeproj -scheme ZCamPhone -configuration Release \
    -destination "id=$DEVICE" -allowProvisioningUpdates \
    SYMROOT="$BUILD" build >"$LOG" 2>&1; then
    echo "❌ 编译或签名失败，错误详情："
    grep -E "error:|Signing|profile|account|BUILD FAILED" "$LOG" || tail -n 50 "$LOG"
    echo ""
    echo "💡 如果提示找不到账号/描述文件，请打开 Xcode → 打开 ZCam.xcodeproj → 左上角选 ZCamPhone + 你的 iPhone → 点 ▶ 运行一次即可。"
    exit 1
  fi
fi

APP="$BUILD/Release-iphoneos/ZCamPhone.app"
[ -d "$APP" ] || { echo "❌ 编译产物不存在：$APP"; exit 1; }

echo "正在安装到设备 $DEVICE …"
xcrun devicectl device install app --device "$DEVICE" "$APP"
echo "✅ 安装完成！现在在 iPhone 桌面上点开「Z录相机」即可。"
