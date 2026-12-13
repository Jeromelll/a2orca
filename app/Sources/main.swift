import AppKit

// A2Orca —— 菜单栏版的「选中即派活 / 框选截图」。
// v1（Chrome 扩展 + bridge/ + Automator 服务）保持不动；这个 App 只是它的另一个入口。

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, ComposePanelDelegate {
    private var statusItem: NSStatusItem?
    private var settingsController: SettingsWindowController?
    private var permissionsController: PermissionsWindowController?
    private var composePanel: ComposePanelController?
    private var overlay: SelectionOverlayController?
    private var lastSuccessAt: Date?
    private var hotKeyErrors: [String] = []

    private let hotKeyIDs = (text: UInt32(1), shot: UInt32(2))

    // MARK: 启动

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        Screenshot.sweepStale()
        setupStatusItem()
        _ = HotKeyCenter.shared.installEventHandler()
        registerHotKeys()
    }

    func applicationWillTerminate(_ notification: Notification) {
        HotKeyCenter.shared.unregisterAll()
    }

    private func setupStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = item.button {
            button.image = StatusIcon.make()
            button.imagePosition = .imageOnly
            button.toolTip = "A2Orca：选中文字或框选截图，一键派活"
        }
        let menu = NSMenu()
        menu.delegate = self
        item.menu = menu
        statusItem = item
    }

    func menuWillOpen(_ menu: NSMenu) {
        menu.removeAllItems()

        let textItem = NSMenuItem(
            title: "选中文字派活    \(Settings.textHotKey)",
            action: #selector(menuTriggerText),
            keyEquivalent: ""
        )
        textItem.target = self
        menu.addItem(textItem)

        let shotItem = NSMenuItem(
            title: "框选截图派活    \(Settings.shotHotKey)",
            action: #selector(menuTriggerShot),
            keyEquivalent: ""
        )
        shotItem.target = self
        menu.addItem(shotItem)

        if !hotKeyErrors.isEmpty {
            menu.addItem(.separator())
            for error in hotKeyErrors {
                let item = NSMenuItem(title: "热键注册失败：\(error)", action: nil, keyEquivalent: "")
                item.isEnabled = false
                menu.addItem(item)
            }
        }

        menu.addItem(.separator())
        let settingsItem = NSMenuItem(title: "设置…", action: #selector(openSettings), keyEquivalent: ",")
        settingsItem.target = self
        menu.addItem(settingsItem)
        let permissionsItem = NSMenuItem(title: "权限…", action: #selector(openPermissions), keyEquivalent: "")
        permissionsItem.target = self
        menu.addItem(permissionsItem)

        menu.addItem(.separator())
        let quitItem = NSMenuItem(title: "退出 A2Orca", action: #selector(quit), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)
    }

    // MARK: 热键

    private func registerHotKeys() {
        hotKeyErrors = []

        let textString = Settings.textHotKey
        let shotString = Settings.shotHotKey

        guard let textSpec = HotKeySpec.parse(textString) else {
            hotKeyErrors.append("\(textString) 解析不出来")
            return
        }
        guard let shotSpec = HotKeySpec.parse(shotString) else {
            hotKeyErrors.append("\(shotString) 解析不出来")
            return
        }
        if !HotKeyCenter.shared.register(id: hotKeyIDs.text, spec: textSpec, action: { [weak self] in
            self?.triggerText()
        }) {
            hotKeyErrors.append("\(textSpec.display) 被别的程序占用")
        }
        if !HotKeyCenter.shared.register(id: hotKeyIDs.shot, spec: shotSpec, action: { [weak self] in
            self?.triggerShot()
        }) {
            hotKeyErrors.append("\(shotSpec.display) 被别的程序占用")
        }
        statusItem?.button?.toolTip = hotKeyErrors.isEmpty
            ? "A2Orca：\(textSpec.display) 选中派活 · \(shotSpec.display) 框选截图"
            : "A2Orca：热键注册失败（见菜单）"
    }

    @objc private func menuTriggerText() { triggerText() }
    @objc private func menuTriggerShot() { triggerShot() }

    /// 一次成功发送后 1.6 秒内不再响应，避免按键重复或连点开出两个面板。
    private func isBlocked() -> Bool {
        if let lastSuccessAt, Date().timeIntervalSince(lastSuccessAt) < 1.6 { return true }
        if composePanel?.isVisible == true { return true }
        if overlay != nil { return true }
        return false
    }

    private func triggerText() {
        guard !isBlocked() else { return }
        let sourceApp = NSWorkspace.shared.frontmostApplication
        Permissions.promptAccessibilityIfNeeded()

        var notice: String?
        var text = SelectionReader.selectedTextViaAccessibility() ?? ""
        if text.isEmpty {
            if Permissions.accessibilityTrusted {
                text = SelectionReader.selectedTextViaCopy() ?? ""
            } else {
                notice = "还没有辅助功能权限：已弹出系统授权提示。授权后重按热键；这一版也可以直接手输。"
            }
        }
        if text.isEmpty, notice == nil {
            notice = "没读到选中文字（这个 App 可能不暴露选区）。直接手输要发的内容就行。"
        }
        presentPanel(sourceApp: sourceApp, text: text, screenshot: nil, notice: notice, restoreApp: nil)
    }

    private func triggerShot() {
        guard !isBlocked() else { return }
        let sourceApp = NSWorkspace.shared.frontmostApplication

        let granted = Permissions.requestScreenCaptureIfNeeded() && Permissions.screenCaptureGranted
        guard granted else {
            presentPanel(
                sourceApp: sourceApp,
                text: "",
                screenshot: nil,
                notice: "还没有屏幕录制权限：已弹出系统授权提示。授权后（macOS 要求退出并重开 A2Orca）再按一次热键；现在也可以手输内容。",
                restoreApp: nil
            )
            return
        }

        // 截图模式下选中文字可有可无；只用无障碍读，不模拟 ⌘C，免得动剪贴板。
        let selectionText = SelectionReader.selectedTextViaAccessibility() ?? ""
        let controller = SelectionOverlayController()
        overlay = controller
        controller.begin { [weak self] rect in
            guard let self else { return }
            self.overlay = nil
            guard let rect else {
                // Esc 或选区太小：静默取消，把焦点还给来源 App。
                self.restoreFocus(sourceApp)
                return
            }
            let url = Screenshot.capture(appKitRect: rect)
            self.presentPanel(
                sourceApp: sourceApp,
                text: selectionText,
                screenshot: url,
                notice: url == nil ? "截图失败：screencapture 没有出图。可以手输内容再发。" : nil,
                restoreApp: sourceApp
            )
        }
    }

    // MARK: 面板

    private func presentPanel(
        sourceApp: NSRunningApplication?,
        text: String,
        screenshot: URL?,
        notice: String?,
        restoreApp: NSRunningApplication?
    ) {
        if let existing = composePanel {
            existing.close()
            composePanel = nil
        }

        let bots = BotCatalog.load()
        guard !bots.isEmpty else {
            Screenshot.remove(screenshot)
            let alert = NSAlert()
            alert.messageText = "没找到任何 Orca bot"
            alert.informativeText = "检查 \(BotCatalog.botsDirectory().path) 下各目录的 bot.json 有没有 name 字段。"
            NSApp.activate(ignoringOtherApps: true)
            alert.runModal()
            return
        }

        let initial = Settings.initialBot(bots: bots, configured: BotCatalog.configuredTargetBot())
        let name = sourceAppName(sourceApp)
        let context = ComposeContext(
            sourceAppName: name,
            sourceAppIcon: sourceApp?.icon,
            text: text,
            screenshot: screenshot,
            bots: bots,
            initialBot: initial,
            notice: notice,
            restoreApp: restoreApp
        )
        let controller = ComposePanelController(context: context)
        controller.delegate = self
        composePanel = controller
        controller.show(near: NSEvent.mouseLocation)
    }

    /// 从菜单栏点进来的场景，前台 App 是我们自己；这时不要把它当来源。
    private func sourceAppName(_ app: NSRunningApplication?) -> String {
        guard let app else { return "" }
        if app.bundleIdentifier == AppInfo.bundleIdentifier || app.processIdentifier == ProcessInfo.processInfo.processIdentifier {
            return ""
        }
        return app.localizedName ?? ""
    }

    func composePanelDidSend(_ controller: ComposePanelController, bot: String) {
        lastSuccessAt = Date()
        controller.close()
        if composePanel === controller { composePanel = nil }
        // 成功不弹通知；截图的临时文件留给 outbox 重发用，启动时按一天清理。
        restoreFocus(controller.restoreApp)
    }

    func composePanelDidCancel(_ controller: ComposePanelController) {
        controller.close()
        if composePanel === controller { composePanel = nil }
        // 取消掉的截图没有用途，直接删。
        Screenshot.remove(controller.screenshotURL)
        restoreFocus(controller.restoreApp)
    }

    private func restoreFocus(_ app: NSRunningApplication?) {
        guard let app else { return }
        app.activate(options: [.activateIgnoringOtherApps])
    }

    // MARK: 窗口

    @objc private func openSettings() {
        let bots = BotCatalog.load()
        if settingsController == nil {
            settingsController = SettingsWindowController(bots: bots) { [weak self] in
                self?.registerHotKeys()
            }
        } else {
            settingsController?.update(bots: bots)
        }
        settingsController?.show()
    }

    @objc private func openPermissions() {
        if permissionsController == nil {
            permissionsController = PermissionsWindowController()
        }
        permissionsController?.show()
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }
}

/// 菜单栏图标：一个圆角框 + 一支斜箭头，模板图随深浅色自动反色。
enum StatusIcon {
    static func make() -> NSImage {
        let size = NSSize(width: 18, height: 18)
        let image = NSImage(size: size, flipped: false) { _ in
            NSColor.black.setStroke()
            let frame = NSBezierPath(
                roundedRect: NSRect(x: 2, y: 5.5, width: 14, height: 10.5),
                xRadius: 3,
                yRadius: 3
            )
            frame.lineWidth = 1.4
            frame.stroke()

            let arrow = NSBezierPath()
            arrow.move(to: NSPoint(x: 6.2, y: 12.2))
            arrow.line(to: NSPoint(x: 12.4, y: 7.0))
            arrow.lineWidth = 1.4
            arrow.stroke()

            let head = NSBezierPath()
            head.move(to: NSPoint(x: 9.2, y: 7.0))
            head.line(to: NSPoint(x: 12.4, y: 7.0))
            head.line(to: NSPoint(x: 12.4, y: 10.0))
            head.lineWidth = 1.4
            head.stroke()
            return true
        }
        image.isTemplate = true
        return image
    }
}

// MARK: 入口

let arguments = CommandLine.arguments

if arguments.contains("--self-check") {
    let ok = SelfCheck.run()
    exit(ok ? 0 : 1)
}

if arguments.contains("--version") {
    print("A2Orca \(AppInfo.version)")
    exit(0)
}

let application = NSApplication.shared
let delegate = AppDelegate()
application.delegate = delegate
application.run()
