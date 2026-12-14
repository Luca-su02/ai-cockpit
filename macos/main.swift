import Cocoa
import WebKit

class CockpitAppDelegate: NSObject, NSApplicationDelegate, WKScriptMessageHandler, WKNavigationDelegate {
    var window: NSWindow!
    var webView: WKWebView!
    var statusItem: NSStatusItem!
    var coverMenuBar = UserDefaults.standard.object(forKey: "coverMenuBar") as? Bool ?? true
    let collector = TelemetryCollector()
    let workerQueue = DispatchQueue(label: "com.aicockpit.telemetry", qos: .utility)
    var timer: DispatchSourceTimer?
    var pageLoaded = false
    var isCollecting = false

    private var launchAgentPath: String {
        (NSHomeDirectory() as NSString).appendingPathComponent("Library/LaunchAgents/com.aicockpit.hud.plist")
    }
    private var claudeSettingsPath: String {
        (NSHomeDirectory() as NSString).appendingPathComponent(".claude/settings.json")
    }
    private var cockpitDirPath: String {
        (NSHomeDirectory() as NSString).appendingPathComponent(".ai-cockpit")
    }
    private var claudeHookScriptPath: String {
        (cockpitDirPath as NSString).appendingPathComponent("claude-hook.py")
    }
    private var claudeHookStatePath: String {
        (cockpitDirPath as NSString).appendingPathComponent("claude-hooks.json")
    }
    private let claudeHookTag = ".ai-cockpit/claude-hook.py"

    func isClaudeHookEnabled() -> Bool {
        guard let str = try? String(contentsOfFile: claudeSettingsPath, encoding: .utf8) else { return false }
        return str.contains(claudeHookTag)
    }

    func setClaudeHook(_ enabled: Bool) -> Bool {
        let fm = FileManager.default
        var root: [String: Any] = [:]
        if let data = try? Data(contentsOf: URL(fileURLWithPath: claudeSettingsPath)),
           let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            root = obj
        }
        var hooks = (root["hooks"] as? [String: Any]) ?? [:]
        let events = ["PermissionRequest", "Stop", "PostToolUse", "UserPromptSubmit"]

        // Always strip previous AI Cockpit entries first (idempotent)
        for ev in events {
            if var list = hooks[ev] as? [[String: Any]] {
                list.removeAll { item in
                    guard let arr = item["hooks"] as? [[String: Any]] else { return false }
                    return arr.contains { ($0["command"] as? String ?? "").contains(claudeHookTag) }
                }
                if list.isEmpty { hooks.removeValue(forKey: ev) }
                else { hooks[ev] = list }
            }
        }

        if enabled {
            try? fm.createDirectory(atPath: cockpitDirPath, withIntermediateDirectories: true)
            let pyScript = """
            #!/usr/bin/env python3
            import json, os, sys, time
            try:
                raw = sys.stdin.read()
                data = json.loads(raw) if raw.strip() else {}
            except Exception:
                data = {}
            sid = data.get("session_id") or ""
            ev_name = data.get("hook_event_name") or (sys.argv[1] if len(sys.argv) > 1 else "")
            if not sid:
                sys.exit(0)
            ev_map = {
                "PermissionRequest": "waiting",
                "Stop": "done",
                "PostToolUse": "working",
                "UserPromptSubmit": "working"
            }
            ev = ev_map.get(ev_name, "working")
            path = os.path.expanduser("~/.ai-cockpit/claude-hooks.json")
            state = {}
            try:
                with open(path, "r", encoding="utf-8") as f:
                    state = json.load(f)
            except Exception:
                state = {}
            now_ms = int(time.time() * 1000)
            state[sid] = {"event": ev, "tool": data.get("tool_name") or "", "ts": now_ms}
            if len(state) > 32:
                items = sorted(state.items(), key=lambda kv: kv[1].get("ts", 0), reverse=True)[:24]
                state = dict(items)
            tmp = path + ".tmp"
            with open(tmp, "w", encoding="utf-8") as f:
                json.dump(state, f)
            os.replace(tmp, path)
            """
            try? pyScript.write(toFile: claudeHookScriptPath, atomically: true, encoding: .utf8)
            try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: claudeHookScriptPath)

