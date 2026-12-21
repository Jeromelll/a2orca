import AppKit

// A2Orca —— 「唤起快捷键一键通吃（默认双击 ⌥，可在 Orca 面板改为双击其他修饰键或组合键）：有选字直接发文字，没选字直接框选截图」，配控制台主窗口与 Dock 常驻图标。
// v1（Chrome 扩展 + bridge/ + Automator 服务）保持不动；这个 App 只是它的另一个入口。

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, ComposePanelDelegate {
    private var statusItem: NSStatusItem?
    private var composePanel: ComposePanelController?
    private var overlay: SelectionOverlayController?
    private var lastSuccessAt: Date?
    private var dashboard: DashboardWindowController?
    private var showObserver: NSObjectProtocol?
    private var prefsSyncObserver: HelperPrefsSyncObserver?
    private var triggerComposeObserver: NSObjectProtocol?
    private var triggerShotObserver: NSObjectProtocol?
    private var recordShortcutObserver: NSObjectProtocol?
    private var workspaceActivationObserver: NSObjectProtocol?
    private var shortcutMonitor: ShortcutTriggerMonitor?
    private var recorder: ShortcutRecorderController?
    private var statusSyncTimer: Timer?
    /// 持续追踪最近激活的非本 App 外部前台应用，供控制台内「试着派活 / 框选截图」关闭后还原焦点。
    private lazy var externalAppTracker: ExternalAppTracker<NSRunningApplication> = ExternalAppTracker(
        isSelf: { [weak self] app in self?.isSelfApplication(app) ?? false },
        isTerminated: { $0.isTerminated }
    )
    /// 后台读选区与唤起快捷键一键通吃编排器（含 SelectionReadGate 超时看门狗，防 reading 状态卡死）。
    private lazy var defaultTriggerCoordinator: TextTriggerCoordinator = makeTriggerCoordinator()
    /// 离屏测试可注入桩协调器；生产始终用 defaultTriggerCoordinator。
    var testTriggerCoordinator: TextTriggerCoordinator?
    private var triggerCoordinator: TextTriggerCoordinator { testTriggerCoordinator ?? defaultTriggerCoordinator }
    /// 正在后台跑 screencapture 期间阻止重入。
    private var capturingScreenshot = false
    private let launchShowsDashboard: Bool
    private let launchInBackground: Bool

    private var pendingSourceApp: NSRunningApplication?
    private var pendingRestoreApp: NSRunningApplication?
    private var pendingMouseLocation: CGPoint?

    init(launchShowsDashboard: Bool, launchInBackground: Bool) {
        self.launchShowsDashboard = launchShowsDashboard
        self.launchInBackground = launchInBackground
        super.init()
    }

    // MARK: 启动与生命周期

    func applicationDidFinishLaunching(_ notification: Notification) {
        applyDockVisibilityPolicy(showInDock: Settings.showInDock)
        AppMainMenu.install()
        Screenshot.sweepStale()
        setupStatusItem()
        // v2.1.0+ 默认双击 ⌥ 一键通吃；3.5.0 起可在 Orca 面板选择双击其他修饰键或组合键。
        HotKeyCenter.shared.unregisterAll()
        startExternalAppTracking()
        startShortcutMonitor()
        observeShowRequests()
        publishHelperStatus()
        startStatusSyncTimer()

        // 启动行为：
        // - `--background`（app/install.sh 或开机 LaunchAgent）：静默后台常驻（Dock 显示运行点，绝不弹主窗口、不抢焦点）；
        // - `--show` 或用户主动直接启动（无 `--background`）：打开并前置「A2Orca 控制台」主窗口。
        if launchShowsDashboard {
            showDashboard(reason: .requested)
        } else if !launchInBackground {
            let reason: OnboardingReason = Settings.didOnboard ? .requested : .firstRun
            showDashboard(reason: reason)
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        statusSyncTimer?.invalidate()
        statusSyncTimer = nil
        shortcutMonitor?.stop()
        shortcutMonitor = nil
        recorder?.close()
        recorder = nil
        HotKeyCenter.shared.unregisterAll()
        if let showObserver {
            DistributedNotificationCenter.default().removeObserver(showObserver)
        }
        prefsSyncObserver?.stop()
        prefsSyncObserver = nil
        if let triggerComposeObserver {
            DistributedNotificationCenter.default().removeObserver(triggerComposeObserver)
        }
        if let triggerShotObserver {
            DistributedNotificationCenter.default().removeObserver(triggerShotObserver)
        }
        if let recordShortcutObserver {
            DistributedNotificationCenter.default().removeObserver(recordShortcutObserver)
        }
        if let workspaceActivationObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(workspaceActivationObserver)
        }
        if !AppProcessGuard.isProhibited {
            HelperStatusStore.removeIfOwned(
                pid: ProcessInfo.processInfo.processIdentifier,
                at: HelperStatusStore.statusURL()
            )
        }
    }

    /// 关闭控制台窗口（点红叉或按 ⌘W）仅隐藏窗口，绝不退出进程，后台继续监听唤起快捷键。
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    /// 点击 Dock 图标 / Spotlight / `open -a A2Orca` 走这里：拉起并前置控制台主窗口。
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        refreshShortcutMonitor()
        showDashboard(reason: .requested)
        return true
    }

    /// 每次 App 激活时同步刷新辅助功能授权状态（覆盖运行中被撤销或新授予权限的场景）。
    func applicationDidBecomeActive(_ notification: Notification) {
        refreshShortcutMonitor()
        publishHelperStatus()
    }

    private func publishHelperStatus() {
        guard !AppProcessGuard.isProhibited else { return }
        let active = shortcutMonitor?.activeShortcut ?? Settings.triggerShortcutResolved
        let status = shortcutMonitor?.status
        try? HelperStatusStore.writeLiveSnapshot(
            triggerShortcut: active.storageValue,
            triggerShortcutStatus: status?.rawState ?? TriggerShortcutRegistrationState.inactive.rawValue,
            triggerShortcutMessage: status?.message ?? "唤起快捷键尚未初始化。"
        )
    }

    private func startStatusSyncTimer() {
        guard !AppProcessGuard.isProhibited else { return }
        statusSyncTimer?.invalidate()
        statusSyncTimer = Timer.scheduledTimer(withTimeInterval: 15.0, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.refreshShortcutMonitor()
            self.publishHelperStatus()
        }
    }

    private func applyDockVisibilityPolicy(showInDock: Bool) {
        guard NSApp.activationPolicy() != .prohibited else { return }
        NSApp.setActivationPolicy(showInDock ? .regular : .accessory)
    }

    private func startExternalAppTracking() {
        externalAppTracker.recordActivated(NSWorkspace.shared.frontmostApplication)
        workspaceActivationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            self?.externalAppTracker.recordActivated(app)
        }
    }

    private var activeTriggerSource: TextTriggerSource {
        if let shortcut = shortcutMonitor?.activeShortcut {
            return shortcut.isDoubleModifier ? .doubleTapOption : .hotKey
        }
        return Settings.triggerShortcutResolved.isDoubleModifier ? .doubleTapOption : .hotKey
    }

    private var currentShortcutDisplay: String {
        shortcutMonitor?.activeShortcut.displayText ?? Settings.triggerShortcutDisplay
    }

    private func startShortcutMonitor() {
        let monitor = ShortcutTriggerMonitor(
            isBlocked: { [weak self] in
                guard let self else { return true }
                return self.isBlocked() || self.triggerCoordinator.isReading
            },
            onTrigger: { [weak self] in
                guard let self else { return }
                self.triggerUnified(source: self.activeTriggerSource)
            },
            isAccessibilityTrusted: { Permissions.accessibilityTrusted },
            onStatusChanged: { [weak self] _ in
                guard let self else { return }
                self.updateStatusItemToolTip()
                self.dashboard?.refreshStatusAndPermissions()
                self.dashboard?.refreshSettingsControls()
                self.publishHelperStatus()
            }
        )
        shortcutMonitor = monitor
        let outcome = monitor.start(shortcut: Settings.triggerShortcutResolved)
        if outcome.reverted {
            Settings.triggerShortcut = outcome.active.storageValue
        }
        updateStatusItemToolTip()
        publishHelperStatus()
    }

    private func refreshShortcutMonitor() {
        shortcutMonitor?.refreshPermissionAndReinstallIfNeeded()
        updateStatusItemToolTip()
    }

    /// 把持久化里的唤起快捷键同步到运行中的监听器；切换失败时回退并保留上一个可用快捷键。
    private func syncTriggerShortcutFromSettings() {
        guard let monitor = shortcutMonitor else { return }
        let desired = Settings.triggerShortcutResolved
        guard desired != monitor.activeShortcut || !monitor.status.isActive else { return }
        let outcome = monitor.switchShortcut(to: desired)
        Settings.triggerShortcut = outcome.active.storageValue
        if !outcome.succeeded {
            NSLog("A2Orca trigger shortcut switch failed: %@", outcome.status.message)
        }
    }

    private func updateStatusItemToolTip() {
        let mode = Settings.autoAppShot ? "默认附带窗口截图 + 选中内容强调" : "有选字发文字 / 无选字框选截图"
        statusItem?.button?.toolTip = "A2Orca：\(currentShortcutDisplay)派活（\(mode)）"
    }

    private func presentShortcutRecorder() {
        recorder?.close()
        let controller = ShortcutRecorderController(
            onRecorded: { [weak self] spec in
                self?.applyRecordedShortcut(spec) ?? "A2Orca 内部错误，未能保存快捷键。"
            },
            onCancel: { [weak self] in
                self?.recorder = nil
            }
        )
        recorder = controller
        controller.show()
    }

    private func applyRecordedShortcut(_ spec: HotKeySpec) -> String? {
        guard let monitor = shortcutMonitor else { return "A2Orca 监听器尚未就绪。" }
        let candidate = TriggerShortcut.hotKey(spec)
        let outcome = monitor.switchShortcut(to: candidate)
        Settings.triggerShortcut = outcome.active.storageValue
        updateStatusItemToolTip()
        dashboard?.refreshStatusAndPermissions()
        dashboard?.refreshSettingsControls()
        publishHelperStatus()
        if outcome.succeeded {
            return nil
        }
        return outcome.status.message
    }

    private func observeShowRequests() {
        let center = DistributedNotificationCenter.default()
        showObserver = center.addObserver(
            forName: Notification.Name(A2OrcaNotification.show),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.refreshShortcutMonitor()
            self?.showDashboard(reason: .requested)
        }

        prefsSyncObserver = HelperPrefsSyncObserver(center: center) { [weak self] showInDock in
            guard let self else { return }
            self.applyDockVisibilityPolicy(showInDock: showInDock)
            self.syncTriggerShortcutFromSettings()
            self.updateStatusItemToolTip()
            self.dashboard?.refreshStatusAndPermissions()
            self.dashboard?.refreshSettingsControls()
            self.publishHelperStatus()
        }

        triggerComposeObserver = center.addObserver(
            forName: Notification.Name(A2OrcaNotification.triggerCompose),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.triggerUnified(source: .manual)
        }

        triggerShotObserver = center.addObserver(
            forName: Notification.Name(A2OrcaNotification.triggerShot),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.triggerManualShot()
        }

        recordShortcutObserver = center.addObserver(
            forName: Notification.Name(A2OrcaNotification.recordShortcut),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.presentShortcutRecorder()
        }
    }

    private func setupStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = item.button {
            // 菜单栏越满，图标越容易被挤出去：按 16pt 画，别留多余留白。
            button.image = StatusIcon.make(size: 16)
            button.imagePosition = .imageOnly
            button.imageScaling = .scaleProportionallyDown
            button.toolTip = "A2Orca：\(currentShortcutDisplay)派活（默认附带窗口截图 + 选中内容强调）"
        }
        let menu = NSMenu()
        menu.delegate = self
        item.menu = menu
        statusItem = item
    }

    private func ensureDashboard() -> DashboardWindowController {
        if let dashboard { return dashboard }
        let controller = DashboardWindowController(
            shortcutStatusProvider: { [weak self] in self?.shortcutMonitor?.status }
        )
        controller.onTryDispatch = { [weak self] in
            self?.triggerUnified(source: .manual)
        }
        controller.onTriggerShot = { [weak self] in
            self?.triggerManualShot()
        }
        controller.onQuit = {
            NSApp.terminate(nil)
        }
        controller.onDockVisibilityChanged = { [weak self] showInDock in
            self?.applyDockVisibilityPolicy(showInDock: showInDock)
        }
        controller.onRefresh = { [weak self] in
            self?.refreshShortcutMonitor()
        }
        dashboard = controller
        return controller
    }

    private func showDashboard(reason: OnboardingReason, tab: Int? = nil) {
        let controller = ensureDashboard()
        Settings.didOnboard = true
        controller.show(reason: reason, tab: tab)
    }

    func menuWillOpen(_ menu: NSMenu) {
        refreshShortcutMonitor()
        menu.removeAllItems()

        let shortcut = currentShortcutDisplay
        let hintItem = NSMenuItem(
            title: Settings.autoAppShot
                ? "主操作：\(shortcut)（默认窗口截图 + 选中内容强调）"
                : "主操作：\(shortcut)（有选字发文字 / 无选字框选截图）",
            action: nil,
            keyEquivalent: ""
        )
        hintItem.isEnabled = false
        menu.addItem(hintItem)

        menu.addItem(.separator())

        let dashboardItem = NSMenuItem(
            title: "打开控制台…",
            action: #selector(openDashboard),
            keyEquivalent: ","
        )
        dashboardItem.target = self
        menu.addItem(dashboardItem)

        let historyItem = NSMenuItem(
            title: "历史记录…",
            action: #selector(openHistory),
            keyEquivalent: ""
        )
        historyItem.target = self
        menu.addItem(historyItem)

        menu.addItem(.separator())

        let shotItem = NSMenuItem(
            title: "框选截图",
            action: #selector(menuTriggerShot),
            keyEquivalent: ""
        )
        shotItem.target = self
        menu.addItem(shotItem)

        let tryItem = NSMenuItem(
            title: "试着派活",
            action: #selector(menuTriggerText),
            keyEquivalent: ""
        )
        tryItem.target = self
        menu.addItem(tryItem)

        menu.addItem(.separator())
        let quitItem = NSMenuItem(title: "退出 A2Orca", action: #selector(quit), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)
    }

    // MARK: 触发调度

    @objc private func menuTriggerText() { triggerUnified(source: .manual) }
    @objc private func menuTriggerShot() { triggerManualShot() }
    @objc private func openDashboard() { showDashboard(reason: .requested, tab: 0) }
    @objc private func openHistory() { showDashboard(reason: .requested, tab: 1) }

    /// 一次成功发送后 1.6 秒内不再响应，避免连点或抖动开出两个面板。
    private func isBlocked(allowVisibleComposePanel: Bool = false) -> Bool {
        if let lastSuccessAt, Date().timeIntervalSince(lastSuccessAt) < 1.6 { return true }
        if !allowVisibleComposePanel, composePanel?.isVisible == true { return true }
        if overlay != nil { return true }
        if capturingScreenshot { return true }
        if recorder != nil { return true }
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

    private func makeTriggerCoordinator() -> TextTriggerCoordinator {
        TextTriggerCoordinator(
            isBlocked: { [weak self] in self?.isBlocked() ?? true },
            isAccessibilityTrusted: { Permissions.accessibilityTrusted },
            isScreenCaptureGranted: { Permissions.screenCaptureGranted },
            isAutoAppShotEnabled: { Settings.autoAppShot },
            shortcutDisplayProvider: { [weak self] in self?.currentShortcutDisplay ?? Settings.triggerShortcutDisplay },
            promptAccessibility: { Permissions.promptAccessibilityIfNeeded() },
            readSelection: { _, pid, cancellation in
                SelectionReader.readCurrentSelection(frontmostPID: pid, cancellation: cancellation)
            },
            captureAppShotProgress: { [weak self] pid, cancellation, screenFallbackCancellation, onScreenshot, onTextUpdate, onFinished in
                let mouseLocation = self?.pendingMouseLocation ?? NSEvent.mouseLocation
                AppShotCapturer.captureProgressive(
                    frontmostPID: pid,
                    mouseLocation: mouseLocation,
                    cancellation: cancellation,
                    screenFallbackCancellation: screenFallbackCancellation,
                    onScreenshotReady: onScreenshot,
                    onWindowTextUpdate: onTextUpdate,
                    onFinished: onFinished
                )
            },
            openPanel: { [weak self] text, screenshot, notice, shouldRestoreFocus in
                guard let self else { return }
                let sourceApp = self.pendingSourceApp
                let restoreTarget = self.pendingRestoreApp
                let mouseLocation = self.pendingMouseLocation ?? NSEvent.mouseLocation
                self.pendingSourceApp = nil
                self.pendingRestoreApp = nil
                self.pendingMouseLocation = nil
                let effectiveRestore = restoreTarget ?? (shouldRestoreFocus ? self.externalRestoreApp(sourceApp) : nil)
                // pending 种子也保留 App/bundle/窗口标题元数据（ComposePanel 标记 pending 隐藏降级标签；
                // 发送仍 pending 时用 ax_timeout 降级 sidecar 发出，而不是丢掉全部窗口元数据）。
                self.presentPanel(
                    sourceApp: sourceApp,
                    text: text,
                    screenshot: screenshot?.url,
                    screenshotKind: screenshot?.kind ?? .regionSelection,
                    windowTitle: screenshot?.windowTitle ?? "",
                    appshot: screenshot?.appshotContext,
                    appshotPending: screenshot?.windowTextPending ?? false,
                    notice: notice,
                    restoreApp: effectiveRestore,
                    near: mouseLocation,
                    allowBlockingAlerts: false
                )
            },
            onContextUpdate: { [weak self] text, screenshot, notice in
                guard let self, let controller = self.composePanel, !controller.isCancelled else { return }
                if let text, !text.isEmpty {
                    controller.applyLateSelectionText(text)
                }
                if let screenshot {
                    controller.applyLateAppshot(screenshot)
                }
                if let notice, !notice.isEmpty {
                    controller.showRegionCaptureNotice(notice)
                }
            },
            startScreenshot: { [weak self] notice in
                guard let self else { return }
                let sourceApp = self.pendingSourceApp
                let restoreTarget = self.pendingRestoreApp
                self.pendingSourceApp = nil
                self.pendingRestoreApp = nil
                self.pendingMouseLocation = nil
                if let notice, !notice.isEmpty {
                    SystemNotifier.post(title: "A2Orca", message: notice)
                }
                // 由唤起快捷键无选字自动切入：刚确认无选字，不再重读 AX，零竞态秒开遮罩。
                self.beginScreenshotCapture(
                    sourceApp: sourceApp ?? restoreTarget,
                    restoreApp: restoreTarget ?? self.externalRestoreApp(sourceApp),
                    skipAXSelection: true
                )
            },
            notify: { [weak self] title, message in
                self?.pendingSourceApp = nil
                self?.pendingRestoreApp = nil
                self?.pendingMouseLocation = nil
                SystemNotifier.post(title: title, message: message)
            }
        )
    }

    /// 面板被最小化收起时，从菜单栏「试着派活」、唤起快捷键（双击修饰键/组合键）或 Orca 插件面板再次唤起，
    /// 优先把同一张面板原样恢复（保留草稿/截图/缩放态），而不是另开新面板丢掉旧草稿。
    @discardableResult
    private func restoreMinimizedComposePanelIfNeeded() -> Bool {
        guard let composePanel, composePanel.isMinimized else { return false }
        dashboard?.hideForTransientOverlay()
        guard composePanel.restoreFromMinimize() else {
            // 恢复失败（例如面板已被取消而失效）：清掉过期引用，避免残留一只永远「最小化」的旧面板挡住后续唤起。
            composePanel.close()
            if self.composePanel === composePanel { self.composePanel = nil }
            return false
        }
        return true
    }

    private func triggerUnified(source: TextTriggerSource) {
        // 阻塞检查必须先于恢复最小化面板：框选遮罩期间恢复上屏会把面板截进选区，
        // 且本次唤起应被吞掉而不是打断正在进行的框选。
        guard !isBlocked(), !triggerCoordinator.isReading else { return }
        if restoreMinimizedComposePanelIfNeeded() { return }
        let frontmost = NSWorkspace.shared.frontmostApplication
        let resolvedExternal = externalAppTracker.resolveTargetApp(frontmost: frontmost)
        pendingSourceApp = isSelfApplication(frontmost) ? nil : frontmost
        pendingRestoreApp = resolvedExternal
        pendingMouseLocation = NSEvent.mouseLocation
        triggerCoordinator.trigger(
            source: source,
            isFrontmostSelf: isSelfApplication(frontmost),
            sourcePID: frontmost?.processIdentifier
        )
    }

    private func triggerManualShot() {
        // 最小化收起态下点「框选截图」：不要在截图前把面板恢复上屏，否则真实 screencapture 会把面板截进选区；
        // 面板保持隐藏直到框选完成，选完由同一控制器回收结果与草稿。
        guard !isBlocked(), !triggerCoordinator.isReading else { return }
        let frontmost = NSWorkspace.shared.frontmostApplication
        let frontmostIsSelf = isSelfApplication(frontmost)
        let resolvedExternal = externalAppTracker.resolveTargetApp(frontmost: frontmost)
        let minimizedPanel: ComposePanelController?
        if let panel = composePanel, panel.isMinimized {
            if panel.isCancelled {
                // 过期/已取消的收起面板不参与复用，清掉引用避免残留。
                panel.close()
                composePanel = nil
                minimizedPanel = nil
            } else {
                minimizedPanel = panel
            }
        } else {
            minimizedPanel = nil
        }

        let granted = testManualShotPermissionProvider?()
            ?? testScreenCapturePermissionProvider?()
            ?? (Permissions.requestScreenCaptureIfNeeded() && Permissions.screenCaptureGranted)
        guard granted else {
            SystemNotifier.post(
                title: "A2Orca 需要屏幕录制权限",
                message: "请到「系统设置 → 隐私与安全性 → 屏幕录制」勾选 A2Orca，并退出重开 A2Orca 后生效。"
            )
            return
        }

        if let handler = testManualShotCaptureHandler {
            handler(resolvedExternal, resolvedExternal, frontmostIsSelf || minimizedPanel != nil)
            return
        }
        // 手动从菜单栏/控制台点「框选截图」：前台若是本 App，则使用最近外部前台应用作为来源与焦点归还目标。
        beginScreenshotCapture(
            sourceApp: resolvedExternal,
            restoreApp: resolvedExternal,
            skipAXSelection: frontmostIsSelf || minimizedPanel != nil,
            reuseController: minimizedPanel
        )
    }

    private func startSelectionOverlay(
        _ controller: SelectionOverlayController,
        completion: @escaping (CGRect?) -> Void
    ) {
        if let handler = testOverlayBeginHandler {
            handler(controller, completion)
        } else {
            controller.begin(completion: completion)
        }
    }

    private func beginScreenshotCapture(
        sourceApp: NSRunningApplication?,
        restoreApp: NSRunningApplication?,
        skipAXSelection: Bool,
        reuseController: ComposePanelController? = nil
    ) {
        guard !isBlocked() else { return }
        // 先隐藏可能可见的控制台大窗口，防止后续激活把控制台拽到前景遮挡用户当前应用。
        dashboard?.hideForTransientOverlay()

        let shotSelectionBox = LockedSelectionBox()
        let shotSelectionCancel = ReadCancellationToken()

        if reuseController == nil, !skipAXSelection, let sourcePID = sourceApp?.processIdentifier {
            DispatchQueue.global(qos: .userInitiated).async {
                let text = SelectionReader.selectedTextViaAccessibility(
                    frontmostPID: sourcePID,
                    cancellation: shotSelectionCancel,
                    axTimeout: 0.2
                ) ?? ""
                shotSelectionBox.set(text)
            }
        }

        let controller = SelectionOverlayController()
        overlay = controller
        startSelectionOverlay(controller) { [weak self] rect in
            guard let self else { return }
            self.overlay = nil
            guard let rect else {
                // Esc 或选区太小：取消后台 AX 读取；复用面板时把同一面板原样恢复，否则把焦点还给来源 App。
                shotSelectionCancel.cancel()
                if let reuseController {
                    self.restoreReusedPanelAfterRegionCapture(reuseController, notice: nil)
                } else {
                    self.restoreFocus(restoreApp ?? self.externalRestoreApp(sourceApp))
                }
                return
            }
            // 遮罩刚关掉；screencapture 也是外部进程，两样都别占主线程。
            // （遮罩移出合成的 60ms 等待在 SelectionOverlayController.finish 里。）
            let captureProvider = self.testScreenshotCaptureProvider
            self.capturingScreenshot = true
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                let url: URL?
                if let captureProvider {
                    url = captureProvider(rect)
                } else {
                    url = Screenshot.capture(appKitRect: rect)
                }
                let selectionText = reuseController == nil ? shotSelectionBox.get() : ""
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.capturingScreenshot = false
                    if let reuseController {
                        self.finishReusedPanelRegionCapture(reuseController, capturedURL: url)
                    } else {
                        self.presentPanel(
                            sourceApp: sourceApp,
                            text: selectionText,
                            screenshot: url,
                            notice: url == nil ? "截图失败：screencapture 没有出图。可以手输内容再发。" : nil,
                            restoreApp: restoreApp ?? self.externalRestoreApp(sourceApp),
                            near: NSEvent.mouseLocation,
                            allowBlockingAlerts: false
                        )
                    }
                }
            }
        }
    }

    private func restoreReusedPanelAfterRegionCapture(_ controller: ComposePanelController, notice: String?) {
        guard !controller.isCancelled, composePanel === controller else { return }
        controller.showRegionCaptureNotice(notice)
        if controller.isMinimized {
            _ = controller.restoreFromMinimize()
        }
    }

    private func finishReusedPanelRegionCapture(_ controller: ComposePanelController, capturedURL: URL?) {
        guard !controller.isCancelled, composePanel === controller else {
            if let capturedURL { Screenshot.remove(capturedURL) }
            return
        }
        if let capturedURL {
            // 新 region 截图确认替换旧整窗上下文：此时才作废旧 generation，丢弃迟到的整窗 AX/OCR/选字回填。
            triggerCoordinator.cancelActiveContext()
            controller.applyRegionCaptureScreenshot(capturedURL)
            restoreReusedPanelAfterRegionCapture(controller, notice: nil)
        } else {
            let notice = controller.screenshotURL == nil
                ? "框选截图失败，可以重试「框选」或直接输入指令。"
                : "框选截图失败，已保留原截图。"
            restoreReusedPanelAfterRegionCapture(controller, notice: notice)
        }
    }

    // MARK: 面板

    private func presentPanel(
        sourceApp: NSRunningApplication?,
        text: String,
        screenshot: URL?,
        screenshotKind: AppShotKind = .regionSelection,
        windowTitle: String = "",
        appshot: AppShotContext? = nil,
        appshotPending: Bool = false,
        initialInstruction: String = "",
        keepScreenshotHeaderWhenEmpty: Bool = false,
        notice: String?,
        restoreApp: NSRunningApplication?,
        near point: CGPoint = NSEvent.mouseLocation,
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
                AppActivation.activateCurrentApp()
                alert.runModal()
            } else {
                SystemNotifier.post(title: "没找到任何 Orca bot", message: detail)
            }
            return
        }

        // Dock 模式下若控制台窗口仍处于可见状态（可能被其他 App 盖在下面），先 orderOut 隐藏，
        // 避免激活本 App 弹浮动面板时把控制台大窗口一并拽到前景遮挡用户当前 App。
        // 放在 bots.isEmpty 检查之后，确保无 Bot 时不会白白隐藏控制台。
        dashboard?.hideForTransientOverlay()

        // 3.2.0 起面板不再展示 Bot 下拉：发送按当前 Bot 列表 + config.targetBot 动态解析出的
        // 默认 Bot 进入 bridge 自动路由（默认 Bot 是自动路由兜底，不算手动定向）。
        let configuredTargetBot = BotCatalog.configuredTargetBot()
        let initial = ComposePanelController.autoRouteBot(bots: bots, configured: configuredTargetBot)
        let name = sourceAppName(sourceApp)
        let context = ComposeContext(
            sourceAppName: name,
            sourceAppIcon: sourceApp?.icon,
            text: text,
            screenshot: screenshot,
            screenshotKind: screenshotKind,
            windowTitle: windowTitle,
            initialInstruction: initialInstruction,
            keepScreenshotHeaderWhenEmpty: keepScreenshotHeaderWhenEmpty,
            bots: bots,
            initialBot: initial,
            notice: notice,
            restoreApp: restoreApp,
            appshot: appshot,
            appshotPending: appshotPending,
            configuredTargetBot: configuredTargetBot
        )
        let controller = ComposePanelController(context: context)
        controller.delegate = self
        controller.contextWaitHandler = { [weak self] timeout, completion in
            guard let self else {
                completion(false)
                return
            }
            self.triggerCoordinator.waitForPendingContext(timeout: timeout, completion: completion)
        }
        controller.hasPendingContextForSend = { [weak self] in
            self?.triggerCoordinator.hasPendingContextForSend ?? false
        }
        controller.onSendFinished = { [weak self] in
            self?.dashboard?.refreshHistory()
        }
        controller.onRequestRegionCapture = { [weak self, weak controller] _ in
            guard let self, let controller else { return }
            self.switchPanelToRegionCapture(controller: controller, sourceApp: sourceApp, restoreApp: restoreApp)
        }
        composePanel = controller
        controller.show(near: point)
    }

    /// 从派活面板点击「框选」：收起同一面板进入框选遮罩，完成后由同一控制器替换截图并保留草稿/缩放态；
    /// 若在遮罩中按 Esc 取消或截图失败，则原样回到同一面板并保留旧图、窗口文字与全部草稿。
    private func switchPanelToRegionCapture(
        controller: ComposePanelController,
        sourceApp: NSRunningApplication?,
        restoreApp: NSRunningApplication?
    ) {
        let granted = testScreenCapturePermissionProvider?()
            ?? (Permissions.requestScreenCaptureIfNeeded() && Permissions.screenCaptureGranted)
        guard granted else {
            SystemNotifier.post(
                title: "A2Orca 需要屏幕录制权限",
                message: "请到「系统设置 → 隐私与安全性 → 屏幕录制」勾选 A2Orca，并退出重开 A2Orca 后生效。"
            )
            return
        }
        guard composePanel === controller, !controller.isCancelled else { return }
        guard !isBlocked(allowVisibleComposePanel: true) else { return }
        // 打开遮罩时不取消后台补齐：Esc 取消 / 截图失败要原样恢复旧窗口文字并允许补齐继续。
        // 只有真正拿到新 region 截图、即将替换旧上下文时才在 finishReusedPanelRegionCapture 里作废旧 generation。
        // 不关闭/重建面板：先收起隐藏（保留草稿/截图/缩放态），选完由同一控制器回收结果。
        guard controller.minimize(activate: false) else { return }
        dashboard?.hideForTransientOverlay()
        beginScreenshotCapture(
            sourceApp: sourceApp,
            restoreApp: restoreApp,
            skipAXSelection: true,
            reuseController: controller
        )
    }

    /// 从菜单栏/控制台点进来的场景，前台 App 是我们自己；这时不要把它当来源。
    private func sourceAppName(_ app: NSRunningApplication?) -> String {
        guard let app, !isSelfApplication(app) else { return "" }
        return app.localizedName ?? ""
    }

    func composePanelDidSend(_ controller: ComposePanelController, bot: String) {
        lastSuccessAt = Date()
        triggerCoordinator.cancelActiveContext()
        controller.close()
        if composePanel === controller { composePanel = nil }
        // 历史刷新已在 controller.onSendFinished 统一触发一次，避免重复刷新。
        // 成功不弹通知；截图的临时文件留给 outbox 重发用，启动时按一天清理。
        restoreFocus(controller.restoreApp)
    }

    func composePanelDidCancel(_ controller: ComposePanelController) {
        // 发送中点取消：桥可能正在读这张截图，别现在删（任务里标了 1 天后清扫）。
        let inFlight = controller.isSending
        triggerCoordinator.cancelActiveContext()
        controller.close()
        if composePanel === controller { composePanel = nil }
        if !inFlight { Screenshot.remove(controller.screenshotURL) }
        restoreFocus(controller.restoreApp)
    }

    func composePanelDidMinimize(_ controller: ComposePanelController) {
        // 最小化只收起窗口，不取消任务、不清截图草稿；把焦点还给来源 App，等再次唤起时恢复同一面板。
        restoreFocus(controller.restoreApp)
    }

    private func restoreFocus(_ app: NSRunningApplication?) {
        guard let app else { return }
        app.activate(options: [.activateIgnoringOtherApps])
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }

    // MARK: 离屏测试注入（生产默认 nil，不改变真实行为）

    var testManualShotPermissionProvider: (() -> Bool)?
    var testScreenCapturePermissionProvider: (() -> Bool)?
    var testManualShotCaptureHandler: ((_ sourceApp: NSRunningApplication?, _ restoreApp: NSRunningApplication?, _ skipAXSelection: Bool) -> Void)?
    var testScreenshotCaptureProvider: ((CGRect) -> URL?)?
    var testOverlayBeginHandler: ((SelectionOverlayController, @escaping (CGRect?) -> Void) -> Void)?
    var testHasActiveOverlay: Bool { overlay != nil }
    func testWireRegionCaptureHandler(for controller: ComposePanelController) {
        controller.onRequestRegionCapture = { [weak self, weak controller] _ in
            guard let self, let controller else { return }
            self.switchPanelToRegionCapture(controller: controller, sourceApp: nil, restoreApp: nil)
        }
    }
    var testComposePanel: ComposePanelController? {
        get { composePanel }
        set { composePanel = newValue }
    }

    @discardableResult
    func testRestoreMinimizedComposePanelIfNeeded() -> Bool {
        restoreMinimizedComposePanelIfNeeded()
    }

    func testTriggerUnifiedForRestore() {
        triggerUnified(source: .manual)
    }

    func testTriggerManualShot() {
        triggerManualShot()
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
