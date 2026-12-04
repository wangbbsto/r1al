#!/usr/bin/env bash
# tsl模块 一键出 unsigned IPA（在 macOS 上运行）
#
# 用法：
#   cd Tsl模块/tools && ./build_ipa_mac.sh
#   或任意目录：/path/to/Tsl模块/tools/build_ipa_mac.sh
#
# 产出：Tsl模块/dist/tsl模块_<版本>.ipa（未签名，需 AltStore/Sideloadly 或自有证书再签）
# 依赖：Xcode（含命令行工具）、Flutter stable、CocoaPods
set -euo pipefail

APP_NAME="Tsl模块"                 # 显示名（大写 T，和包内一致）
BUNDLE_ID="com.tslmodule"
PROJECT_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$PROJECT_ROOT"

echo "== 环境检查 =="
command -v flutter >/dev/null || { echo "缺少 flutter，请先安装 Flutter stable"; exit 1; }
command -v xcodebuild >/dev/null || { echo "缺少 Xcode，请从 App Store 安装并执行 sudo xcode-select -s /Applications/Xcode.app"; exit 1; }
flutter --version | head -3
xcodebuild -version

VERSION=$(grep -m1 '^version:' pubspec.yaml | awk '{print $2}' | cut -d+ -f1)
[ -n "$VERSION" ] || { echo "读不到 pubspec.yaml 的 version"; exit 1; }
echo "版本: $VERSION"

echo "== 依赖 =="
flutter pub get

if [ -f ios/Podfile ]; then
  echo "== pod install =="
  (cd ios && pod install --repo-update)
else
  echo "== 无 ios/Podfile，flutter build 时会自动生成 =="
fi

echo "== 构建（不签名）=="
flutter build ios --release --no-codesign --dart-define=APP_VER="$VERSION"

APP_PATH="build/ios/iphoneos/Runner.app"
[ -d "$APP_PATH" ] || APP_PATH="build/ios/archive/Runner.xcarchive/Products/Applications/Runner.app"
[ -d "$APP_PATH" ] || { echo "找不到 Runner.app，构建可能失败"; exit 1; }

echo "== 打包 Payload =="
rm -rf dist Payload
mkdir -p dist Payload
cp -R "$APP_PATH" Payload/
plutil -replace CFBundleIdentifier -string "$BUNDLE_ID" Payload/Runner.app/Info.plist
plutil -replace CFBundleDisplayName -string "$APP_NAME" Payload/Runner.app/Info.plist
plutil -replace CFBundleShortVersionString -string "$VERSION" Payload/Runner.app/Info.plist

OUT="dist/tsl模块_${VERSION}.ipa"
/usr/bin/zip -qry "$OUT" Payload
rm -rf Payload

echo "== 校验 =="
plutil -p "$APP_PATH/Info.plist" | grep -E 'CFBundleIdentifier|CFBundleDisplayName|CFBundleShortVersionString|MinimumOSVersion' || true
ls -lh "$OUT"
echo
echo "完成：$PROJECT_ROOT/$OUT"
echo "安装提示：该 IPA 未签名，需用 AltStore / Sideloadly / 自有开发者证书重签后才能装真机。"
