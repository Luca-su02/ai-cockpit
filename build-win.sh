#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")" && pwd)"
WIN_DIR="${ROOT_DIR}/windows"
DIST_DIR="${ROOT_DIR}/dist"
VERSION="1.0.4"
EXE_NAME="AI-Cockpit-Windows-v${VERSION}.exe"
EXE_PATH="${DIST_DIR}/${EXE_NAME}"
ZIP_PATH="${DIST_DIR}/AI-Cockpit-Windows-v${VERSION}.zip"

mkdir -p "${WIN_DIR}/public" "${DIST_DIR}"
cp "${ROOT_DIR}/public/index.html" "${WIN_DIR}/public/index.html"

echo "==> Cross-compiling Windows x64 single-file EXE ..."
(
  cd "${WIN_DIR}"
  CGO_ENABLED=0 GOOS=windows GOARCH=amd64 \
    go build -trimpath -ldflags="-H=windowsgui -s -w" -o "${EXE_PATH}" .
)

# Package ZIP with instructions
STAGING="/tmp/AICockpit-Win-Staging"
rm -rf "${STAGING}" "${ZIP_PATH}"
mkdir -p "${STAGING}"
cp "${EXE_PATH}" "${STAGING}/AI-Cockpit.exe"
cat > "${STAGING}/使用说明.txt" <<'TXT'
AI Cockpit — Windows 副屏 AI 驾驶舱（单文件零依赖版）

使用方法：
1. 直接双击「AI-Cockpit.exe」即可运行（无需安装 Node.js 或任何运行库）。
2. 软件会自动检测你的外接副屏，并以无边框全屏模式在副屏打开。
   - 如需切换全屏：按 F11。
   - 如需开机自启：点右上角「⚙️ 设置」打开「开机自动启动」开关即可。
   - 如需完全退出后台：点右上角「⚙️ 设置」→ 底部的「退出」按钮。

支持引擎（自动读取本地日志，零侵入）：
- Antigravity / Codex / Claude Code / Grok Build
TXT

(cd "${STAGING}" && zip -rq "${ZIP_PATH}" .)
rm -rf "${STAGING}"

echo "==> Built successfully:"
ls -lh "${EXE_PATH}" "${ZIP_PATH}"
file "${EXE_PATH}"
