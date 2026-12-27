#!/bin/zsh
# 编译 Mac 端通用架构（Apple Silicon + Intel）Release 版，并打包为可公开发布的 .dmg。
# 若本机已安装「Developer ID Application」证书，自动进行 Hardened Runtime 签名；
# 若同时传入 --notarize-profile <名称>，则自动提交苹果官方公证并装订票据（staple）。
#
# 用法：
#   ./Scripts/release_mac_dmg.sh
#   ./Scripts/release_mac_dmg.sh --notarize-profile ZCamNotary
#   ./Scripts/release_mac_dmg.sh --sign "Developer ID Application: ..." --notarize-profile ZCamNotary
set -euo pipefail
cd "$(dirname "$0")/.."

ROOT="$(cd .. && pwd)"
BUILD="$HOME/Library/Developer/ZCamBuild/UniversalRelease"
LOG="$(mktemp -t zcam_dmg_build)"
STAGE="$(mktemp -d -t zcam_dmg_stage)"
SIGN_IDENTITY=""
NOTARY_PROFILE=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --sign)
      SIGN_IDENTITY="${2:-}"
      shift 2
      ;;
    --notarize-profile)
      NOTARY_PROFILE="${2:-}"
      shift 2
      ;;
    -h|--help)
      sed -n '2,12p' "$0"
      exit 0
      ;;
    *)
      echo "未知参数：$1"
      exit 2
      ;;
  esac
done

cleanup() {
  rm -rf "$LOG" "$STAGE"
}
trap cleanup EXIT

if [ -x ./Tools/bin/xcodegen_dist/bin/xcodegen ]; then
  ./Tools/bin/xcodegen_dist/bin/xcodegen generate --spec project.yml --quiet
elif command -v xcodegen >/dev/null 2>&1; then
  xcodegen generate --spec project.yml --quiet
fi

VERSION="$(awk -F': ' '/MARKETING_VERSION:/ {gsub(/"/, "", $2); print $2; exit}' project.yml)"
VERSION="${VERSION:-1.0.0}"

# 自动检测 Developer ID Application 证书（公开发布用）
if [[ -z "$SIGN_IDENTITY" ]]; then
  SIGN_IDENTITY="$(security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/Developer ID Application:/ {print $2; exit}' || true)"
fi

if [[ -n "$NOTARY_PROFILE" && -z "$SIGN_IDENTITY" ]]; then
  echo "❌ 开启公证需要「Developer ID Application」证书，但本机钥匙串里暂未找到。"
  echo "   请在 Xcode → Settings → Accounts → Manage Certificates → 点 + 创建 Developer ID Application 后重试。"
  exit 1
fi

echo "🔨 [1/4] 正在编译通用架构 Mac 版 Z录相机 v${VERSION}（arm64 + x86_64）…"
rm -rf "$BUILD"
if ! xcodebuild -project ZCam.xcodeproj -scheme ZCamMac -configuration Release \
  ARCHS="arm64 x86_64" ONLY_ACTIVE_ARCH=NO \
  SYMROOT="$BUILD" build >"$LOG" 2>&1; then
  echo "❌ 编译失败："
  grep -E "error:|BUILD FAILED" "$LOG" || tail -n 50 "$LOG"
  exit 1
fi

BUILT_APP="$BUILD/Release/ZCam.app"
[ -d "$BUILT_APP" ] || { echo "❌ 找不到编译产物：$BUILT_APP"; exit 1; }

ARCH_INFO="$(lipo -info "$BUILT_APP/Contents/MacOS/ZCam")"
echo "   架构校验：$ARCH_INFO"
if [[ "$ARCH_INFO" != *"arm64"* || "$ARCH_INFO" != *"x86_64"* ]]; then
  echo "❌ 未包含完整双架构（arm64 + x86_64）"
  exit 1
fi

APP_PATH="$STAGE/Z录相机.app"
ditto "$BUILT_APP" "$APP_PATH"
xattr -cr "$APP_PATH" 2>/dev/null || true

echo "🔏 [2/4] 代码签名…"
if [[ -n "$SIGN_IDENTITY" ]]; then
  echo "   使用公开发布证书：$SIGN_IDENTITY"
  codesign --force --deep --options runtime --timestamp --sign "$SIGN_IDENTITY" "$APP_PATH"
else
  echo "   ⚠️ 未找到 Developer ID Application 证书，保留本机开发签名（适合本机测试，对外分发前建议用 Developer ID 签名并公证）。"
fi
codesign --verify --deep --strict "$APP_PATH"
echo "   签名校验：通过"

echo "📦 [3/4] 打包 DMG 安装镜像…"
ln -s /Applications "$STAGE/Applications"

OUT_DIR="dist"
if [ -d "$ROOT/02_安装包" ]; then
  OUT_DIR="$ROOT/02_安装包"
fi
mkdir -p "$OUT_DIR"
DMG_NAME="ZCam-v${VERSION}-universal.dmg"
DMG_PATH="$OUT_DIR/$DMG_NAME"
rm -f "$DMG_PATH" "${DMG_PATH}.sha256"

hdiutil create \
  -volname "Z录相机 v${VERSION}" \
  -srcfolder "$STAGE" \
  -ov \
  -fs HFS+ \
  -format UDZO \
  -imagekey zlib-level=9 \
  "$DMG_PATH" >/dev/null

if [[ -n "$SIGN_IDENTITY" ]]; then
  codesign --force --timestamp --sign "$SIGN_IDENTITY" "$DMG_PATH"
fi

if [[ -n "$NOTARY_PROFILE" ]]; then
  echo "🍎 [4/4] 提交苹果官方公证（Profile: $NOTARY_PROFILE）…"
  xcrun notarytool submit "$DMG_PATH" --keychain-profile "$NOTARY_PROFILE" --wait
  echo "   装订公证票据（staple）…"
  xcrun stapler staple "$DMG_PATH"
  xcrun stapler validate "$DMG_PATH"
  echo "✅ 公证并装订完成！任意用户的 Mac 下载后均可直接双击打开。"
else
  echo "ℹ️ [4/4] 未指定 --notarize-profile，已跳过苹果公证。"
  if [[ -z "$SIGN_IDENTITY" ]]; then
    echo "   对外发布前请先按 PUBLISHING.md 完成两步："
    echo "   1) Xcode → Settings → Accounts → Manage Certificates → + 创建 Developer ID Application"
    echo "   2) 执行 xcrun notarytool store-credentials ZCamNotary 后，运行："
    echo "      ./Scripts/release_mac_dmg.sh --notarize-profile ZCamNotary"
  else
    echo "   运行以下命令即可完成公证："
    echo "      ./Scripts/release_mac_dmg.sh --notarize-profile ZCamNotary"
  fi
fi

(cd "$OUT_DIR" && shasum -a 256 "$DMG_NAME" > "${DMG_NAME}.sha256")
DMG_SIZE="$(du -h "$DMG_PATH" | awk '{print $1}')"
echo ""
echo "🎉 打包完成："
echo "   DMG：$DMG_PATH（$DMG_SIZE）"
echo "   SHA256：$(cat "${DMG_PATH}.sha256")"
