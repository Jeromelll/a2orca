import AppKit

/// 跨进程通知名（DistributedNotificationCenter）：唤起控制台、设置热更新与远程触发。
enum A2OrcaNotification {
    static let show = "com.onorca.entry.show"
    static let prefsChanged = "com.onorca.entry.prefsChanged"
    static let triggerCompose = "com.onorca.entry.triggerCompose"
    static let triggerShot = "com.onorca.entry.triggerShot"
    static let recordShortcut = "com.onorca.entry.recordShortcut"
}

/// 控制台/引导窗口打开原因（用于日志排查）。
enum OnboardingReason: String {
    case firstRun
    case requested = "show"
    case statusItemOffScreen
}

/// 状态项到底在不在屏幕上。
///
/// 注意一：不能拿 `visibleFrame` 判——菜单栏在 `visibleFrame` 之外（visibleFrame 从菜单栏下沿开始），
/// 用它判断会把「正常显示」的项也判成看不见。这里用整块屏幕的 frame。
/// 注意二：菜单栏挤满时 macOS 会把项摆到屏幕边缘外（实测 AppKit frame 是 y 为负、只与屏幕重叠
/// 十几个点），所以要求九成宽高都落在屏幕内才算可见，不能只看「有没有一点交集」。
enum StatusItemVisibility {
    static func isVisible(
        itemFrame: CGRect,
        screenFrames: [CGRect],
        minimumRatio: CGFloat = 0.9
    ) -> Bool {
        guard itemFrame.width > 0, itemFrame.height > 0, !screenFrames.isEmpty else { return false }
        for screen in screenFrames {
            let hit = itemFrame.intersection(screen)
            if hit.isNull { continue }
            if hit.width >= itemFrame.width * minimumRatio && hit.height >= itemFrame.height * minimumRatio {
                return true
            }
        }
        return false
    }
}

/// A2Orca 2.2.0 控制台主窗口：统一承载运行状态、系统权限、常规设置与历史运行记录台账。
/// 关闭窗口（红叉 / ⌘W）仅隐藏不退出进程；依赖全部可注入，支持 `.prohibited` 离屏测试。
final class DashboardWindowController: NSWindowController, NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate {
    typealias SaveTargetBotHandler = (_ bot: String, _ completion: @escaping (Result<Void, Error>) -> Void) -> Void
    typealias RetryHandler = (_ entryId: String?, _ completion: @escaping (SendOutcome) -> Void) -> Void
    typealias SweepHandler = (_ completion: @escaping (SendOutcome) -> Void) -> Void

    var onTryDispatch: (() -> Void)?
    var onTriggerShot: (() -> Void)?
    var onQuit: (() -> Void)?
    var onDockVisibilityChanged: ((Bool) -> Void)?
    var onRefresh: (() -> Void)?

    private let historyStore: HistoryStore
    private let launchAgentManager: LaunchAgentManager
    private let configURL: URL?
    private let botsProvider: () -> [BotInfo]
    private let accessibilityProvider: () -> Bool
    private let screenCaptureProvider: () -> Bool
    private let saveTargetBotHandler: SaveTargetBotHandler
    private let retryHandler: RetryHandler
    private let sweepHandler: SweepHandler
    private let historyLoadQueue: DispatchQueue?
    private let shortcutStatusProvider: (() -> TriggerShortcutStatus?)?

    // 顶部常驻状态条
    private let statusDot = NSTextField(labelWithString: "●")
    private let statusLineLabel = NSTextField(wrappingLabelWithString: "")

    // 标签页切换
    private let tabControl = NSSegmentedControl(labels: ["状态与设置", "历史记录"], trackingMode: .selectOne, target: nil, action: nil)
    private let tabView = NSTabView()

    // 标签页 1：状态与设置
    private let accessibilityLabel = NSTextField(labelWithString: "")
    private let screenCaptureLabel = NSTextField(labelWithString: "")
    private let accessibilityButton = NSButton(title: "去授权", target: nil, action: nil)
    private let screenCaptureButton = NSButton(title: "去授权", target: nil, action: nil)

    private let botPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let enterModeControl = NSSegmentedControl(
        labels: ["新建独立会话", "复用固定入口会话"],
        trackingMode: .selectOne,
        target: nil,
        action: nil
    )
    private let autoAppShotSwitch = NSSwitch()
    private let visionWindowTextSwitch = NSSwitch()
    private let dockSwitch = NSSwitch()
    private let launchSwitch = NSSwitch()
    private let settingsFeedbackLabel = NSTextField(labelWithString: "")
    private let permNoteLabel = NSTextField(wrappingLabelWithString: "")
    private let autoAppShotNoteLabel = NSTextField(wrappingLabelWithString: "")
    private let shortcutHintLabel = NSTextField(wrappingLabelWithString: "")
    private var bots: [BotInfo] = []
    private var lastSavedBot: String?
    private var botSaveGeneration: UInt64 = 0

    // 标签页 2：历史记录
    private let historyStatsLabel = NSTextField(labelWithString: "")
    private let historyFeedbackLabel = NSTextField(wrappingLabelWithString: "")
    private let refreshHistoryButton = NSButton(title: "刷新", target: nil, action: nil)
    private let retryAllButton = NSButton(title: "重发全部失败", target: nil, action: nil)
    private let revealOutboxButton = NSButton(title: "在访达中显示台账", target: nil, action: nil)
    private let historyTableView = NSTableView()
    private let detailHeaderLabel = NSTextField(labelWithString: "选择一条记录查看详情")
    private let retrySelectedButton = NSButton(title: "重发此条", target: nil, action: nil)
    private let detailTextView = NSTextView()
    private var historyEntries: [HistoryEntry] = []
    private var historyStats = HistoryStats(total: 0, sent: 0, failed: 0, pending: 0)
    private var historyLoadGeneration: UInt64 = 0
    private var retrying = false
    private var sweepInFlight = false

    private var reason: OnboardingReason = .firstRun

    // MARK: 测试检查点
    var selectedTabIndex: Int { tabControl.selectedSegment }
    var testStatusBannerText: String { statusLineLabel.stringValue }
    var testEnterModeLabels: [String] {
        (0..<enterModeControl.segmentCount).map { enterModeControl.label(forSegment: $0) ?? "" }
    }
    var testSelectedBotTitle: String { botPopup.titleOfSelectedItem ?? "" }
    var testSettingsFeedbackText: String { settingsFeedbackLabel.stringValue }
    var testShortcutHintText: String { shortcutHintLabel.stringValue }
    var testPermissionNoteText: String { permNoteLabel.stringValue }
    var testAutoAppShotNoteText: String { autoAppShotNoteLabel.stringValue }
    var testHistoryRowCount: Int { historyEntries.count }
    var testHistoryStatsText: String { historyStatsLabel.stringValue }
    var testHistoryFeedbackText: String { historyFeedbackLabel.stringValue }
    var testHistoryDetailText: String { detailTextView.string }
    var testRetrySelectedButton: NSButton { retrySelectedButton }
    var testRetryAllButton: NSButton { retryAllButton }