            for ev in events {
                var list = (hooks[ev] as? [[String: Any]]) ?? []
                let entry: [String: Any] = [
                    "matcher": "",
                    "hooks": [[
                        "type": "command",
                        "command": "/usr/bin/python3 \"\(claudeHookScriptPath)\" \(ev)"
                    ]]
                ]
                list.append(entry)
                hooks[ev] = list
            }
            root["hooks"] = hooks
        } else {
            if hooks.isEmpty { root.removeValue(forKey: "hooks") }
            else { root["hooks"] = hooks }
            try? fm.removeItem(atPath: claudeHookScriptPath)
            try? fm.removeItem(atPath: claudeHookStatePath)
        }

        let claudeDir = (claudeSettingsPath as NSString).deletingLastPathComponent
        try? fm.createDirectory(atPath: claudeDir, withIntermediateDirectories: true)
        if let outData = try? JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys]) {
            try? outData.write(to: URL(fileURLWithPath: claudeSettingsPath), options: .atomic)
        }
        return isClaudeHookEnabled()
    }

    func focusEngine(_ engine: String) {
        let candidates: [String]
        switch engine {
        case "antigravity":
            candidates = ["Antigravity", "Cursor", "Windsurf", "Code", "Visual Studio Code"]
        case "codex":
            candidates = ["Codex", "Terminal", "iTerm2", "Warp", "Ghostty", "WezTerm", "Cursor"]
        case "claude":
            candidates = ["Claude", "Terminal", "iTerm2", "Warp", "Ghostty", "WezTerm", "Cursor"]
        case "grok":
            candidates = ["Grok", "Grok Build", "Terminal", "iTerm2", "Warp", "Cursor"]
        case "deepseek":
            candidates = ["DeepSeek", "Terminal", "iTerm2", "Warp", "Ghostty", "Cursor"]
        default:
            candidates = ["Antigravity", "Terminal", "iTerm2", "Cursor"]
        }
        let running = NSWorkspace.shared.runningApplications
        for name in candidates {
            if let app = running.first(where: {
                let loc = ($0.localizedName ?? "").lowercased()
                return loc == name.lowercased() || loc.contains(name.lowercased())
            }) {
                app.activate(options: [.activateIgnoringOtherApps])
                return
            }
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        setupMenuBar()
        setupWindow()
        loadBundledUI()
        startTelemetryLoop()

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(screensChanged),
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )
    }

    func applicationWillTerminate(_ notification: Notification) {
        timer?.cancel()
    }

    func isAutoStartEnabled() -> Bool {
        FileManager.default.fileExists(atPath: launchAgentPath)
    }

    func setAutoStart(_ enabled: Bool) -> Bool {
        let fm = FileManager.default
        let dir = (launchAgentPath as NSString).deletingLastPathComponent
        if enabled {
            try? fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
            let appPath = Bundle.main.bundlePath
            let plist = """
            <?xml version="1.0" encoding="UTF-8"?>
            <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
            <plist version="1.0">
            <dict>
              <key>Label</key>
              <string>com.aicockpit.hud</string>
              <key>ProgramArguments</key>
              <array>
                <string>/usr/bin/open</string>
                <string>-a</string>
                <string>\(appPath)</string>
              </array>
              <key>RunAtLoad</key>
              <true/>
            </dict>
            </plist>
            """
            try? plist.write(toFile: launchAgentPath, atomically: true, encoding: .utf8)
        } else {
            try? fm.removeItem(atPath: launchAgentPath)
        }
        return isAutoStartEnabled()
    }

    func targetSecondaryScreen() -> NSScreen {
        let screens = NSScreen.screens
        if screens.count > 1 {
            if let ext = screens.first(where: { $0 != NSScreen.screens.first }) {
                return ext
            }
            return screens[1]
        }
        return screens[0]
    }

    func applySecondaryLayout(animate: Bool = false) {
        let screen = targetSecondaryScreen()
        if coverMenuBar {
            let menuBarPlus = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.mainMenuWindow)) + 1)
            window.level = menuBarPlus
            window.setFrame(screen.frame, display: true, animate: animate)
        } else {
            window.level = .normal
            window.setFrame(screen.visibleFrame, display: true, animate: animate)
        }
        window.orderFrontRegardless()
    }

    func setupWindow() {
        let screen = targetSecondaryScreen()
        let initialFrame = coverMenuBar ? screen.frame : screen.visibleFrame

        window = NSWindow(
            contentRect: initialFrame,
            styleMask: [.borderless, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "AI Cockpit"
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary]

        let vibrancy = NSVisualEffectView(frame: NSRect(origin: .zero, size: initialFrame.size))
        vibrancy.autoresizingMask = [.width, .height]
        vibrancy.blendingMode = .behindWindow
        vibrancy.material = .hudWindow
        vibrancy.state = .active

        let config = WKWebViewConfiguration()
        config.userContentController.add(self, name: "cockpit")

        webView = WKWebView(frame: NSRect(origin: .zero, size: initialFrame.size), configuration: config)
        webView.autoresizingMask = [.width, .height]
        webView.navigationDelegate = self
        webView.setValue(false, forKey: "drawsBackground")

        vibrancy.addSubview(webView)
        window.contentView = vibrancy
        applySecondaryLayout(animate: false)
    }

    func loadBundledUI() {
        guard let resURL = Bundle.main.resourceURL else { return }
        let publicDir = resURL.appendingPathComponent("public", isDirectory: true)
        let indexURL = publicDir.appendingPathComponent("index.html")
        webView.loadFileURL(indexURL, allowingReadAccessTo: publicDir)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        pageLoaded = true
        pushSnapshotNow()
        pushSettings()
    }

    func startTelemetryLoop() {
        let t = DispatchSource.makeTimerSource(queue: workerQueue)
        t.schedule(deadline: .now() + 0.3, repeating: 1.5, leeway: .milliseconds(200))
        t.setEventHandler { [weak self] in
            self?.pushSnapshotNow()
        }
        t.resume()
        timer = t
    }

    func pushSnapshotNow() {
        workerQueue.async { [weak self] in
            guard let self = self, !self.isCollecting else { return }
            self.isCollecting = true
            defer { self.isCollecting = false }
            let json: String = autoreleasepool {
                self.collector.buildSnapshotJSON()
            }
            DispatchQueue.main.async {
                guard self.pageLoaded else { return }
                self.webView.evaluateJavaScript("window.onNativeSnapshot && window.onNativeSnapshot(\(json));", completionHandler: nil)
            }
        }
    }

    func pushSettings() {
        let auto = isAutoStartEnabled() ? "true" : "false"
        let cover = coverMenuBar ? "true" : "false"
        let hook = isClaudeHookEnabled() ? "true" : "false"
        DispatchQueue.main.async {
            self.webView.evaluateJavaScript("window.onNativeSettings && window.onNativeSettings({autoStart:\(auto),coverMenuBar:\(cover),claudeHook:\(hook)});", completionHandler: nil)
        }
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any], let action = body["action"] as? String else { return }
        DispatchQueue.main.async {
            switch action {
            case "setCoverMenuBar":
                if let val = body["value"] as? Bool {
                    self.coverMenuBar = val
                    UserDefaults.standard.set(val, forKey: "coverMenuBar")
                    self.applySecondaryLayout(animate: true)
                }
            case "setAutoStart":
                if let val = body["value"] as? Bool {
                    _ = self.setAutoStart(val)
                    self.pushSettings()
                }
            case "setClaudeHook":
                if let val = body["value"] as? Bool {
                    _ = self.setClaudeHook(val)
                    self.pushSettings()
                }
            case "focusEngine":
                if let eng = body["value"] as? String {
                    self.focusEngine(eng)
                }
            case "getSettings":
                self.pushSettings()
            case "snapSecondary":
                self.applySecondaryLayout(animate: true)
            case "moveToMain":
                self.moveToMain()
            case "openURL":
                if let urlStr = body["value"] as? String, let u = URL(string: urlStr) {
                    NSWorkspace.shared.open(u)
                }
            case "quit":
                self.quitApp()
            default:
                break
            }
        }
    }

    func setupMenuBar() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            if let img = NSImage(systemSymbolName: "waveform.path.ecg", accessibilityDescription: "AI Cockpit") {
                img.isTemplate = true
                button.image = img
            } else {
                button.title = "✦ AI"
            }
        }

        let menu = NSMenu()
        menu.addItem(withTitle: "贴合副屏真全屏", action: #selector(snapSecondary), keyEquivalent: "1")
        menu.addItem(withTitle: "移到主屏预览", action: #selector(moveToMain), keyEquivalent: "2")
        menu.addItem(NSMenuItem.separator())
        let coverItem = NSMenuItem(title: "覆盖副屏顶部菜单栏", action: #selector(toggleCoverMenuBar(_:)), keyEquivalent: "f")
        coverItem.state = coverMenuBar ? .on : .off
        menu.addItem(coverItem)
        menu.addItem(withTitle: "刷新界面", action: #selector(reloadUI), keyEquivalent: "r")
        menu.addItem(NSMenuItem.separator())
        menu.addItem(withTitle: "退出 AI Cockpit", action: #selector(quitApp), keyEquivalent: "q")
        statusItem.menu = menu
    }

    @objc func screensChanged() { applySecondaryLayout(animate: false) }
    @objc func snapSecondary() { applySecondaryLayout(animate: true) }

    @objc func moveToMain() {
        guard let main = NSScreen.screens.first else { return }
        window.level = .normal
        let w: CGFloat = min(1280, main.visibleFrame.width - 40)
        let h: CGFloat = 480
        let x = main.visibleFrame.midX - w / 2
        let y = main.visibleFrame.midY - h / 2
        window.setFrame(NSRect(x: x, y: y, width: w, height: h), display: true, animate: true)
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc func toggleCoverMenuBar(_ sender: NSMenuItem) {
        coverMenuBar.toggle()
        UserDefaults.standard.set(coverMenuBar, forKey: "coverMenuBar")
        sender.state = coverMenuBar ? .on : .off
        applySecondaryLayout(animate: true)
        pushSettings()
    }

    @objc func reloadUI() { loadBundledUI() }
    @objc func quitApp() { NSApp.terminate(nil) }
}

let app = NSApplication.shared
let delegate = CockpitAppDelegate()
app.delegate = delegate
app.run()
