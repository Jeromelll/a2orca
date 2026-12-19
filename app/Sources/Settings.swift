import AppKit

/// App 元信息（版本号与 Bundle ID）。
enum AppInfo {
    /// 直接跑裸二进制（没在 .app 里）时没有 Info.plist，退回 dev。
    static var version: String {
        (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "dev"
    }

    static let bundleIdentifier = "com.onorca.entry"
}

/// 线程安全缓存当前进程是否处于 `.prohibited` 离屏测试模式，
/// 确保主线程与任意后台线程里的截屏/通知护栏全部生效，绝不在测试进程里调真实 screencapture / osascript。
enum AppProcessGuard {
    private static let lock = NSLock()
    private static var cachedProhibited = false

    static var isProhibited: Bool {
        if Thread.isMainThread {
            let value = NSApp.activationPolicy() == .prohibited
            lock.lock()
            cachedProhibited = value
            lock.unlock()
            return value
        }
        lock.lock()
        defer { lock.unlock() }
        return cachedProhibited
    }

    static func markProhibited(_ value: Bool = true) {
        lock.lock()
        cachedProhibited = value
        lock.unlock()
    }
}

/// App 激活策略：全局热键/双击 ⌥ 从外部 App 唤起浮动派活面板或框选遮罩时，
/// 必须强制激活（`ignoringOtherApps: true`）。
/// macOS 14–26 的无参 `NSApp.activate()` 是协作式激活，外部前台 App（Chrome/Cursor/Orca 等）
/// 未主动调用 `yieldActivation` 时会被系统忽略，导致面板浮在最前却拿不到键盘焦点、用户必须多点一次输入框。
/// （由于弹面板前已先对可见控制台调用 `orderOut(nil)`，强制激活绝不会把控制台大窗口拽到前景。）
enum AppActivationMode: Equatable {
    case ignoringOtherApps
}

enum AppActivation {
    static let mode: AppActivationMode = .ignoringOtherApps

    static func activateCurrentApp() {
        guard !AppProcessGuard.isProhibited else { return }
        NSApp.activate(ignoringOtherApps: true)
    }
}

/// 弹出浮动面板或框选遮罩前，若控制台主窗口正处于可见态，先将其 `orderOut` 隐藏，
/// 避免 Dock 模式下激活本 App 时把后台控制台大窗口一并拽到前景遮挡用户当前 App。
enum TransientOverlayPolicy {
    @discardableResult
    static func hideDashboardIfVisible(isVisible: Bool, orderOut: () -> Void) -> Bool {
        guard isVisible else { return false }
        orderOut()
        return true
    }
}

/// 追踪最近激活的非本 App 外部前台应用，供控制台点击「试着派活 / 框选截图」关闭后归还焦点。
/// 自动过滤已退出（`isTerminated`）的应用，避免把焦点归还给失效句柄。
struct ExternalAppTracker<App> {
    private(set) var lastExternalApp: App?
    private let isSelf: (App) -> Bool
    private let isTerminated: (App) -> Bool

    init(
        isSelf: @escaping (App) -> Bool,
        isTerminated: @escaping (App) -> Bool = { _ in false }
    ) {
        self.isSelf = isSelf
        self.isTerminated = isTerminated
    }

    mutating func recordActivated(_ app: App?) {
        guard let app, !isSelf(app), !isTerminated(app) else { return }
        lastExternalApp = app
    }

    /// 前台已是活跃的外部 App 时直接用它；前台是本 App 自身时回退到最近记录且仍存活的外部 App。
    func resolveTargetApp(frontmost: App?) -> App? {
        if let frontmost, !isSelf(frontmost), !isTerminated(frontmost) {
            return frontmost
        }
        if let lastExternalApp, !isTerminated(lastExternalApp) {
            return lastExternalApp
        }
        return nil
    }
}

/// 单实例启动策略：避免 LaunchAgent 与手动运行同时拉起双进程。
enum SingleInstanceAction: Equatable {
    case continueLaunch
    case notifyExistingAndExit
    case exitSilently
}

enum SingleInstancePolicy {
    static func decide(hasOtherRunningInstance: Bool, launchInBackground: Bool) -> SingleInstanceAction {
        guard hasOtherRunningInstance else { return .continueLaunch }
        return launchInBackground ? .exitSilently : .notifyExistingAndExit
    }
}

/// 用户设置（支持注入独立 `UserDefaults`，测试绝不污染真实偏好域）。
enum Settings {
    static var storage: UserDefaults = .standard

    /// 首启引导/控制台是否已经出现过。
    static var didOnboard: Bool {
        get { storage.bool(forKey: "didOnboard") }
        set { storage.set(newValue, forKey: "didOnboard") }
    }

    /// 是否在 Dock 显示图标（3.0.0 起默认 false，由 Orca 插件接管入口；用户已设过值的保持用户偏好，也可随时切换并即时生效）。
    static var showInDock: Bool {
        get {
            if let existing = storage.object(forKey: "showInDock") as? Bool {
                return existing
            }
            return false
        }
        set {
            storage.set(newValue, forKey: "showInDock")
        }
    }

    /// 双击 ⌥ 时是否默认自动附带当前前台窗口截图（AppShot，默认 true）。
    /// 开启后每次双击 ⌥ 自动附带窗口截图 + 可选选中文字（重点强调）；
    /// 关闭后回退到「有选字发文字、无选字进手动框选截图」。
    static var autoAppShot: Bool {
        get {
            if let existing = storage.object(forKey: "autoAppShot") as? Bool {
                return existing
            }
            return true
        }
        set {
            storage.set(newValue, forKey: "autoAppShot")
        }
    }

