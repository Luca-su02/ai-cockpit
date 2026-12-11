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
        DispatchQueue.main.async {
            self.webView.evaluateJavaScript("window.onNativeSettings && window.onNativeSettings({autoStart:\(auto),coverMenuBar:\(cover)});", completionHandler: nil)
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
