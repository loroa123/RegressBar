#!/usr/bin/env bash
# 编译 RegressBar 并打包。只用系统自带 Swift 工具链（Xcode 或 Command Line Tools）。
#   bash build.sh            # 本机架构，产物 build/RegressBar.app（含自测）
#   bash build.sh dist       # universal（arm64+x86_64）+ DMG，产物 dist/RegressBar-<版本>.dmg
set -euo pipefail
cd "$(dirname "$0")"
VERSION="${VERSION:-$(cat VERSION)}"
MODE="${1:-app}"
APP="build/RegressBar.app"
SRCS=(Sources/RegressBar.swift Sources/SystemMetrics.swift Sources/TestWho.swift Sources/TestTasks.swift Sources/TestProgress.swift Sources/TestHooks.swift Sources/TestlockReader.swift Sources/NetworkMetrics.swift Sources/NetworkView.swift Sources/Sensors.swift Sources/Vitals.swift Sources/Prefs.swift)

rm -rf "$APP"; mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

if [ "$MODE" = dist ]; then
  mkdir -p build/slices
  for arch in arm64 x86_64; do
    swiftc -O -swift-version 5 -parse-as-library -target "$arch-apple-macos13.0" "${SRCS[@]}" -o "build/slices/RegressBar-$arch"
  done
  lipo -create build/slices/RegressBar-arm64 build/slices/RegressBar-x86_64 -output "$APP/Contents/MacOS/RegressBar"
else
  swiftc -O -swift-version 5 -parse-as-library "${SRCS[@]}" -o "$APP/Contents/MacOS/RegressBar"
fi

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>io.github.loroa123.regressbar</string>
  <key>CFBundleName</key><string>RegressBar</string>
  <key>CFBundleExecutable</key><string>RegressBar</string>
  <key>CFBundleIconFile</key><string>RegressBar</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>$VERSION</string>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>LSUIElement</key><true/>
  <key>NSHumanReadableCopyright</key><string>MIT License</string>
</dict></plist>
PLIST
cp RegressBar.icns "$APP/Contents/Resources/RegressBar.icns"

# ad-hoc 签名（没有 Developer ID，未公证）；首次打开见 README
# 本机自用可设 RB_SIGN_IDENTITY="证书名"，让签名身份跨构建稳定（菜单栏管理器据此认图标）；公开发布保持 ad-hoc
codesign --force --sign "${RB_SIGN_IDENTITY:--}" "$APP" >/dev/null 2>&1 || echo "警告：ad-hoc 签名失败" >&2
"$APP/Contents/MacOS/RegressBar" --selftest > /dev/null || { echo "自测失败" >&2; exit 1; }
echo "built: $(pwd)/$APP"

if [ "$MODE" = dist ]; then
  rm -rf dist build/dmg; mkdir -p dist build/dmg
  cp -R "$APP" build/dmg/
  ln -s /Applications build/dmg/Applications
  DMG="dist/RegressBar-$VERSION.dmg"
  hdiutil create -volname "RegressBar $VERSION" -srcfolder build/dmg -ov -format UDZO "$DMG" >/dev/null
  (cd dist && shasum -a 256 "RegressBar-$VERSION.dmg" > "RegressBar-$VERSION.dmg.sha256")
  echo "dmg: $(pwd)/$DMG"; lipo -archs "$APP/Contents/MacOS/RegressBar"
fi