    /// 面板内按 Enter（或主发送按钮）时的默认投递方式：
    /// - true（默认）：新建独立会话（自动路由；⌘Enter 走固定入口，跳过自动路由）；
    /// - false：复用固定入口会话（跳过自动路由；⌘Enter 新建独立会话，自动路由）。
    static var defaultNewChat: Bool {
        get {
            if let existing = storage.object(forKey: "defaultNewChat") as? Bool {
                return existing
            }
            return true
        }
        set {
            storage.set(newValue, forKey: "defaultNewChat")
        }
    }

    /// 唤起快捷键：默认双击 ⌥（"double-option"）；双击修饰键存 "double-option" / "double-command" /
    /// "double-control" / "double-shift"，组合键存 HotKeySpec 规范写法（如 "⌥⌘Space"、"F6"）。
    /// 缺失该键的旧偏好与非法值一律回退默认双击 ⌥。
    static var triggerShortcut: String {
        get {
            let raw = storage.string(forKey: "triggerShortcut")
            return TriggerShortcut.parse(raw)?.storageValue ?? TriggerShortcut.defaultShortcut.storageValue
        }
        set {
            let canonical = TriggerShortcut.parse(newValue)?.storageValue
                ?? TriggerShortcut.defaultShortcut.storageValue
            storage.set(canonical, forKey: "triggerShortcut")
        }
    }

    /// 当前持久化的唤起快捷键（已解析、非法值已回退默认）。
    static var triggerShortcutResolved: TriggerShortcut {
        TriggerShortcut.parse(storage.string(forKey: "triggerShortcut")) ?? .defaultShortcut
    }

    /// 当前唤起快捷键的展示名（如「双击 ⌥」或「⌥⌘Space」）。
    static var triggerShortcutDisplay: String {
        triggerShortcutResolved.displayText
    }

    /// 纯判定：缺失或非法值回退默认 double-option。
    static func resolveTriggerShortcut(_ raw: String?) -> TriggerShortcut {
        TriggerShortcut.resolve(raw)
    }

    /// 可选：用本机 Magpie 网关视觉模型补充窗口文字（默认关闭，推荐默认关）。
    /// 环境变量 `A2ORCA_VISION_WINDOW_TEXT=1/false` 优先于 UserDefaults，`A2ORCA_VISION_MODEL` 可指定模型。
    static var useVisionWindowText: Bool {
        get {
            let env = ProcessInfo.processInfo.environment
            if let raw = env["A2ORCA_VISION_WINDOW_TEXT"] {
                if let parsed = parseVisionEnv(raw) { return parsed }
            }
            return storage.bool(forKey: "visionWindowText")
        }
        set {
            storage.set(newValue, forKey: "visionWindowText")
        }
    }

    static func parseVisionEnv(_ raw: String?) -> Bool? {
        guard let raw else { return nil }
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "1", "true", "yes", "on":
            return true
        case "0", "false", "no", "off":
            return false
        default:
            return nil
        }
    }

    /// 纯判定：环境变量显式值 > 已存设置（默认 false）。
    static func visionEnabled(envValue: String?, stored: Bool) -> Bool {
        if let parsed = parseVisionEnv(envValue) { return parsed }
        return stored
    }

    /// 兼容旧版的偏好默认 bot；新版本以桥 config.json 的 targetBot 为主。
    /// 该值作为默认目标 Bot 的旧版兼容候选，参与自动路由兜底与 CLI / 旧入口的默认 Bot 解析。
    static var defaultBot: String? {
        get {
            guard let value = storage.string(forKey: "targetBot") else { return nil }
            let trimmed = BotCatalog.trimBotName(value)
            return trimmed.isEmpty ? nil : trimmed
        }
        set {
            if let newValue, !newValue.isEmpty {
                storage.set(newValue, forKey: "targetBot")
            } else {
                storage.removeObject(forKey: "targetBot")
            }
        }
    }

    /// 控制台/插件「默认目标 Bot」下拉选中的 bot：配置 targetBot 有效时优先
    /// → 存在名为「主」的 Bot 时兼容用它 → 列表第一个；列表为空返回空字符串。
    /// 它就是自动路由未命中专职 Bot 时的兜底 Bot，同时兼容 CLI / 旧入口。
    static func initialBot(bots: [BotInfo], configured: String?) -> String {
        BotCatalog.resolveDefaultBot(bots: bots, configured: configured)
    }
}

/// 文本量高用。预览框「最多 8 行，超出可滚」靠它算固定高度。
enum TextMetrics {
    static func height(
        _ text: String,
        width: CGFloat,
        font: NSFont,
        maxLines: Int
    ) -> CGFloat {
        // NSTextView 的 textContainerInset 是上下各 4。
        let inset: CGFloat = 8
        let lineHeight = ceil(font.ascender - font.descender + font.leading)
        let cap = lineHeight * CGFloat(max(1, maxLines)) + inset

        let storage = NSTextStorage(string: text.isEmpty ? " " : text, attributes: [.font: font])
        let layoutManager = NSLayoutManager()
        let container = NSTextContainer(size: CGSize(width: max(1, width), height: CGFloat.greatestFiniteMagnitude))
        container.lineFragmentPadding = 4
        layoutManager.addTextContainer(container)
        storage.addLayoutManager(layoutManager)
        layoutManager.ensureLayout(for: container)

        let used = layoutManager.usedRect(for: container).height + inset
        return min(max(used, lineHeight + inset), cap)
    }
}
