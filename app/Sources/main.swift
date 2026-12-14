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
    private var guide: OnboardingWindowController?
    private var showObserver: NSObjectProtocol?
    /// 后台读选区与触发编排器（含 SelectionReadGate 超时看门狗，防 reading 状态卡死）。
    private lazy var textTriggerCoordinator: TextTriggerCoordinator = makeTextTriggerCoordinator()
    /// 正在后台跑 screencapture 期间阻止重入。
    private var capturingScreenshot = false
    /// nil = 还没查过；false = 确认被挤出屏幕。
    private var statusItemOffScreen: Bool?
    private let launchShowsGuide: Bool

    private let hotKeyIDs = (text: UInt32(1), shot: UInt32(2))

    init(launchShowsGuide: Bool) {
        self.launchShowsGuide = launchShowsGuide
        super.init()
    }

    // MARK: 启动

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        AppMainMenu.install()
        Screenshot.sweepStale()
        setupStatusItem()
        if !HotKeyCenter.shared.installEventHandler() {
            NSLog("A2Orca startup: InstallEventHandler failed (status=%d)", HotKeyCenter.shared.lastHandlerInstallStatus)
        }
        registerHotKeys()
        observeShowRequests()

        if launchShowsGuide {
            showGuide(reason: .requested)
        } else if !Settings.didOnboard {
            showGuide(reason: .firstRun)
        }

        // 菜单栏满了以后 macOS 会把状态项摆到屏幕外。启动 3 秒后查一次，
        // 查不到就把引导窗口叫出来并把红色提示点亮，别让主人自己找图标。
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            self?.checkStatusItemVisibility()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        HotKeyCenter.shared.unregisterAll()
        if let showObserver {
            DistributedNotificationCenter.default().removeObserver(showObserver)
        }
    }

    /// 同一个 Bundle ID 只应有一个实例；`open -a` / 二次启动走这里。
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showGuide(reason: .requested)
        return true
    }

    private func observeShowRequests() {
        showObserver = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name(A2OrcaNotification.show),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.showGuide(reason: .requested)
        }
    }

    private func setupStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = item.button {
            // 菜单栏越满，图标越容易被挤出去：按 16pt 画，别留多余留白。
            button.image = StatusIcon.make(size: 16)
            button.imagePosition = .imageOnly
            button.imageScaling = .scaleProportionallyDown
            button.toolTip = "A2Orca：选中文字或框选截图，一键派活"
        }
        let menu = NSMenu()
        menu.delegate = self
        item.menu = menu
        statusItem = item
    }

    /// 状态项是否确定被挤到屏幕外。查不到状态项窗口时算「不可见」。
    private func statusItemIsOffScreen() -> Bool? {
        guard let window = statusItem?.button?.window else { return false }
        let screens = NSScreen.screens.map { $0.frame }
        return !StatusItemVisibility.isVisible(itemFrame: window.frame, screenFrames: screens)
    }

    private func checkStatusItemVisibility() {
        let offScreen = statusItemIsOffScreen()
        statusItemOffScreen = offScreen
        let frame = statusItem?.button?.window.map { NSStringFromRect($0.frame) } ?? "nil"
        let screenText = NSScreen.screens.map { NSStringFromRect($0.frame) }.joined(separator: " ")
        NSLog(
            "A2Orca status item frame=%@ offScreen=%@ screens=[%@]",
            frame,
            offScreen == true ? "yes" : "no",
            screenText
        )
        guard offScreen == true else { return }
        // 只自动开窗一次。主人已经知道菜单栏满了，之后每次启动都弹窗就是骚扰；
        // 之后离屏只在引导窗口里显示红色横幅，`--show` / `open -a` 随时能把窗口叫出来。
        guard !Settings.didWarnOffScreen else {
            NSLog("A2Orca status item off screen；已经提醒过，不再自动开窗（用 --show 叫）")
            return
        }
        Settings.didWarnOffScreen = true
        showGuide(reason: .statusItemOffScreen)
    }

    private func showGuide(reason: OnboardingReason) {
        if guide == nil {
            let controller = OnboardingWindowController()
            controller.onTryDispatch = { [weak self] in
                self?.triggerText(source: .manual)
            }
            controller.onOpenSettings = { [weak self] in
                self?.openSettings()
            }
            controller.onQuit = {
                NSApp.terminate(nil)
            }
            controller.isStatusItemOffScreen = { [weak self] in
                guard let self else { return false }
                if let known = self.statusItemOffScreen { return known }
                return self.statusItemIsOffScreen() ?? false
            }
            controller.hotKeyErrorsProvider = { [weak self] in
                self?.hotKeyErrors ?? []
            }
            controller.onRefresh = { [weak self] in
                guard let self, self.statusItemOffScreen == nil else { return }
                self.statusItemOffScreen = self.statusItemIsOffScreen()
            }
            guide = controller
        }
        Settings.didOnboard = true
        guide?.show(reason: reason)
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

        // 两条热键各自解析、各自注册：一条写错不影响另一条；失败的那条把旧注册注销掉，
        // 别留着一个和界面提示不一致的热键。
        let entries: [(id: UInt32, label: String, text: String, action: () -> Void)] = [
            (hotKeyIDs.text, "选中派活", Settings.textHotKey, { [weak self] in self?.triggerText(source: .hotKey) }),
            (hotKeyIDs.shot, "框选截图", Settings.shotHotKey, { [weak self] in self?.triggerShot() }),
        ]
        var summary: [String] = []
        var registeredSpecs: [HotKeySpec] = []
        for entry in entries {
            guard let spec = HotKeySpec.parse(entry.text) else {
                HotKeyCenter.shared.unregister(id: entry.id)
                let msg = "\(entry.label)热键 \(entry.text) 解析不出来"
                NSLog("A2Orca hotkey error: %@", msg)
                hotKeyErrors.append(msg)
                continue
            }
            if registeredSpecs.contains(spec) {
                HotKeyCenter.shared.unregister(id: entry.id)
                let msg = "\(entry.label)热键 \(spec.display) 与另一条热键重复"
                NSLog("A2Orca hotkey error: %@", msg)
                hotKeyErrors.append(msg)
                continue
            }
            let result = HotKeyCenter.shared.registerDetailed(id: entry.id, spec: spec, action: entry.action)
            if result.isRegistered {
                registeredSpecs.append(spec)
                summary.append("\(spec.display) \(entry.label)")
            } else {
                HotKeyCenter.shared.unregister(id: entry.id)
                let msg = "\(entry.label)：\(result.reasonText(display: spec.display))"
                hotKeyErrors.append(msg)
            }
        }
        statusItem?.button?.toolTip = hotKeyErrors.isEmpty
            ? "A2Orca：" + summary.joined(separator: " · ")
            : "A2Orca：热键注册失败（见菜单）"
        if !hotKeyErrors.isEmpty {
            SystemNotifier.post(
                title: "A2Orca 热键注册失败",
                message: hotKeyErrors.joined(separator: "；")
            )
        }
        guide?.refresh()
    }

    @objc private func menuTriggerText() { triggerText(source: .manual) }
    @objc private func menuTriggerShot() { triggerShot() }

    /// 一次成功发送后 1.6 秒内不再响应，避免按键重复或连点开出两个面板。
    private func isBlocked() -> Bool {
        if let lastSuccessAt, Date().timeIntervalSince(lastSuccessAt) < 1.6 { return true }
        if composePanel?.isVisible == true { return true }
        if overlay != nil { return true }
        if capturingScreenshot { return true }
        return false
    }

    private func isSelfApplication(_ app: NSRunningApplication?) -> Bool {
        guard let app else { return false }
        let ownBundleID = Bundle.main.bundleIdentifier ?? AppInfo.bundleIdentifier
        return app.processIdentifier == ProcessInfo.processInfo.processIdentifier
            || app.bundleIdentifier == ownBundleID
            || app.bundleIdentifier == AppInfo.bundleIdentifier
    }

    /// 只有当来源 App 不是本 App 自己时才用于关闭面板后归还焦点。
    private func externalRestoreApp(_ app: NSRunningApplication?) -> NSRunningApplication? {
        guard let app, !isSelfApplication(app) else { return nil }
        return app
    }

    private var pendingSourceApp: NSRunningApplication?

    private func makeTextTriggerCoordinator() -> TextTriggerCoordinator {
        TextTriggerCoordinator(
            isBlocked: { [weak self] in self?.isBlocked() ?? true },
            isAccessibilityTrusted: { Permissions.accessibilityTrusted },
            promptAccessibility: { Permissions.promptAccessibilityIfNeeded() },
            hotKeyDisplay: { HotKeySpec.parse(Settings.textHotKey)?.display ?? Settings.textHotKey },
            readSelection: { _, pid, cancellation in
                SelectionReader.selectedTextViaAccessibility(frontmostPID: pid, cancellation: cancellation)
                    ?? SelectionReader.selectedTextViaCopy(cancellation: cancellation)
            },
            openPanel: { [weak self] text, notice, shouldRestoreFocus in
                guard let self else { return }
                let sourceApp = self.pendingSourceApp
                self.pendingSourceApp = nil
                self.presentPanel(
                    sourceApp: sourceApp,
                    text: text,
                    screenshot: nil,
                    notice: notice,
                    restoreApp: shouldRestoreFocus ? self.externalRestoreApp(sourceApp) : nil,
                    allowBlockingAlerts: false
                )
            },
            notify: { [weak self] title, message in
                self?.pendingSourceApp = nil
                SystemNotifier.post(title: title, message: message)
            }
        )
    }

    private func triggerText(source: TextTriggerSource) {
        guard !isBlocked(), !textTriggerCoordinator.isReading else { return }
        let sourceApp = NSWorkspace.shared.frontmostApplication
        pendingSourceApp = sourceApp
        textTriggerCoordinator.trigger(
            source: source,
            isFrontmostSelf: isSelfApplication(sourceApp),
            sourcePID: sourceApp?.processIdentifier
        )
    }

    private func triggerShot() {
        guard !isBlocked(), !textTriggerCoordinator.isReading else { return }
        let sourceApp = NSWorkspace.shared.frontmostApplication

        let granted = Permissions.requestScreenCaptureIfNeeded() && Permissions.screenCaptureGranted
        guard granted else {
            SystemNotifier.post(
                title: "A2Orca 需要屏幕录制权限",
                message: "请到「系统设置 → 隐私与安全性 → 屏幕录制」勾选 A2Orca，并退出重开 A2Orca 后生效。"
            )
            return
        }

        // 截图模式下选中文字可有可无；放到后台短超时异步读取，避免前台 App 卡顿时拖慢遮罩弹出。
        let shotSelectionBox = LockedSelectionBox()
        let shotSelectionCancel = ReadCancellationToken()
        let sourcePID = sourceApp?.processIdentifier
        DispatchQueue.global(qos: .userInitiated).async {
            let text = SelectionReader.selectedTextViaAccessibility(
                frontmostPID: sourcePID,
                cancellation: shotSelectionCancel,
                axTimeout: 0.2
            ) ?? ""
            shotSelectionBox.set(text)
        }

        let controller = SelectionOverlayController()
        overlay = controller
        controller.begin { [weak self] rect in
            guard let self else { return }
            self.overlay = nil
            guard let rect else {
                // Esc 或选区太小：取消后台 AX 读取并把焦点还给来源 App。
                shotSelectionCancel.cancel()
                self.restoreFocus(self.externalRestoreApp(sourceApp))
                return
            }
            // 遮罩刚关掉；screencapture 也是外部进程，两样都别占主线程。
            // （遮罩移出合成的 60ms 等待在 SelectionOverlayController.finish 里。）
            self.capturingScreenshot = true
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                let url = Screenshot.capture(appKitRect: rect)
                let selectionText = shotSelectionBox.get()
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.capturingScreenshot = false
                    self.presentPanel(
                        sourceApp: sourceApp,
                        text: selectionText,
                        screenshot: url,
                        notice: url == nil ? "截图失败：screencapture 没有出图。可以手输内容再发。" : nil,
                        restoreApp: self.externalRestoreApp(sourceApp),
                        allowBlockingAlerts: false
                    )
                }
            }
        }
    }

    // MARK: 面板

    private func presentPanel(
        sourceApp: NSRunningApplication?,
        text: String,
        screenshot: URL?,
        notice: String?,
        restoreApp: NSRunningApplication?,
        allowBlockingAlerts: Bool = false
    ) {
        if let existing = composePanel {
            existing.close()
            composePanel = nil
        }

        let bots = BotCatalog.load()
        guard !bots.isEmpty else {
            Screenshot.remove(screenshot)
            let detail = "检查 \(BotCatalog.botsDirectory().path) 下各目录的 bot.json 有没有 name 字段。"
            if allowBlockingAlerts {
                let alert = NSAlert()
                alert.messageText = "没找到任何 Orca bot"
                alert.informativeText = detail
                NSApp.activate(ignoringOtherApps: true)
                alert.runModal()
            } else {
                SystemNotifier.post(title: "没找到任何 Orca bot", message: detail)
            }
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
        guard let app, !isSelfApplication(app) else { return "" }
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
        // 发送中点取消：桥可能正在读这张截图，别现在删（任务里标了 1 天后清扫）。
        let inFlight = controller.isSending
        controller.close()
        if composePanel === controller { composePanel = nil }
        if !inFlight { Screenshot.remove(controller.screenshotURL) }
        restoreFocus(controller.restoreApp)
    }

    private func restoreFocus(_ app: NSRunningApplication?) {
        guard let app else { return }
        app.activate(options: [.activateIgnoringOtherApps])
    }

    // MARK: 窗口

    @objc func openSettings() {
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

/// 截图模式下后台异步读取可选 AX 选中文字的线程安全容器。
private final class LockedSelectionBox {
    private let lock = NSLock()
    private var value = ""

    func set(_ text: String) {
        lock.lock()
        value = text
        lock.unlock()
    }

    func get() -> String {
        lock.lock()
        defer { lock.unlock() }
        return value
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

// --show：已经在跑就把窗口叫出来（跨进程通知），不然就带着窗口启动。
// 这样 `A2Orca --show` 和 `open -a A2Orca` 都能把界面找回来，不依赖菜单栏图标。
let showRequested = arguments.contains("--show")
if showRequested {
    // 用运行时的 bundle id：测试用的临时包（改了 bundle id）也能自己找到自己。
    let ownBundleID = Bundle.main.bundleIdentifier ?? AppInfo.bundleIdentifier
    let others = NSRunningApplication
        .runningApplications(withBundleIdentifier: ownBundleID)
        .filter { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier }
    if let running = others.first {
        DistributedNotificationCenter.default().postNotificationName(
            Notification.Name(A2OrcaNotification.show),
            object: nil,
            userInfo: nil,
            deliverImmediately: true
        )
        print("已通知运行中的 A2Orca（pid \(running.processIdentifier)）把窗口叫出来")
        exit(0)
    }
}

let application = NSApplication.shared
let delegate = AppDelegate(launchShowsGuide: showRequested)
application.delegate = delegate
application.run()
