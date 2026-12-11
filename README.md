# AI Cockpit

专为 **8:3 横屏副屏（1920×720 / 1280×480）** 打造的极简轻量级 **AI 多引擎实时状态指挥台**。

* **零侵入采集**：直接读取本机 AI 工具落盘日志，无需 `tmux`、无需填 API Key、不改动日常工作流。
* **支持五大 AI 引擎**：**Antigravity** · **Codex** · **Claude Code** · **Grok Build** · **DeepSeek Harness**。
* **双皮肤 + 三主题**：**HUD 驾驶舱** / **像素工位**一键切换；**浅色液态玻璃** / **深色极光玻璃** / **⚡ AI 赛博** 三种视觉风格。
* **极致轻量零依赖**：
  * **macOS**：纯 Swift + `WKWebView` + 原生硬件毛玻璃（Universal Binary `arm64 + x86_64`，macOS 13.0+，仅 **~1.7 MB**，零 Node 依赖、零端口占用）。
  * **Windows**：纯 Go 交叉编译单文件 `PE32+ GUI`（仅 **~6.5 MB**，零运行库依赖，自动识别外接副屏无边框全屏启动）。
* **内置自动检查更新**：自动对接 GitHub Releases，发现新版本弹窗提示并一键下载。

## 快速安装

前往 [Releases 最新版本](https://github.com/Luca-su02/ai-cockpit/releases/latest) 直接按系统二选一下载：

| 平台 | 下载文件 | 安装方式 |
| :--- | :--- | :--- |
| **macOS**（M1~M4 & Intel，macOS 13+） | `AI-Cockpit-macOS-v*.dmg` | 双击打开，拖进「应用程序」；如首次拦截运行 `xattr -cr "/Applications/AI Cockpit.app"` |
| **Windows**（Win10 / Win11 64位） | `AI-Cockpit-Windows-v*.zip` | 解压后直接双击 `AI-Cockpit.exe` 即可 |

## 本地自行编译

```bash
# 编译 macOS 全架构 .app 与 .dmg
./build-app.sh

# 在 macOS 上交叉编译 Windows 64 位单文件 .exe 与 .zip
./build-win.sh
```
