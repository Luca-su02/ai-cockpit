#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")" && pwd)"
APP_NAME="AI Cockpit"
VERSION="1.0.3"
APP_BUNDLE="/Applications/${APP_NAME}.app"
CONTENTS="${APP_BUNDLE}/Contents"
MACOS_DIR="${CONTENTS}/MacOS"
RES_DIR="${CONTENTS}/Resources"
DIST_DIR="${ROOT_DIR}/dist"
DMG_PATH="${DIST_DIR}/AI-Cockpit-${VERSION}-universal.dmg"

echo "==> Building Pure-Swift Universal (arm64 + x86_64, macOS 13.0+) ${APP_NAME}.app ..."
rm -rf "${APP_BUNDLE}"
mkdir -p "${MACOS_DIR}" "${RES_DIR}" "${DIST_DIR}"

# 1. Compile Universal Binary targeting macOS 13.0+ (works on M1-M4 & Intel, macOS 13~27!)
swiftc -O -target arm64-apple-macosx13.0 \
  -framework Cocoa \
  -framework WebKit \
  "${ROOT_DIR}/macos/TelemetryCollector.swift" \
  "${ROOT_DIR}/macos/main.swift" \
  -o "/tmp/ai_cockpit_arm64"

swiftc -O -target x86_64-apple-macosx13.0 \
  -framework Cocoa \
  -framework WebKit \
  "${ROOT_DIR}/macos/TelemetryCollector.swift" \
  "${ROOT_DIR}/macos/main.swift" \
  -o "/tmp/ai_cockpit_x86_64"

lipo -create "/tmp/ai_cockpit_arm64" "/tmp/ai_cockpit_x86_64" -output "${MACOS_DIR}/${APP_NAME}"
rm -f "/tmp/ai_cockpit_arm64" "/tmp/ai_cockpit_x86_64"

# 2. Bundle web UI (no server.mjs or Node required!)
cp -R "${ROOT_DIR}/public" "${RES_DIR}/public"

# 3. Generate macOS AppIcon.icns
ICONSET_DIR="/tmp/AICockpit.iconset"
rm -rf "${ICONSET_DIR}"
mkdir -p "${ICONSET_DIR}"

swift - "${ICONSET_DIR}" <<'SWIFT'
import Cocoa

let outDir = CommandLine.arguments[1]
let sizes: [(String, Int)] = [
  ("icon_16x16.png", 16), ("icon_16x16@2x.png", 32),
  ("icon_32x32.png", 32), ("icon_32x32@2x.png", 64),
  ("icon_128x128.png", 128), ("icon_128x128@2x.png", 256),
  ("icon_256x256.png", 256), ("icon_256x256@2x.png", 512),
  ("icon_512x512.png", 512), ("icon_512x512@2x.png", 1024)
]

for (name, px) in sizes {
  let rep = NSBitmapImageRep(
    bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px,
    bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
    colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
  )!
  NSGraphicsContext.saveGraphicsState()
  NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
  let s = CGFloat(px)
  let rect = NSRect(x: s * 0.08, y: s * 0.08, width: s * 0.84, height: s * 0.84)
  let path = NSBezierPath(roundedRect: rect, xRadius: s * 0.2, yRadius: s * 0.2)
  let grad = NSGradient(colors: [
    NSColor(calibratedRed: 0.36, green: 0.36, blue: 0.90, alpha: 1.0),
    NSColor(calibratedRed: 0.05, green: 0.56, blue: 0.98, alpha: 1.0),
    NSColor(calibratedRed: 0.12, green: 0.80, blue: 0.72, alpha: 1.0)
  ])!
  grad.draw(in: path, angle: -45)

  NSColor.white.withAlphaComponent(0.32).setStroke()
  path.lineWidth = max(1, s * 0.015)
  path.stroke()

  let pulse = NSBezierPath()
  pulse.move(to: NSPoint(x: s * 0.22, y: s * 0.50))
  pulse.line(to: NSPoint(x: s * 0.36, y: s * 0.50))
  pulse.line(to: NSPoint(x: s * 0.44, y: s * 0.70))
  pulse.line(to: NSPoint(x: s * 0.54, y: s * 0.30))
  pulse.line(to: NSPoint(x: s * 0.62, y: s * 0.50))
  pulse.line(to: NSPoint(x: s * 0.78, y: s * 0.50))
  NSColor.white.setStroke()
  pulse.lineWidth = max(1.5, s * 0.055)
  pulse.lineCapStyle = .round
  pulse.lineJoinStyle = .round
  pulse.stroke()

  NSGraphicsContext.restoreGraphicsState()
  if let png = rep.representation(using: .png, properties: [:]) {
    try? png.write(to: URL(fileURLWithPath: "\(outDir)/\(name)"))
  }
}
SWIFT

iconutil -c icns "${ICONSET_DIR}" -o "${RES_DIR}/AppIcon.icns"
rm -rf "${ICONSET_DIR}"

# 4. Write Info.plist
cat > "${CONTENTS}/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key>
  <string>zh_CN</string>
  <key>CFBundleExecutable</key>
  <string>${APP_NAME}</string>
  <key>CFBundleIconFile</key>
  <string>AppIcon</string>
  <key>CFBundleIdentifier</key>
  <string>com.aicockpit.hud</string>
  <key>CFBundleInfoDictionaryVersion</key>
  <string>6.0</string>
  <key>CFBundleName</key>
  <string>${APP_NAME}</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>${VERSION}</string>
  <key>CFBundleVersion</key>
  <string>1</string>
  <key>LSMinimumSystemVersion</key>
  <string>13.0</string>
  <key>NSHighResolutionCapable</key>
  <true/>
</dict>
</plist>
EOF

# Ad-hoc sign
codesign --force --deep --sign - "${APP_BUNDLE}" >/dev/null 2>&1 || true

# 5. Package standard macOS .dmg with Applications symlink
STAGING="/tmp/AICockpit-DMG-Staging"
rm -rf "${STAGING}" "${DMG_PATH}"
mkdir -p "${STAGING}"
cp -R "${APP_BUNDLE}" "${STAGING}/"
ln -s /Applications "${STAGING}/Applications"

cat > "${STAGING}/安装说明.txt" <<'TXT'
AI Cockpit — 副屏 AI 驾驶舱（纯原生 macOS 零依赖版）

安装方法：
1. 将「AI Cockpit.app」拖入「Applications（应用程序）」文件夹。
2. 首次打开若 macOS 提示“无法验证开发者”，请在终端运行一行命令解除隔离属性后即可正常双击打开：
   xattr -cr "/Applications/AI Cockpit.app"

特性：
- 零 Node.js 依赖、不占用任何本地端口
- 自动识别外接副屏并真全屏贴合
- 自动采集 Antigravity / Codex / Claude Code / Grok Build 本地实时状态与 Token 消耗
- 支持 HUD 驾驶舱 / 像素工位双皮肤，浅色 / 深色 / AI 赛博三主题，内置开机自启设置
TXT

hdiutil create -volname "AI Cockpit" -srcfolder "${STAGING}" -ov -format UDZO "${DMG_PATH}" >/dev/null
rm -rf "${STAGING}"

echo "==> App installed: ${APP_BUNDLE}"
du -sh "${APP_BUNDLE}"
echo "==> DMG created: ${DMG_PATH}"
ls -lh "${DMG_PATH}"