    init(
        historyStore: HistoryStore = HistoryStore(),
        launchAgentManager: LaunchAgentManager = LaunchAgentManager(),
        configURL: URL? = nil,
        botsProvider: @escaping () -> [BotInfo] = { BotCatalog.load() },
        accessibilityProvider: @escaping () -> Bool = { Permissions.accessibilityTrusted },
        screenCaptureProvider: @escaping () -> Bool = { Permissions.screenCaptureGranted },
        saveTargetBotHandler: SaveTargetBotHandler? = nil,
        retryHandler: RetryHandler? = nil,
        sweepHandler: SweepHandler? = nil,
        historyLoadQueue: DispatchQueue? = DispatchQueue.global(qos: .userInitiated),
        shortcutStatusProvider: (() -> TriggerShortcutStatus?)? = nil
    ) {
        self.historyStore = historyStore
        self.launchAgentManager = launchAgentManager
        self.configURL = configURL
        self.botsProvider = botsProvider
        self.accessibilityProvider = accessibilityProvider
        self.screenCaptureProvider = screenCaptureProvider
        self.historyLoadQueue = historyLoadQueue
        self.shortcutStatusProvider = shortcutStatusProvider
        self.saveTargetBotHandler = saveTargetBotHandler ?? { bot, completion in
            if let configURL {
                DispatchQueue.global(qos: .userInitiated).async {
                    do {
                        try BotCatalog.saveConfiguredTargetBot(bot, configURL: configURL)
                        DispatchQueue.main.async { completion(.success(())) }
                    } catch {
                        DispatchQueue.main.async { completion(.failure(error)) }
                    }
                }
            } else {
                // 生产路径统一走 `a2orca target <bot>`，与 bridge 共用单一带锁 `config.json` 写口，
                // 彻底避免 App 与 bridge 并发写丢 `entryChats`。
                DispatchQueue.global(qos: .userInitiated).async {
                    let outcome = Bridge.setTargetBot(bot)
                    DispatchQueue.main.async {
                        if outcome.code == 0 {
                            completion(.success(()))
                        } else {
                            let err = NSError(
                                domain: "com.onorca.entry.bridge",
                                code: Int(outcome.code),
                                userInfo: [NSLocalizedDescriptionKey: outcome.message]
                            )
                            completion(.failure(err))
                        }
                    }
                }
            }
        }
        self.retryHandler = retryHandler ?? { entryId, completion in
            DispatchQueue.global(qos: .userInitiated).async {
                let outcome = Bridge.retry(entryId: entryId)
                DispatchQueue.main.async { completion(outcome) }
            }
        }
        // 历史台账打开/刷新时异步清扫陈旧 pending（不阻塞 UI、不抢焦点、不触发重发）。
        self.sweepHandler = sweepHandler ?? { completion in
            DispatchQueue.global(qos: .utility).async {
                let outcome = Bridge.sweep()
                DispatchQueue.main.async { completion(outcome) }
            }
        }

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 680, height: 560),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "A2Orca 控制台"
        window.minSize = NSSize(width: 600, height: 460)
        window.isReleasedWhenClosed = false
        window.center()

        super.init(window: window)
        window.delegate = self
        buildUI()
        refreshAll()

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(appDidBecomeActive),
            name: NSApplication.didBecomeActiveNotification,
            object: nil
        )
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    // MARK: 界面构建

    private func buildUI() {
        guard let window else { return }

        let root = NSView()
        root.translatesAutoresizingMaskIntoConstraints = false

        let headerBar = buildHeaderBar()

        tabControl.selectedSegment = 0
        tabControl.segmentStyle = .rounded
        tabControl.target = self
        tabControl.action = #selector(tabSegmentChanged)
        tabControl.translatesAutoresizingMaskIntoConstraints = false

        tabView.tabViewType = .noTabsNoBorder
        tabView.drawsBackground = false
        tabView.translatesAutoresizingMaskIntoConstraints = false

        let statusTab = NSTabViewItem(identifier: "status")
        statusTab.label = "状态与设置"
        statusTab.view = buildStatusAndSettingsTab()
        tabView.addTabViewItem(statusTab)

        let historyTab = NSTabViewItem(identifier: "history")
        historyTab.label = "历史记录"
        historyTab.view = buildHistoryTab()
        tabView.addTabViewItem(historyTab)

        let divider = NSBox()
        divider.boxType = .separator
        divider.translatesAutoresizingMaskIntoConstraints = false

        let mainStack = NSStackView(views: [headerBar, divider, tabControl, tabView])
        mainStack.orientation = .vertical
        mainStack.alignment = .leading
        mainStack.spacing = 12
        mainStack.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(mainStack)

        NSLayoutConstraint.activate([
            mainStack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 18),
            mainStack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -18),
            mainStack.topAnchor.constraint(equalTo: root.topAnchor, constant: 16),
            mainStack.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -16),

            headerBar.widthAnchor.constraint(equalTo: mainStack.widthAnchor),
            divider.widthAnchor.constraint(equalTo: mainStack.widthAnchor),
            tabView.widthAnchor.constraint(equalTo: mainStack.widthAnchor),
        ])
        tabView.setContentHuggingPriority(.init(1), for: .vertical)
        tabView.setContentCompressionResistancePriority(.init(1), for: .vertical)

        window.contentView = root
    }

    private func buildHeaderBar() -> NSView {
        let icon = NSImageView()
        icon.image = NSApp.applicationIconImage
        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.widthAnchor.constraint(equalToConstant: 42).isActive = true
        icon.heightAnchor.constraint(equalToConstant: 42).isActive = true

        let title = NSTextField(labelWithString: "A2Orca \(AppInfo.version)")
        title.font = NSFont.systemFont(ofSize: 17, weight: .semibold)

        statusDot.font = NSFont.systemFont(ofSize: 11)
        statusLineLabel.font = NSFont.systemFont(ofSize: 11.5)
        statusLineLabel.textColor = .secondaryLabelColor
        statusLineLabel.maximumNumberOfLines = 2
        statusLineLabel.lineBreakMode = .byWordWrapping
        statusLineLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let statusRow = NSStackView(views: [statusDot, statusLineLabel])
        statusRow.orientation = .horizontal
        statusRow.alignment = .firstBaseline
        statusRow.spacing = 5

        let titleCol = NSStackView(views: [title, statusRow])
        titleCol.orientation = .vertical
        titleCol.alignment = .leading
        titleCol.spacing = 3
        titleCol.setContentHuggingPriority(.init(1), for: .horizontal)

        let tryBtn = NSButton(title: "试着派活", target: self, action: #selector(tryDispatchClicked))
        tryBtn.bezelStyle = .rounded
        let shotBtn = NSButton(title: "框选截图", target: self, action: #selector(shotClicked))
        shotBtn.bezelStyle = .rounded
        let quitBtn = NSButton(title: "退出 A2Orca", target: self, action: #selector(quitClicked))
        quitBtn.bezelStyle = .rounded

        let actions = NSStackView(views: [tryBtn, shotBtn, quitBtn])
        actions.orientation = .horizontal
        actions.spacing = 8
        actions.alignment = .centerY
        actions.setContentHuggingPriority(.required, for: .horizontal)

        let bar = NSStackView(views: [icon, titleCol, actions])
        bar.orientation = .horizontal
        bar.alignment = .centerY
        bar.spacing = 12
        bar.translatesAutoresizingMaskIntoConstraints = false
        return bar
    }

    private func buildStatusAndSettingsTab() -> NSView {
        let container = NSStackView()
        container.orientation = .vertical
        container.alignment = .leading
        container.spacing = 14
        container.translatesAutoresizingMaskIntoConstraints = false

        // 1. 系统权限区
        let permBox = makeSectionBox(title: "系统权限（打开或激活控制台时自动刷新）")
        let permStack = NSStackView()
        permStack.orientation = .vertical
        permStack.alignment = .leading
        permStack.spacing = 8
        permStack.translatesAutoresizingMaskIntoConstraints = false

        accessibilityLabel.font = NSFont.systemFont(ofSize: 12.5)
        screenCaptureLabel.font = NSFont.systemFont(ofSize: 12.5)
        accessibilityLabel.setContentHuggingPriority(.init(1), for: .horizontal)
        screenCaptureLabel.setContentHuggingPriority(.init(1), for: .horizontal)

        accessibilityButton.target = self
        accessibilityButton.action = #selector(grantAccessibility)
        accessibilityButton.bezelStyle = .rounded

        screenCaptureButton.target = self
        screenCaptureButton.action = #selector(grantScreenCapture)
        screenCaptureButton.bezelStyle = .rounded

        let accRow = NSStackView(views: [accessibilityLabel, accessibilityButton])
        accRow.orientation = .horizontal
        accRow.alignment = .centerY
        accRow.spacing = 10

        let scrRow = NSStackView(views: [screenCaptureLabel, screenCaptureButton])
        scrRow.orientation = .horizontal
        scrRow.alignment = .centerY
        scrRow.spacing = 10

        let permNote = permNoteLabel
        permNote.font = NSFont.systemFont(ofSize: 11)
        permNote.textColor = .secondaryLabelColor
        permNote.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        permNote.stringValue = permissionNoteText(shortcut: Settings.triggerShortcutResolved)

        permStack.addArrangedSubview(accRow)
        permStack.addArrangedSubview(scrRow)
        permStack.addArrangedSubview(permNote)

        let permContent = NSView()
        permContent.addSubview(permStack)
        NSLayoutConstraint.activate([
            permStack.leadingAnchor.constraint(equalTo: permContent.leadingAnchor, constant: 12),
            permStack.trailingAnchor.constraint(equalTo: permContent.trailingAnchor, constant: -12),
            permStack.topAnchor.constraint(equalTo: permContent.topAnchor, constant: 10),
            permStack.bottomAnchor.constraint(equalTo: permContent.bottomAnchor, constant: -10),
            accRow.widthAnchor.constraint(equalTo: permStack.widthAnchor),
            scrRow.widthAnchor.constraint(equalTo: permStack.widthAnchor),
        ])
        permBox.contentView = permContent

        // 2. 常规设置区
        let settingsBox = makeSectionBox(title: "常规设置（修改即时生效）")
        let settingsStack = NSStackView()
        settingsStack.orientation = .vertical
        settingsStack.alignment = .leading
        settingsStack.spacing = 10
        settingsStack.translatesAutoresizingMaskIntoConstraints = false

        botPopup.target = self
        botPopup.action = #selector(defaultBotChanged)
        botPopup.translatesAutoresizingMaskIntoConstraints = false
        botPopup.widthAnchor.constraint(greaterThanOrEqualToConstant: 220).isActive = true

        enterModeControl.segmentStyle = .rounded
        enterModeControl.target = self
        enterModeControl.action = #selector(enterModeChanged)

        autoAppShotSwitch.target = self
        autoAppShotSwitch.action = #selector(autoAppShotSwitchChanged)

        visionWindowTextSwitch.target = self
        visionWindowTextSwitch.action = #selector(visionWindowTextSwitchChanged)

        dockSwitch.target = self
        dockSwitch.action = #selector(dockSwitchChanged)

        launchSwitch.target = self
        launchSwitch.action = #selector(launchSwitchChanged)

        let autoAppShotNote = autoAppShotNoteLabel
        autoAppShotNote.font = NSFont.systemFont(ofSize: 11)
        autoAppShotNote.textColor = .secondaryLabelColor
        autoAppShotNote.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        autoAppShotNote.stringValue = autoAppShotNoteText(shortcut: Settings.triggerShortcutDisplay)
        let autoAppShotRowControl = NSStackView(views: [
            autoAppShotSwitch,
            autoAppShotNote,
        ])
        autoAppShotRowControl.orientation = .horizontal
        autoAppShotRowControl.alignment = .centerY
        autoAppShotRowControl.spacing = 10

        let visionRowControl = NSStackView(views: [
            visionWindowTextSwitch,
            makeMutedNote("默认关闭：开启后在后台可选调用本机 Magpie 网关视觉模型补充可见文字（8 秒超时，慢或网关不可用时静默降级，不影响发送）"),
        ])
        visionRowControl.orientation = .horizontal
        visionRowControl.alignment = .centerY
        visionRowControl.spacing = 10

        let dockRowControl = NSStackView(views: [
            dockSwitch,
            makeMutedNote("默认关闭（3.0 起由 Orca 插件接管入口）；开启后在 Dock 显示运行点并可直接点开控制台"),
        ])
        dockRowControl.orientation = .horizontal
        dockRowControl.alignment = .centerY
        dockRowControl.spacing = 10

        let launchRowControl = NSStackView(views: [
            launchSwitch,
            makeMutedNote("登录 macOS 后自动后台静默启动（--background，不弹窗不抢焦点）"),
        ])
        launchRowControl.orientation = .horizontal
        launchRowControl.alignment = .centerY
        launchRowControl.spacing = 10

        let botRowControl = NSStackView(views: [
            botPopup,
            makeMutedNote("自动路由未命中专职 Bot 时的默认兜底 Bot，同时兼容 CLI / 旧入口"),
        ])
        botRowControl.orientation = .horizontal
        botRowControl.alignment = .centerY
        botRowControl.spacing = 10
        settingsStack.addArrangedSubview(makeSettingRow(label: "默认目标 Bot", control: botRowControl))
        settingsStack.addArrangedSubview(makeSettingRow(label: "默认 Enter 投递", control: enterModeControl))
        settingsStack.addArrangedSubview(makeSettingRow(label: "默认附带窗口截图", control: autoAppShotRowControl))
        settingsStack.addArrangedSubview(makeSettingRow(label: "视觉模型补充窗口文字", control: visionRowControl))
        settingsStack.addArrangedSubview(makeSettingRow(label: "在 Dock 显示图标", control: dockRowControl))
        settingsStack.addArrangedSubview(makeSettingRow(label: "开机自动启动", control: launchRowControl))

        let shortcutHint = shortcutHintLabel
        shortcutHint.font = NSFont.systemFont(ofSize: 11)
        shortcutHint.textColor = .secondaryLabelColor
        shortcutHint.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        shortcutHint.stringValue = shortcutHintText(shortcut: Settings.triggerShortcutResolved)
        settingsStack.addArrangedSubview(shortcutHint)

        settingsFeedbackLabel.font = NSFont.systemFont(ofSize: 11)
        settingsFeedbackLabel.textColor = .secondaryLabelColor
        settingsFeedbackLabel.isHidden = true
        settingsStack.addArrangedSubview(settingsFeedbackLabel)

        let settingsContent = NSView()
        settingsContent.addSubview(settingsStack)
        NSLayoutConstraint.activate([
            settingsStack.leadingAnchor.constraint(equalTo: settingsContent.leadingAnchor, constant: 12),
            settingsStack.trailingAnchor.constraint(equalTo: settingsContent.trailingAnchor, constant: -12),
            settingsStack.topAnchor.constraint(equalTo: settingsContent.topAnchor, constant: 10),
            settingsStack.bottomAnchor.constraint(equalTo: settingsContent.bottomAnchor, constant: -10),
        ])
        settingsBox.contentView = settingsContent

        container.addArrangedSubview(permBox)
        container.addArrangedSubview(settingsBox)

        let wrapper = NSView()
        wrapper.addSubview(container)
        NSLayoutConstraint.activate([
            container.leadingAnchor.constraint(equalTo: wrapper.leadingAnchor),
            container.trailingAnchor.constraint(equalTo: wrapper.trailingAnchor),
            container.topAnchor.constraint(equalTo: wrapper.topAnchor, constant: 4),
            container.bottomAnchor.constraint(lessThanOrEqualTo: wrapper.bottomAnchor),
            permBox.widthAnchor.constraint(equalTo: container.widthAnchor),
            settingsBox.widthAnchor.constraint(equalTo: container.widthAnchor),
        ])
        return wrapper
    }

    private func buildHistoryTab() -> NSView {
        let root = NSStackView()
        root.orientation = .vertical
        root.alignment = .leading
        root.spacing = 10
        root.translatesAutoresizingMaskIntoConstraints = false

        // 顶部工具栏
        historyStatsLabel.font = NSFont.systemFont(ofSize: 12, weight: .medium)
        historyStatsLabel.setContentHuggingPriority(.init(1), for: .horizontal)

        refreshHistoryButton.bezelStyle = .rounded
        refreshHistoryButton.target = self
        refreshHistoryButton.action = #selector(refreshHistoryClicked)

        retryAllButton.bezelStyle = .rounded
        retryAllButton.target = self
        retryAllButton.action = #selector(retryAllClicked)

        revealOutboxButton.bezelStyle = .rounded
        revealOutboxButton.target = self
        revealOutboxButton.action = #selector(revealOutboxClicked)

        let toolbar = NSStackView(views: [historyStatsLabel, refreshHistoryButton, retryAllButton, revealOutboxButton])
        toolbar.orientation = .horizontal
        toolbar.alignment = .centerY
        toolbar.spacing = 8

        historyFeedbackLabel.font = NSFont.systemFont(ofSize: 11)
        historyFeedbackLabel.textColor = .systemRed
        historyFeedbackLabel.maximumNumberOfLines = 2
        historyFeedbackLabel.lineBreakMode = .byWordWrapping
        historyFeedbackLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        historyFeedbackLabel.isHidden = true

        // 历史列表表格
        let colStatus = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("status"))
        colStatus.title = "状态"
        colStatus.width = 78
        colStatus.minWidth = 68

        let colTime = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("time"))
        colTime.title = "时间"
        colTime.width = 104
        colTime.minWidth = 88

        let colTarget = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("target"))
        colTarget.title = "目标与模式"
        colTarget.width = 132
        colTarget.minWidth = 100

        let colSummary = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("summary"))
        colSummary.title = "摘要"
        colSummary.width = 280
        colSummary.minWidth = 140
        colSummary.resizingMask = .autoresizingMask

        for col in [colStatus, colTime, colTarget, colSummary] {
            historyTableView.addTableColumn(col)
        }
        historyTableView.usesAlternatingRowBackgroundColors = true
        historyTableView.rowHeight = 24
        historyTableView.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        historyTableView.allowsMultipleSelection = false
        historyTableView.allowsEmptySelection = true
        historyTableView.dataSource = self
        historyTableView.delegate = self

        let tableScroll = NSScrollView()
        tableScroll.documentView = historyTableView
        tableScroll.hasVerticalScroller = true
        tableScroll.autohidesScrollers = true
        tableScroll.borderType = .bezelBorder
        tableScroll.translatesAutoresizingMaskIntoConstraints = false
        tableScroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 180).isActive = true

        // 底部详情栏
        detailHeaderLabel.font = NSFont.systemFont(ofSize: 11.5, weight: .semibold)
        detailHeaderLabel.textColor = .secondaryLabelColor
        detailHeaderLabel.setContentHuggingPriority(.init(1), for: .horizontal)

        retrySelectedButton.bezelStyle = .rounded
        retrySelectedButton.target = self
        retrySelectedButton.action = #selector(retrySelectedClicked)
        retrySelectedButton.isHidden = true

        let detailHeader = NSStackView(views: [detailHeaderLabel, retrySelectedButton])
        detailHeader.orientation = .horizontal
        detailHeader.alignment = .centerY
        detailHeader.spacing = 8

        detailTextView.isEditable = false
        detailTextView.isSelectable = true
        detailTextView.isRichText = false
        detailTextView.font = NSFont.monospacedSystemFont(ofSize: 11.5, weight: .regular)
        detailTextView.textContainerInset = NSSize(width: 6, height: 6)
        detailTextView.isVerticallyResizable = true
        detailTextView.isHorizontallyResizable = false
        detailTextView.autoresizingMask = [.width]
        detailTextView.textContainer?.widthTracksTextView = true

        let detailScroll = NSScrollView()
        detailScroll.documentView = detailTextView
        detailScroll.hasVerticalScroller = true
        detailScroll.autohidesScrollers = true
        detailScroll.borderType = .bezelBorder
        detailScroll.translatesAutoresizingMaskIntoConstraints = false
        detailScroll.heightAnchor.constraint(equalToConstant: 145).isActive = true

        root.addArrangedSubview(toolbar)
        root.addArrangedSubview(historyFeedbackLabel)
        root.addArrangedSubview(tableScroll)
        root.addArrangedSubview(detailHeader)
        root.addArrangedSubview(detailScroll)

        let wrapper = NSView()
        wrapper.addSubview(root)
        NSLayoutConstraint.activate([
            root.leadingAnchor.constraint(equalTo: wrapper.leadingAnchor),
            root.trailingAnchor.constraint(equalTo: wrapper.trailingAnchor),
            root.topAnchor.constraint(equalTo: wrapper.topAnchor, constant: 4),
            root.bottomAnchor.constraint(equalTo: wrapper.bottomAnchor),
            toolbar.widthAnchor.constraint(equalTo: root.widthAnchor),
            historyFeedbackLabel.widthAnchor.constraint(equalTo: root.widthAnchor),
            tableScroll.widthAnchor.constraint(equalTo: root.widthAnchor),
            detailHeader.widthAnchor.constraint(equalTo: root.widthAnchor),
            detailScroll.widthAnchor.constraint(equalTo: root.widthAnchor),
        ])
        return wrapper
    }

    private func makeSectionBox(title: String) -> NSBox {
        let box = NSBox()
        box.title = title
        box.titlePosition = .atTop
        box.boxType = .primary
        box.translatesAutoresizingMaskIntoConstraints = false
        return box
    }

    private func makeSettingRow(label: String, control: NSView) -> NSView {
        let title = NSTextField(labelWithString: label)
        title.font = NSFont.systemFont(ofSize: 12.5)
        title.alignment = .right
        title.translatesAutoresizingMaskIntoConstraints = false
        title.widthAnchor.constraint(equalToConstant: 112).isActive = true

        let row = NSStackView(views: [title, control])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 12
        return row
    }

    private func makeMutedNote(_ text: String) -> NSTextField {
        let label = NSTextField(wrappingLabelWithString: text)
        label.font = NSFont.systemFont(ofSize: 11)
        label.textColor = .secondaryLabelColor
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return label
    }

    // MARK: 刷新与状态同步

    func refreshAll() {
        refreshStatusAndPermissions()
        refreshSettingsControls()
        refreshHistory()
    }

    func refreshStatusAndPermissions() {
        let accessibility = accessibilityProvider()
        let screen = screenCaptureProvider()

        let configuredShortcut = Settings.triggerShortcutResolved
        let monitorStatus = shortcutStatusProvider?()
        let shortcut = monitorStatus?.shortcut ?? configuredShortcut
        let shortcutDisplay = shortcut.displayText
        let requiresAccessibility = shortcut.requiresAccessibility
        let modeText = Settings.autoAppShot
            ? "默认附带窗口截图，有选字一并强调"
            : "有选字发文字，没选字进框选截图"
        var conflictNotice: String?
        switch monitorStatus?.state {
        case .active:
            statusDot.textColor = (accessibility || !requiresAccessibility) ? .systemGreen : .systemOrange
            if requiresAccessibility {
                statusLineLabel.stringValue = accessibility
                    ? "运行中 · \(shortcutDisplay) 监听已激活（\(modeText)）"
                    : "运行中 · 需授予辅助功能权限后\(shortcutDisplay)才会生效"
            } else {
                statusLineLabel.stringValue = "运行中 · \(shortcutDisplay) 全局热键监听已激活（\(modeText)）"
            }
        case .conflict:
            statusDot.textColor = .systemOrange
            let message = monitorStatus?.message ?? "\(shortcutDisplay) 已被占用。"
            conflictNotice = message
            statusLineLabel.stringValue = "运行中 · 快捷键冲突：\(message)"
        case .error:
            statusDot.textColor = .systemRed
            let message = monitorStatus?.message ?? "\(shortcutDisplay) 注册失败。"
            conflictNotice = message
            statusLineLabel.stringValue = "运行中 · 快捷键不可用：\(message)"
        case .inactive:
            statusDot.textColor = .systemOrange
            let message = monitorStatus?.message ?? "唤起快捷键尚未初始化。"
            conflictNotice = message
            statusLineLabel.stringValue = "运行中 · 唤起快捷键未生效：\(message)"
        case .none:
            statusDot.textColor = (accessibility || !requiresAccessibility) ? .systemGreen : .systemOrange
            if requiresAccessibility {
                statusLineLabel.stringValue = accessibility
                    ? "运行中 · \(shortcutDisplay) 监听已激活（\(modeText)）"
                    : "运行中 · 需授予辅助功能权限后\(shortcutDisplay)才会生效"
            } else {
                statusLineLabel.stringValue = "运行中 · \(shortcutDisplay) 全局热键监听已激活（\(modeText)）"
            }
        }

        if requiresAccessibility {
            accessibilityLabel.stringValue = accessibility
                ? "✅ 辅助功能：已授权（外部 App \(shortcutDisplay)与抓选字均可用）"
                : "⚠️ 辅助功能：未授权（外部 App 响应\(shortcutDisplay)与抓选字必须先开启）"
        } else {
            accessibilityLabel.stringValue = accessibility
                ? "✅ 辅助功能：已授权（组合键触发不依赖辅助功能；外部 App 抓选字仍需要）"
                : "⚠️ 辅助功能：未授权（\(shortcutDisplay) 组合键仍可触发；外部 App 抓选字需要开启）"
        }
        accessibilityLabel.textColor = accessibility ? .labelColor : (requiresAccessibility ? .systemOrange : .secondaryLabelColor)
        accessibilityButton.title = accessibility ? "打开设置" : "去授权"
        permNoteLabel.stringValue = permissionNoteText(shortcut: shortcut)

        let baseHint = shortcutHintText(shortcut: shortcut)
        shortcutHintLabel.stringValue = conflictNotice.map { "\(baseHint)\n快捷键状态：\($0)" } ?? baseHint

        screenCaptureLabel.stringValue = screen
            ? "✅ 屏幕录制：已授权（无选字时自动进入框选截图）"
            : "⚠️ 屏幕录制：未授权（框选截图需开启，首次授权后需退出重开生效）"
        screenCaptureLabel.textColor = screen ? .labelColor : .systemOrange
        screenCaptureButton.title = screen ? "打开设置" : "去授权"
    }

    func refreshSettingsControls() {
        bots = botsProvider()
        botPopup.removeAllItems()
        let names = bots.map(\.name)
        // 不能用 addItem(withTitle:)：NSPopUpButton 会把 Unicode 规范等价的两个名字合并成一个。
        // 直接逐项加 NSMenuItem，保留真实列表与下标，选择时按 unicodeScalars 精确对应到 bots[idx]。
        if names.isEmpty {
            botPopup.menu?.addItem(NSMenuItem(title: "（没找到 bot）", action: nil, keyEquivalent: ""))
        } else {
            for name in names {
                // NSPopUpButton 会把加入自身菜单的 item 自动接到 popup cell 的选择动作上。
                botPopup.menu?.addItem(NSMenuItem(title: name, action: nil, keyEquivalent: ""))
            }
        }
        let configured = BotCatalog.configuredTargetBot(configURL: configURL)
        let selected = Settings.initialBot(bots: bots, configured: configured)
        if let selectedIndex = BotCatalog.indexOfBot(named: selected, in: bots),
           selectedIndex < botPopup.numberOfItems {
            botPopup.selectItem(at: selectedIndex)
            lastSavedBot = bots[selectedIndex].name
        } else if !bots.isEmpty {
            botPopup.selectItem(at: 0)
            lastSavedBot = bots[0].name
        } else {
            lastSavedBot = nil
        }
        botPopup.isEnabled = !bots.isEmpty

        enterModeControl.selectedSegment = Settings.defaultNewChat ? 0 : 1
        autoAppShotSwitch.state = Settings.autoAppShot ? .on : .off
        visionWindowTextSwitch.state = Settings.useVisionWindowText ? .on : .off
        dockSwitch.state = Settings.showInDock ? .on : .off
        launchSwitch.state = launchAgentManager.isEnabled ? .on : .off
        let shortcut = Settings.triggerShortcutResolved
        let baseHint = shortcutHintText(shortcut: shortcut)
        if let monitorStatus = shortcutStatusProvider?(), monitorStatus.state != .active {
            shortcutHintLabel.stringValue = "\(baseHint)\n快捷键状态：\(monitorStatus.message)"
        } else {
            shortcutHintLabel.stringValue = baseHint
        }
        autoAppShotNoteLabel.stringValue = autoAppShotNoteText(shortcut: shortcut.displayText)
        permNoteLabel.stringValue = permissionNoteText(shortcut: shortcut)
    }

    private func permissionNoteText(shortcut: TriggerShortcut) -> String {
        if shortcut.requiresAccessibility {
            return "「辅助功能」是外部 App 响应全局\(shortcut.detailedDisplayText)和读取选中文字的前提（授权后自动重挂监听即时生效）；「屏幕录制」首次授权后需退出重开 A2Orca 生效。若系统设置里有旧包残留条目，先点「−」删掉再用上方按钮重新添加。"
        }
        return "当前快捷键「\(shortcut.displayText)」通过 Carbon 全局热键触发，不需要辅助功能权限；读取选中文字仍需要「辅助功能」，「屏幕录制」首次授权后需退出重开 A2Orca 生效。可在 Orca 右侧栏 A2Orca 面板修改唤起快捷键。"
    }

    private func autoAppShotNoteText(shortcut: String) -> String {
        "默认开启：\(shortcut) 自动附带当前窗口截图（AppShot），有选字一并附带强调；关闭后无选字时进入手动框选"
    }

    private func shortcutHintText(shortcut: TriggerShortcut) -> String {
        "唤起提示：\(shortcut.detailedDisplayText) — 可在 Orca 右侧栏 A2Orca 面板修改唤起快捷键；默认自动附带当前窗口截图（AppShot），有选字一并附带强调；面板可点「框选」替换或「×」移除；Enter 新建（自动路由）、⌘Enter 固定入口、⇧Enter 换行、Esc 取消。点红叉或按 ⌘W 仅关闭窗口，后台持续监听。"
    }

    func refreshHistory(completion: (() -> Void)? = nil) {
        triggerHistorySweepReload()
        loadHistory(completion: completion)
    }

    private func loadHistory(completion: (() -> Void)? = nil) {
        historyLoadGeneration &+= 1
        let gen = historyLoadGeneration
        let store = historyStore
        let execute = { [weak self] in
            let loaded = store.loadRecent(limit: 100)
            let apply = { [weak self] in
                guard let self, self.historyLoadGeneration == gen else { return }
                self.applyHistoryResult(loaded)
                completion?()
            }
            if Thread.isMainThread {
                apply()
            } else {
                DispatchQueue.main.async(execute: apply)
            }
        }
        if let queue = historyLoadQueue {
            queue.async(execute: execute)
        } else {
            execute()
        }
    }

    /// 只跑一轮后台 sweep；完成后回主线程重新加载历史，让陈旧 pending 立即可见为 failed。
    private func triggerHistorySweepReload() {
        guard !sweepInFlight else { return }
        sweepInFlight = true
        sweepHandler { [weak self] _ in
            let finish = {
                guard let self else { return }
                self.sweepInFlight = false
                self.loadHistory()
            }
            if Thread.isMainThread {
                finish()
            } else {
                DispatchQueue.main.async(execute: finish)
            }
        }
    }

    private func retryableHistoryCount(now: Date = Date()) -> Int {
        historyEntries.filter { $0.isRetryable(now: now) }.count
    }

    private func applyHistoryResult(_ loaded: HistoryLoadResult) {
        let previousSelectedId = selectedHistoryEntry()?.id
        historyEntries = loaded.entries
        historyStats = loaded.stats
        if !retrying {
            historyStatsLabel.stringValue = historyStats.summaryText
        }
        retryAllButton.isEnabled = retryableHistoryCount() > 0 && !retrying
        historyTableView.reloadData()

        if let previousSelectedId,
           let idx = historyEntries.firstIndex(where: { $0.id == previousSelectedId }) {
            historyTableView.selectRowIndexes(IndexSet(integer: idx), byExtendingSelection: false)
        } else if !historyEntries.isEmpty {
            historyTableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        }
        updateDetailPane()
    }

    func selectTab(_ index: Int) {
        let clamped = max(0, min(1, index))
        tabControl.selectedSegment = clamped
        tabView.selectTabViewItem(at: clamped)
        if clamped == 1 {
            refreshHistory()
        } else {
            refreshStatusAndPermissions()
            refreshSettingsControls()
        }
    }

    // MARK: 显示 / 离屏测试

    func show(reason: OnboardingReason, tab: Int? = nil) {
        self.reason = reason
        refreshAll()
        if let tab {
            selectTab(tab)
        }
        guard NSApp.activationPolicy() != .prohibited else { return }
        AppActivation.activateCurrentApp()
        if window?.isMiniaturized == true {
            window?.deminiaturize(nil)
        }
        if window?.isVisible != true {
            window?.center()
        }
        window?.makeKeyAndOrderFront(nil)
        window?.orderFrontRegardless()
        NSLog("A2Orca dashboard window shown reason=%@", reason.rawValue)
    }

    /// 在弹出浮动面板或框选遮罩前调用：若控制台当前可见则先 `orderOut` 隐藏，
    /// 避免 Dock 模式下激活本 App 时把后台控制台大窗口带到前景遮挡用户当前应用。
    @discardableResult
    func hideForTransientOverlay() -> Bool {
        TransientOverlayPolicy.hideDashboardIfVisible(isVisible: window?.isVisible == true) {
            self.window?.orderOut(nil)
        }
    }

    /// 仅供离屏测试使用：不激活 App、不上屏、不调 orderFront。
    func prepareOffscreenForTesting(origin: CGPoint = CGPoint(x: -10000, y: -10000)) {
        window?.setFrameOrigin(origin)
        refreshAll()
    }

    func windowDidBecomeKey(_ notification: Notification) {
        refreshStatusAndPermissions()
        refreshSettingsControls()
        onRefresh?()
    }

    /// App 激活时仅刷新运行状态与权限，不触发全量历史解析。
    @objc private func appDidBecomeActive() {
        guard window?.isVisible == true else { return }
        refreshStatusAndPermissions()
        onRefresh?()
    }

    // MARK: 测试辅助操作

    func testSelectBot(named name: String) {
        let trimmed = BotCatalog.trimBotName(name)
        guard let idx = BotCatalog.indexOfBot(named: trimmed, in: bots), idx < botPopup.numberOfItems else {
            return
        }
        botPopup.selectItem(at: idx)
        defaultBotChanged()
    }

    func testSetDefaultNewChat(_ newChat: Bool) {
        enterModeControl.selectedSegment = newChat ? 0 : 1
        enterModeChanged()
    }

    func testSetAutoAppShot(_ enabled: Bool) {
        autoAppShotSwitch.state = enabled ? .on : .off
        autoAppShotSwitchChanged()
    }

    func testSetVisionWindowText(_ enabled: Bool) {
        visionWindowTextSwitch.state = enabled ? .on : .off
        visionWindowTextSwitchChanged()
    }

    func testSetShowInDock(_ show: Bool) {
        dockSwitch.state = show ? .on : .off
        dockSwitchChanged()
    }

    func testSetLaunchAtLogin(_ enabled: Bool) {
        launchSwitch.state = enabled ? .on : .off
        launchSwitchChanged()
    }

    // MARK: 控件动作

    @objc private func tabSegmentChanged() {
        selectTab(tabControl.selectedSegment)
    }

    @objc private func grantAccessibility() {
        Permissions.promptAccessibilityIfNeeded()
        Permissions.openPane(accessibility: true)
        refreshStatusAndPermissions()
    }

    @objc private func grantScreenCapture() {
        _ = Permissions.requestScreenCaptureIfNeeded()
        Permissions.openPane(accessibility: false)
        refreshStatusAndPermissions()
    }

    @objc private func defaultBotChanged() {
        let selectedIndex = botPopup.indexOfSelectedItem
        guard bots.indices.contains(selectedIndex) else { return }
        let title = bots[selectedIndex].name
        let previousBot = lastSavedBot
        botSaveGeneration &+= 1
        let gen = botSaveGeneration
        botPopup.isEnabled = false
        showSettingsFeedback("正在保存默认目标 Bot「\(title)」…", isError: false)

        saveTargetBotHandler(title) { [weak self] result in
            let apply = {
                guard let self, self.botSaveGeneration == gen else { return }
                self.botPopup.isEnabled = !self.bots.isEmpty
                switch result {
                case .success:
                    self.lastSavedBot = title
                    Settings.defaultBot = title
                    self.showSettingsFeedback("已将默认目标 Bot 更新为「\(title)」并同步写入 config.json（自动路由兜底与 CLI / 旧入口使用）。", isError: false)
                case .failure(let error):
                    if let previousBot,
                       let prevIndex = BotCatalog.indexOfBot(named: previousBot, in: self.bots),
                       prevIndex < self.botPopup.numberOfItems {
                        self.botPopup.selectItem(at: prevIndex)
                    }
                    self.showSettingsFeedback("保存默认 Bot 失败：\(error.localizedDescription)", isError: true)
                }
            }
            if Thread.isMainThread {
                apply()
            } else {
                DispatchQueue.main.async(execute: apply)
            }
        }
    }

    @objc private func enterModeChanged() {
        let newChat = enterModeControl.selectedSegment == 0
        Settings.defaultNewChat = newChat
        let desc = newChat ? "Enter 新建（自动路由），⌘Enter 固定入口（跳过自动路由）" : "Enter 固定入口（跳过自动路由），⌘Enter 新建（自动路由）"
        showSettingsFeedback("已切换默认投递方式（下次打开面板生效）：\(desc)。", isError: false)
    }

    @objc private func autoAppShotSwitchChanged() {
        let enabled = autoAppShotSwitch.state == .on
        Settings.autoAppShot = enabled
        refreshStatusAndPermissions()
        showSettingsFeedback(
            enabled
                ? "已开启默认附带窗口截图（AppShot），有选字时一并附带强调。"
                : "已关闭默认窗口截图，无选字时将回退到手动框选截图。",
            isError: false
        )
    }

    @objc private func visionWindowTextSwitchChanged() {
        let enabled = visionWindowTextSwitch.state == .on
        Settings.useVisionWindowText = enabled
        showSettingsFeedback(
            enabled ? "已开启本机视觉模型补充窗口文字（后台可选，8 秒超时静默降级）。" : "已关闭本机视觉模型补充窗口文字。",
            isError: false
        )
    }

    @objc private func dockSwitchChanged() {
        let enabled = dockSwitch.state == .on
        Settings.showInDock = enabled
        onDockVisibilityChanged?(enabled)
        showSettingsFeedback(enabled ? "已开启 Dock 图标显示。" : "已隐藏 Dock 图标（菜单栏图标与\(Settings.triggerShortcutDisplay)照常运行）。", isError: false)
    }

    @objc private func launchSwitchChanged() {
        let enabled = launchSwitch.state == .on
        do {
            try launchAgentManager.setEnabled(enabled)
            showSettingsFeedback(enabled ? "已开启登录自动后台启动。" : "已关闭开机自动启动。", isError: false)
        } catch {
            launchSwitch.state = launchAgentManager.isEnabled ? .on : .off
            showSettingsFeedback("更新开机自启失败：\(error.localizedDescription)", isError: true)
        }
    }

    private func showSettingsFeedback(_ message: String, isError: Bool) {
        settingsFeedbackLabel.stringValue = message
        settingsFeedbackLabel.textColor = isError ? .systemRed : .secondaryLabelColor
        settingsFeedbackLabel.isHidden = false
    }

    @objc private func tryDispatchClicked() {
        if NSApp.activationPolicy() != .prohibited {
            window?.orderOut(nil)
        }
        onTryDispatch?()
    }

    @objc private func shotClicked() {
        if NSApp.activationPolicy() != .prohibited {
            window?.orderOut(nil)
        }
        onTriggerShot?()
    }

    @objc private func quitClicked() {
        onQuit?()
    }

    @objc private func refreshHistoryClicked() {
        refreshHistory()
    }

    @objc private func retryAllClicked() {
        performRetry(entryId: nil)
    }

    @objc private func retrySelectedClicked() {
        guard let entry = selectedHistoryEntry(), entry.isRetryable(now: Date()) else { return }
        performRetry(entryId: entry.id)
    }

    private func performRetry(entryId: String?) {
        guard !retrying else { return }
        retrying = true
        retryAllButton.isEnabled = false
        retrySelectedButton.isEnabled = false
        historyFeedbackLabel.stringValue = ""
        historyFeedbackLabel.isHidden = true
        historyStatsLabel.stringValue = entryId == nil ? "正在重发全部失败条目…" : "正在重发选中条目…"

        retryHandler(entryId) { [weak self] outcome in
            let finishOnMain = {
                guard let self else { return }
                self.retrying = false
                if outcome.timedOut {
                    self.historyFeedbackLabel.stringValue = "重发超时：\(outcome.message)"
                    self.historyFeedbackLabel.textColor = .systemOrange
                    self.historyFeedbackLabel.isHidden = false
                } else if outcome.code != 0 {
                    let detail = outcome.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                    let reason = detail.isEmpty ? outcome.message : detail
                    self.historyFeedbackLabel.stringValue = "重发失败（部分或全部未送出）：\(reason)"
                    self.historyFeedbackLabel.textColor = .systemRed
                    self.historyFeedbackLabel.isHidden = false
                } else {
                    self.historyFeedbackLabel.stringValue = ""
                    self.historyFeedbackLabel.isHidden = true
                }
                self.refreshHistory()
            }
            if Thread.isMainThread {
                finishOnMain()
            } else {
                DispatchQueue.main.async(execute: finishOnMain)
            }
        }
    }

    @objc private func revealOutboxClicked() {
        guard NSApp.activationPolicy() != .prohibited else { return }
        let dir = historyStore.directory
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        NSWorkspace.shared.activateFileViewerSelecting([dir])
    }

    // MARK: NSTableViewDataSource & NSTableViewDelegate

    func numberOfRows(in tableView: NSTableView) -> Int {
        historyEntries.count
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard row >= 0, row < historyEntries.count, let colId = tableColumn?.identifier else { return nil }
        let entry = historyEntries[row]
        let cellId = NSUserInterfaceItemIdentifier("cell-\(colId.rawValue)")
        let cell: NSTableCellView
        if let reused = tableView.makeView(withIdentifier: cellId, owner: self) as? NSTableCellView {
            cell = reused
        } else {
            cell = NSTableCellView()
            cell.identifier = cellId
            let tf = NSTextField(labelWithString: "")
            tf.lineBreakMode = .byTruncatingTail
            tf.font = NSFont.systemFont(ofSize: 12)
            tf.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(tf)
            cell.textField = tf
            NSLayoutConstraint.activate([
                tf.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 4),
                tf.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -4),
                tf.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            ])
        }

        switch colId.rawValue {
        case "status":
            cell.textField?.stringValue = entry.status.badgeText
            switch entry.status {
            case .sent: cell.textField?.textColor = .labelColor
            case .failed: cell.textField?.textColor = .systemRed
            case .pending: cell.textField?.textColor = .systemOrange
            case .unknown: cell.textField?.textColor = .secondaryLabelColor
            }
        case "time":
            cell.textField?.stringValue = entry.formattedTime
            cell.textField?.textColor = .secondaryLabelColor
        case "target":
            cell.textField?.stringValue = entry.targetAndModeDisplay
            cell.textField?.textColor = .labelColor
        case "summary":
            cell.textField?.stringValue = entry.summary
            cell.textField?.textColor = .labelColor
        default:
            cell.textField?.stringValue = ""
        }
        return cell
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        updateDetailPane()
    }

    private func selectedHistoryEntry() -> HistoryEntry? {
        let row = historyTableView.selectedRow
        guard row >= 0, row < historyEntries.count else { return nil }
        return historyEntries[row]
    }

    private func updateDetailPane() {
        guard let entry = selectedHistoryEntry() else {
            detailHeaderLabel.stringValue = historyEntries.isEmpty ? "暂无历史记录" : "选择一条记录查看详情"
            retrySelectedButton.isHidden = true
            detailTextView.string = ""
            return
        }

        detailHeaderLabel.stringValue = "\(entry.status.badgeText) · \(entry.targetAndModeDisplay) · \(entry.formattedTime)"
        let canRetry = entry.isRetryable(now: Date())
        retrySelectedButton.isHidden = !canRetry
        retrySelectedButton.isEnabled = canRetry && !retrying

        var lines: [String] = []
        lines.append("记录 ID：\(entry.id)")
        lines.append("状态：\(entry.status.badgeText)（尝试 \(entry.attempts) 次）")
        lines.append("时间：\(entry.createdAtRaw.isEmpty ? "—" : entry.createdAtRaw)")
        lines.append("目标 Bot：\(entry.bot)（\(entry.modeDisplay)）")
        if !entry.source.isEmpty {
            lines.append("来源：\(entry.source)")
        }
        if let chatId = entry.chatId {
            lines.append("会话 ID：\(chatId)")
        }
        if let messageId = entry.messageId {
            lines.append("消息 ID：\(messageId)")
        }
        if let error = entry.error {
            lines.append("失败原因：\(error)")
        }
        lines.append("")
        lines.append("——— 正文 ———")
        lines.append(entry.body.isEmpty ? "（无正文）" : entry.body)
        detailTextView.string = lines.joined(separator: "\n")
    }
}
