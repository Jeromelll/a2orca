import AppKit
import Carbon.HIToolbox

/// 可双击的修饰键（左、右键都识别）。
enum DoubleTapModifier: String, CaseIterable, Equatable {
    case option = "double-option"
    case command = "double-command"
    case control = "double-control"
    case shift = "double-shift"

    static let leftOptionKeyCode: UInt16 = 58
    static let rightOptionKeyCode: UInt16 = 61

    var flag: NSEvent.ModifierFlags {
        switch self {
        case .option: return .option
        case .command: return .command
        case .control: return .control
        case .shift: return .shift
        }
    }

    var carbonModifier: UInt32 {
        switch self {
        case .option: return UInt32(optionKey)
        case .command: return UInt32(cmdKey)
        case .control: return UInt32(controlKey)
        case .shift: return UInt32(shiftKey)
        }
    }

    var leftKeyCode: UInt16 {
        switch self {
        case .option: return DoubleTapModifier.leftOptionKeyCode
        case .command: return 55
        case .control: return 59
        case .shift: return 56
        }
    }

    var rightKeyCode: UInt16 {
        switch self {
        case .option: return DoubleTapModifier.rightOptionKeyCode
        case .command: return 54
        case .control: return 62
        case .shift: return 60
        }
    }

    func matches(keyCode: UInt16) -> Bool {
        keyCode == leftKeyCode || keyCode == rightKeyCode
    }

    /// 双击目标修饰键期间，任何其他实质修饰键（含 fn）都会重置状态机。
    var forbiddenFlags: NSEvent.ModifierFlags {
        var flags: NSEvent.ModifierFlags = [.function]
        for other in DoubleTapModifier.allCases where other != self {
            flags.insert(other.flag)
        }
        return flags
    }

    var symbol: String {
        switch self {
        case .option: return "⌥"
        case .command: return "⌘"
        case .control: return "⌃"
        case .shift: return "⇧"
        }
    }

    /// 面向界面与提示的展示名，例如「双击 ⌥」。
    var displayText: String { "双击 \(symbol)" }

    /// 面向中文说明的详细名称，例如「双击 ⌥（左或右 Option）」。
    var detailedDisplayText: String {
        switch self {
        case .option: return "双击 ⌥（左或右 Option）"
        case .command: return "双击 ⌘（左或右 Command）"
        case .control: return "双击 ⌃（左或右 Control）"
        case .shift: return "双击 ⇧（左或右 Shift）"
        }
    }
}

/// 唤起快捷键：双击修饰键或 Carbon 组合键（规范写法如「⌥⌘Space」「F6」）。
enum TriggerShortcut: Equatable {
    case doubleModifier(DoubleTapModifier)
    case hotKey(HotKeySpec)

    static let defaultShortcut: TriggerShortcut = .doubleModifier(.option)

    var doubleModifier: DoubleTapModifier? {
        if case .doubleModifier(let modifier) = self { return modifier }
        return nil
    }

    var isDoubleModifier: Bool { doubleModifier != nil }

    var storageValue: String {
        switch self {
        case .doubleModifier(let modifier):
            return modifier.rawValue
        case .hotKey(let spec):
            return HotKeySpec.format(spec)
        }
    }

    var displayText: String {
        switch self {
        case .doubleModifier(let modifier):
            return modifier.displayText
        case .hotKey(let spec):
            return HotKeySpec.format(spec)
        }
    }

    var detailedDisplayText: String {
        switch self {
        case .doubleModifier(let modifier):
            return modifier.detailedDisplayText
        case .hotKey(let spec):
            return HotKeySpec.format(spec)
        }
    }

    var requiresAccessibility: Bool { isDoubleModifier }

    /// macOS 系统占用的常用组合（Carbon 键码 + 修饰键）。这些组合即使 Carbon 注册成功，
    /// 也会被系统 symbolic hotkey 抢先消费，必须拦截并提示用户换一个。
    static let systemReservedShortcuts: [(spec: HotKeySpec, reason: String)] = [
        (HotKeySpec(keyCode: UInt32(kVK_Space), carbonModifiers: UInt32(optionKey) | UInt32(cmdKey)), "Finder 搜索窗口（⌥⌘Space）"),
        (HotKeySpec(keyCode: UInt32(kVK_Space), carbonModifiers: UInt32(cmdKey)), "Spotlight 聚焦搜索（⌘Space）"),
        (HotKeySpec(keyCode: UInt32(kVK_Space), carbonModifiers: UInt32(controlKey) | UInt32(cmdKey)), "表情与符号（⌃⌘Space）"),
        (HotKeySpec(keyCode: UInt32(kVK_Space), carbonModifiers: UInt32(controlKey)), "输入法切换（⌃Space）"),
        (HotKeySpec(keyCode: UInt32(kVK_Space), carbonModifiers: UInt32(controlKey) | UInt32(optionKey)), "输入法切换（⌃⌥Space）"),
        (HotKeySpec(keyCode: UInt32(kVK_Tab), carbonModifiers: UInt32(cmdKey)), "切换应用（⌘Tab）"),
        (HotKeySpec(keyCode: UInt32(kVK_Tab), carbonModifiers: UInt32(shiftKey) | UInt32(cmdKey)), "切换应用（⇧⌘Tab）"),
        (HotKeySpec(keyCode: UInt32(kVK_ANSI_3), carbonModifiers: UInt32(shiftKey) | UInt32(cmdKey)), "系统截图（⇧⌘3）"),
        (HotKeySpec(keyCode: UInt32(kVK_ANSI_4), carbonModifiers: UInt32(shiftKey) | UInt32(cmdKey)), "系统截图（⇧⌘4）"),
        (HotKeySpec(keyCode: UInt32(kVK_ANSI_5), carbonModifiers: UInt32(shiftKey) | UInt32(cmdKey)), "系统截图（⇧⌘5）"),
        (HotKeySpec(keyCode: UInt32(kVK_Escape), carbonModifiers: UInt32(optionKey) | UInt32(cmdKey)), "强制退出（⌥⌘Esc）"),
        (HotKeySpec(keyCode: UInt32(kVK_ANSI_Q), carbonModifiers: UInt32(controlKey) | UInt32(cmdKey)), "锁定屏幕（⌃⌘Q）"),
        (HotKeySpec(keyCode: UInt32(kVK_ANSI_Q), carbonModifiers: UInt32(shiftKey) | UInt32(cmdKey)), "注销（⇧⌘Q）"),
        (HotKeySpec(keyCode: UInt32(kVK_ANSI_D), carbonModifiers: UInt32(optionKey) | UInt32(cmdKey)), "显示/隐藏程序坞（⌥⌘D）"),
    ]

    static func systemReservedReason(for spec: HotKeySpec) -> String? {
        systemReservedShortcuts.first { $0.spec == spec }?.reason
    }

    /// 组合键至少带一个修饰键，或是不带修饰键的 F1–F12，避免抢占普通打字；同时拦截系统占用组合。
    static func isAllowedHotKey(_ spec: HotKeySpec) -> Bool {
        guard systemReservedReason(for: spec) == nil else { return false }
        if spec.carbonModifiers != 0 { return true }
        return HotKeySpec.isFunctionKey(spec)
    }

    /// 返回给用户/CLI 的具体校验错误；合法时返回 nil。
    static func validationError(for raw: String?) -> String? {
        guard let raw else { return "非法唤起快捷键：（空）；支持 double-option / double-command / double-control / double-shift，或组合键如 ⌥⌘J、F6" }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "非法唤起快捷键：（空）；支持 double-option / double-command / double-control / double-shift，或组合键如 ⌥⌘J、F6" }
        if DoubleTapModifier(rawValue: trimmed.lowercased()) != nil { return nil }
        guard let spec = HotKeySpec.parse(trimmed) else {
            return "非法唤起快捷键：\(raw)；支持 double-option / double-command / double-control / double-shift，或组合键如 ⌥⌘J、F6"
        }
        if let reason = systemReservedReason(for: spec) {
            return "唤起快捷键 \(spec.display) 已被 macOS 系统占用（\(reason)），请换一个组合，原快捷键保持不变。"
        }
        guard isAllowedHotKey(spec) else {
            return "非法唤起快捷键：\(raw)；组合键需带修饰键，或使用 F1–F12"
        }
        return nil
    }


    /// 解析配置值；支持双击修饰键存储值（double-option 等）与 HotKeySpec 写法。
    static func parse(_ raw: String?) -> TriggerShortcut? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let modifier = DoubleTapModifier(rawValue: trimmed.lowercased()) {
            return .doubleModifier(modifier)
        }
        guard let spec = HotKeySpec.parse(trimmed), isAllowedHotKey(spec) else { return nil }
        return .hotKey(spec)
    }

    /// 非法值或缺失值统一回退默认双击 ⌥。
    static func resolve(_ raw: String?) -> TriggerShortcut {
        parse(raw) ?? defaultShortcut
    }

    /// 预设避开 macOS 系统占用组合（⌥⌘Space 已由系统 Finder 搜索占用，不再列入）。
    static let comboPresets: [String] = ["⌥⌘J", "⌥⌘O", "⌃⌥O", "F6", "F7", "⌥⇧⌘S"]
}

enum TriggerShortcutRegistrationState: String, Equatable {
    case active
    case conflict
    case error
    case inactive
}

/// 当前快捷键注册状态（供 Helper 状态文件、CLI 与 Orca 面板共用）。
struct TriggerShortcutStatus: Equatable {
    let shortcut: TriggerShortcut
    let state: TriggerShortcutRegistrationState
    let message: String

    var isActive: Bool { state == .active }
    var rawState: String { state.rawValue }

    static func active(_ shortcut: TriggerShortcut, message: String? = nil) -> TriggerShortcutStatus {
        TriggerShortcutStatus(
            shortcut: shortcut,
            state: .active,
            message: message ?? "\(shortcut.displayText) 已生效。"
        )
    }

    static func inactive(_ shortcut: TriggerShortcut, message: String) -> TriggerShortcutStatus {
        TriggerShortcutStatus(shortcut: shortcut, state: .inactive, message: message)
    }

    static func conflict(_ shortcut: TriggerShortcut, message: String) -> TriggerShortcutStatus {
        TriggerShortcutStatus(shortcut: shortcut, state: .conflict, message: message)
    }

    static func error(_ shortcut: TriggerShortcut, message: String) -> TriggerShortcutStatus {
        TriggerShortcutStatus(shortcut: shortcut, state: .error, message: message)
    }

    /// 把 Carbon 注册结果映射为带中文提示的状态（纯逻辑，便于单测）。
    static func fromHotKeyRegistration(spec: HotKeySpec, result: HotKeyRegistrationResult) -> TriggerShortcutStatus {
        let shortcut = TriggerShortcut.hotKey(spec)
        let display = shortcut.displayText
        switch result {
        case .registered:
            return .active(shortcut, message: "\(display) 已生效（Carbon 全局热键，无需辅助功能权限）。")
        case .conflict(let status):
            return .conflict(
                shortcut,
                message: "\(display) 已被其他程序或 macOS 系统快捷键占用（status=\(status)），请换一个快捷键；已保留上一个可用快捷键。"
            )
        case .handlerInstallFailed(let status):
            return .error(
                shortcut,
                message: "\(display) 热键事件处理器安装失败（status=\(status)）。"
            )
        case .failed(let status):
            return .error(shortcut, message: "\(display) 注册失败（status=\(status)）。")
        }
    }

    static func forDoubleModifier(_ modifier: DoubleTapModifier, accessibilityTrusted: Bool) -> TriggerShortcutStatus {
        let shortcut = TriggerShortcut.doubleModifier(modifier)
        if accessibilityTrusted {
            return .active(shortcut, message: "\(shortcut.displayText) 已生效（需要辅助功能权限，已授权）。")
        }
        return .error(
            shortcut,
            message: "\(modifier.displayText) 需要辅助功能权限：请到「系统设置 → 隐私与安全性 → 辅助功能」授权 A2Orca，或改用不需要辅助功能权限的组合键。"
        )
    }

    /// 组合键作为主快捷键时，同时保留双击 ⌥ 作为备用触发（组合键原行为不变）。
    static func forHotKeyWithDoubleOption(
        spec: HotKeySpec,
        result: HotKeyRegistrationResult,
        accessibilityTrusted: Bool
    ) -> TriggerShortcutStatus {
        let base = fromHotKeyRegistration(spec: spec, result: result)
        guard base.state == .active else { return base }
        let shortcut = TriggerShortcut.hotKey(spec)
        let doubleOptionNote = accessibilityTrusted
            ? "同时启用双击 ⌥ 备用触发（已授辅助功能权限）。"
            : "双击 ⌥ 备用触发需辅助功能权限（当前未授权）。"
        return .active(shortcut, message: "\(spec.display) 已生效（Carbon 全局热键）；\(doubleOptionNote)")
    }
}

/// 快捷键切换结果：失败时若上一个快捷键仍可用，会回退并保留它。
struct ShortcutSwitchOutcome: Equatable {
    let requested: TriggerShortcut
    let active: TriggerShortcut
    let status: TriggerShortcutStatus
    let reverted: Bool
    let succeeded: Bool
}

/// 录制窗口把 NSEvent 转换为 HotKeySpec 的纯逻辑。
enum ShortcutRecorderMapping {
    static func carbonModifiers(from flags: NSEvent.ModifierFlags) -> UInt32 {
        var mods: UInt32 = 0
        if flags.contains(.control) { mods |= UInt32(controlKey) }
        if flags.contains(.option) { mods |= UInt32(optionKey) }
        if flags.contains(.shift) { mods |= UInt32(shiftKey) }
        if flags.contains(.command) { mods |= UInt32(cmdKey) }
        return mods
    }

    static func rawHotKeySpec(keyCode: UInt16, modifierFlags: NSEvent.ModifierFlags) -> HotKeySpec? {
        guard HotKeySpec.keyName(forKeyCode: keyCode) != nil else { return nil }
        return HotKeySpec(
            keyCode: UInt32(keyCode),
            carbonModifiers: carbonModifiers(from: modifierFlags)
        )
    }

    static func hotKeySpec(keyCode: UInt16, modifierFlags: NSEvent.ModifierFlags) -> HotKeySpec? {
        guard let spec = rawHotKeySpec(keyCode: keyCode, modifierFlags: modifierFlags) else { return nil }
        return TriggerShortcut.isAllowedHotKey(spec) ? spec : nil
    }
}

/// 录制浮窗一次按键处理结果（纯决策 + 回调副作用，供离屏测试覆盖录制浮窗逻辑）。
enum ShortcutRecorderKeyResult: Equatable {
    case cancelled
    case recorded(HotKeySpec)
    case rejected(String)
}

/// 原生浮动录制浮窗：用户在 Orca 面板点「直接按下录制」后弹出，直接按下组合键即保存。
final class ShortcutRecorderController: NSObject, NSWindowDelegate {
    private var panel: NSPanel?
    private var keyMonitor: Any?
    private var messageLabel: NSTextField?
    private(set) var lastMessage: String = ""
    private let onRecorded: (HotKeySpec) -> String?
    private let onCancel: () -> Void

    var testMessageText: String { lastMessage }

    init(
        onRecorded: @escaping (HotKeySpec) -> String?,
        onCancel: @escaping () -> Void
    ) {
        self.onRecorded = onRecorded
        self.onCancel = onCancel
        super.init()
    }

    deinit {
        close()
    }

    func show() {
        guard NSApp.activationPolicy() != .prohibited else {
            onCancel()
            return
        }
        close()

        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 380, height: 150),
            styleMask: [.titled, .closable, .utilityWindow],
            backing: .buffered,
            defer: false
        )
        panel.title = "录制唤起快捷键"
        panel.level = .floating
        panel.isReleasedWhenClosed = false
        panel.becomesKeyOnlyIfNeeded = false
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        let title = NSTextField(labelWithString: "请直接按下新的组合键")
        title.font = NSFont.systemFont(ofSize: 15, weight: .semibold)
        title.alignment = .center

        let hint = NSTextField(wrappingLabelWithString: "例如 ⌥⌘J 或 F6；按 Esc 取消。组合键走 Carbon 全局热键，不需要辅助功能权限；系统占用组合（如 ⌥⌘Space、⌘Space）会被拦截。")
        hint.font = NSFont.systemFont(ofSize: 12)
        hint.textColor = .secondaryLabelColor
        hint.alignment = .center

        let message = NSTextField(wrappingLabelWithString: "")
        message.font = NSFont.systemFont(ofSize: 11.5)
        message.textColor = .systemRed
        message.alignment = .center
        messageLabel = message

        let stack = NSStackView(views: [title, hint, message])
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false

        let content = NSView()
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 18),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -18),
            stack.topAnchor.constraint(equalTo: content.topAnchor, constant: 18),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: content.bottomAnchor, constant: -14),
        ])
        panel.contentView = content
        panel.delegate = self
        panel.center()

        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown]) { [weak self] event in
            guard let self else { return event }
            _ = self.handleRecordingKey(keyCode: event.keyCode, modifierFlags: event.modifierFlags)
            return nil
        }

        self.panel = panel
        AppActivation.activateCurrentApp()
        panel.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        if keyMonitor != nil {
            onCancel()
        }
        cleanupMonitor()
        panel = nil
    }

    func close() {
        cleanupMonitor()
        panel?.delegate = nil
        panel?.orderOut(nil)
        panel?.close()
        panel = nil
    }

    private func cleanupMonitor() {
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
            self.keyMonitor = nil
        }
    }

    /// 录制浮窗的按键处理（Esc 取消 / 合法组合键回调保存 / 系统占用与非法键提示且保持浮窗打开）。
    @discardableResult
    func handleRecordingKey(keyCode: UInt16, modifierFlags: NSEvent.ModifierFlags) -> ShortcutRecorderKeyResult {
        let plainEscape = keyCode == 53
            && modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty
        if plainEscape {
            finishCancel()
            return .cancelled
        }
        guard let raw = ShortcutRecorderMapping.rawHotKeySpec(keyCode: keyCode, modifierFlags: modifierFlags) else {
            let message = "不支持的按键：请按带修饰键的组合键（如 ⌥⌘J）或 F1–F12。"
            showMessage(message)
            return .rejected(message)
        }
        if let reason = TriggerShortcut.systemReservedReason(for: raw) {
            let message = "唤起快捷键 \(raw.display) 已被 macOS 系统占用（\(reason)），请换一个组合。"
            showMessage(message)
            return .rejected(message)
        }
        guard TriggerShortcut.isAllowedHotKey(raw) else {
            let message = "不支持的按键：请按带修饰键的组合键（如 ⌥⌘J）或 F1–F12。"
            showMessage(message)
            return .rejected(message)
        }
        if let error = onRecorded(raw), !error.isEmpty {
            showMessage(error)
            return .rejected(error)
        }
        let callback = onCancel
        close()
        callback()
        return .recorded(raw)
    }

    private func finishCancel() {
        let callback = onCancel
        close()
        callback()
    }

    private func showMessage(_ text: String) {
        lastMessage = text
        messageLabel?.stringValue = text
    }
}

/// 统一的唤起快捷键监听器：双击修饰键走 NSEvent 监听，组合键走 Carbon HotKeyCenter；
/// 组合键作为主快捷键时同时启用双击 ⌥ 作为备用触发（Option+P 与双击 Option 都可用）；
/// 支持运行中即时切换，并在新快捷键冲突/失败时回退到上一个可用快捷键。
final class ShortcutTriggerMonitor {
    static let hotKeyID: UInt32 = 1

    private let isBlocked: () -> Bool
    private let onTrigger: (TextTriggerSource) -> Void
    private let isAccessibilityTrusted: () -> Bool
    private let onStatusChanged: ((TriggerShortcutStatus) -> Void)?
    private let registerHotKey: (UInt32, HotKeySpec, @escaping () -> Void) -> HotKeyRegistrationResult
    private let unregisterHotKey: (UInt32) -> Void
    private let canInstallEventMonitors: () -> Bool
    private let permissionPollingEnabled: Bool

    private var detector = DoubleTapModifierDetector(modifier: .option)
    private var globalMonitor: Any?
    private var localMonitor: Any?
    private var permissionTimer: Timer?
    private var lastKnownTrusted = false

    private(set) var activeShortcut: TriggerShortcut = .defaultShortcut
    /// 当前双击修饰键 detector 实际监听的目标修饰键（测试用于核对 activeShortcut 与内部监听一致）。
    var activeDetectorModifier: DoubleTapModifier { detector.modifier }
    private(set) var status: TriggerShortcutStatus = .inactive(
        .defaultShortcut,
        message: "唤起快捷键尚未初始化。"
    )

    private static let eventMask: NSEvent.EventTypeMask = [
        .flagsChanged,
        .keyDown,
        .leftMouseDown,
        .rightMouseDown,
        .otherMouseDown,
    ]

    init(
        isBlocked: @escaping () -> Bool,
        onTrigger: @escaping (TextTriggerSource) -> Void,
        isAccessibilityTrusted: @escaping () -> Bool = { Permissions.accessibilityTrusted },
        onStatusChanged: ((TriggerShortcutStatus) -> Void)? = nil,
        registerHotKey: @escaping (UInt32, HotKeySpec, @escaping () -> Void) -> HotKeyRegistrationResult = { id, spec, action in
            HotKeyCenter.shared.registerDetailed(id: id, spec: spec, action: action)
        },
        unregisterHotKey: @escaping (UInt32) -> Void = { id in
            HotKeyCenter.shared.unregister(id: id)
        },
        canInstallEventMonitors: @escaping () -> Bool = {
            NSApp.activationPolicy() != .prohibited
        },
        permissionPollingEnabled: Bool = true
    ) {
        self.isBlocked = isBlocked
        self.onTrigger = onTrigger
        self.isAccessibilityTrusted = isAccessibilityTrusted
        self.onStatusChanged = onStatusChanged
        self.registerHotKey = registerHotKey
        self.unregisterHotKey = unregisterHotKey
        self.canInstallEventMonitors = canInstallEventMonitors
        self.permissionPollingEnabled = permissionPollingEnabled
    }

    deinit {
        stop()
    }

    func start(shortcut: TriggerShortcut) -> ShortcutSwitchOutcome {
        let result = apply(shortcut)
        if result.state == .active {
            activeShortcut = shortcut
            status = result
            notifyStatusChanged()
            return ShortcutSwitchOutcome(
                requested: shortcut,
                active: shortcut,
                status: result,
                reverted: false,
                succeeded: true
            )
        }
        if shortcut != .defaultShortcut {
            let fallback = apply(.defaultShortcut)
            if fallback.state == .active {
                activeShortcut = .defaultShortcut
                let failure = TriggerShortcutStatus(
                    shortcut: .defaultShortcut,
                    state: result.state,
                    message: "\(result.message) 已回退到默认快捷键：\(TriggerShortcut.defaultShortcut.displayText)。"
                )
                status = failure
                notifyStatusChanged()
                return ShortcutSwitchOutcome(
                    requested: shortcut,
                    active: .defaultShortcut,
                    status: failure,
                    reverted: true,
                    succeeded: false
                )
            }
            // 回退也失败：apply(.defaultShortcut) 已把监听器切到默认双击修饰键（或至少尝试安装默认监听），
            // activeShortcut 与 status 必须跟实际安装的监听保持一致，不能仍指向失败的请求快捷键。
            activeShortcut = .defaultShortcut
            let failure = TriggerShortcutStatus(
                shortcut: .defaultShortcut,
                state: result.state,
                message: "\(result.message) 回退到默认快捷键 \(TriggerShortcut.defaultShortcut.displayText) 也失败：\(fallback.message)"
            )
            status = failure
            notifyStatusChanged()
            return ShortcutSwitchOutcome(
                requested: shortcut,
                active: .defaultShortcut,
                status: failure,
                reverted: true,
                succeeded: false
            )
        }
        activeShortcut = shortcut
        status = result
        notifyStatusChanged()
        return ShortcutSwitchOutcome(
            requested: shortcut,
            active: shortcut,
            status: result,
            reverted: false,
            succeeded: false
        )
    }

    @discardableResult
    func switchShortcut(to candidate: TriggerShortcut) -> ShortcutSwitchOutcome {
        let previous = activeShortcut
        let result = apply(candidate)
        if result.state == .active {
            activeShortcut = candidate
            status = result
            notifyStatusChanged()
            return ShortcutSwitchOutcome(
                requested: candidate,
                active: candidate,
                status: result,
                reverted: false,
                succeeded: true
            )
        }

        if previous != candidate {
            let restored = apply(previous)
            activeShortcut = previous
            let restoredOK = restored.state == .active
            let message = restoredOK
                ? "\(result.message) 已回退并保留上一个可用快捷键：\(previous.displayText)。"
                : "\(result.message) 恢复上一个快捷键 \(previous.displayText) 也失败：\(restored.message)"
            let failure = TriggerShortcutStatus(shortcut: previous, state: result.state, message: message)
            status = failure
            notifyStatusChanged()
            return ShortcutSwitchOutcome(
                requested: candidate,
                active: previous,
                status: failure,
                reverted: true,
                succeeded: false
            )
        }

        activeShortcut = candidate
        status = result
        notifyStatusChanged()
        return ShortcutSwitchOutcome(
            requested: candidate,
            active: candidate,
            status: result,
            reverted: false,
            succeeded: false
        )
    }

    func stop() {
        permissionTimer?.invalidate()
        permissionTimer = nil
        removeEventMonitors()
        unregisterCurrentHotKey()
        detector.resetForBlocked(modifierStillDown: false)
    }

    /// 辅助功能授权变化时刷新状态；双击修饰键（或组合键模式下的备用双击 ⌥）在授权后自动重挂监听，无需重启 App。
    func refreshPermissionAndReinstallIfNeeded() {
        if let modifier = activeShortcut.doubleModifier {
            guard canInstallEventMonitors() else {
                let trusted = isAccessibilityTrusted()
                if trusted != lastKnownTrusted {
                    lastKnownTrusted = trusted
                    let next = TriggerShortcutStatus.forDoubleModifier(modifier, accessibilityTrusted: trusted)
                    if next != status {
                        status = next
                        notifyStatusChanged()
                    }
                }
                return
            }
            let trustedNow = isAccessibilityTrusted()
            if trustedNow && !lastKnownTrusted {
                lastKnownTrusted = true
                NSLog("A2Orca Accessibility newly granted; reinstalling double-tap modifier monitors")
                installEventMonitors(for: modifier)
                permissionTimer?.invalidate()
                permissionTimer = nil
                let next = TriggerShortcutStatus.forDoubleModifier(modifier, accessibilityTrusted: true)
                if next != status {
                    status = next
                    notifyStatusChanged()
                }
            } else if !trustedNow {
                lastKnownTrusted = false
                schedulePermissionWatcherIfNeeded()
                let next = TriggerShortcutStatus.forDoubleModifier(modifier, accessibilityTrusted: false)
                if next != status {
                    status = next
                    notifyStatusChanged()
                }
            } else if trustedNow && status.state != .active {
                let next = TriggerShortcutStatus.forDoubleModifier(modifier, accessibilityTrusted: true)
                if next != status {
                    status = next
                    notifyStatusChanged()
                }
            }
            return
        }

        guard case .hotKey(let spec) = activeShortcut else { return }
        guard canInstallEventMonitors() else {
            let trusted = isAccessibilityTrusted()
            if trusted != lastKnownTrusted {
                lastKnownTrusted = trusted
                if status.state == .active {
                    let next = TriggerShortcutStatus.forHotKeyWithDoubleOption(spec: spec, result: .registered, accessibilityTrusted: trusted)
                    if next != status {
                        status = next
                        notifyStatusChanged()
                    }
                }
            }
            return
        }
        let trustedNow = isAccessibilityTrusted()
        if trustedNow && !lastKnownTrusted {
            lastKnownTrusted = true
            NSLog("A2Orca Accessibility newly granted; reinstalling double-tap Option backup monitor")
            detector = DoubleTapModifierDetector(modifier: .option)
            installEventMonitors(for: .option)
            permissionTimer?.invalidate()
            permissionTimer = nil
        } else if !trustedNow {
            lastKnownTrusted = false
            schedulePermissionWatcherIfNeeded()
        }
        guard status.state == .active else { return }
        let next = TriggerShortcutStatus.forHotKeyWithDoubleOption(spec: spec, result: .registered, accessibilityTrusted: trustedNow)
        if next != status {
            status = next
            notifyStatusChanged()
        }
    }

    private func apply(_ shortcut: TriggerShortcut) -> TriggerShortcutStatus {
        switch shortcut {
        case .doubleModifier(let modifier):
            unregisterCurrentHotKey()
            guard canInstallEventMonitors() else {
                let trusted = isAccessibilityTrusted()
                lastKnownTrusted = trusted
                return TriggerShortcutStatus.forDoubleModifier(modifier, accessibilityTrusted: trusted)
            }
            lastKnownTrusted = isAccessibilityTrusted()
            detector = DoubleTapModifierDetector(modifier: modifier)
            installEventMonitors(for: modifier)
            if !lastKnownTrusted {
                schedulePermissionWatcherIfNeeded()
            } else {
                permissionTimer?.invalidate()
                permissionTimer = nil
            }
            return TriggerShortcutStatus.forDoubleModifier(modifier, accessibilityTrusted: lastKnownTrusted)

        case .hotKey(let spec):
            if let reason = TriggerShortcut.systemReservedReason(for: spec) {
                // 不卸载当前可用监听，原快捷键保持不变。
                return .conflict(
                    .hotKey(spec),
                    message: "\(spec.display) 已被 macOS 系统占用（\(reason)），请换一个组合；已保留上一个可用快捷键。"
                )
            }
            permissionTimer?.invalidate()
            permissionTimer = nil
            removeEventMonitors()
            detector.resetForBlocked(modifierStillDown: false)
            let result = registerHotKey(Self.hotKeyID, spec) { [weak self] in
                guard let self, !self.isBlocked() else { return }
                // 组合键命中（如 Option+P）时清空双击 ⌥ 状态机，避免这次按键序列被误记成一次 ⌥ 敲击。
                self.detector.handleKeyDown()
                self.onTrigger(.hotKey)
            }
            guard result.isRegistered else {
                detector.resetForBlocked(modifierStillDown: false)
                return TriggerShortcutStatus.fromHotKeyRegistration(spec: spec, result: result)
            }
            // 组合键注册成功：保留原 Carbon 热键行为，同时挂上双击 ⌥ 备用监听。
            lastKnownTrusted = isAccessibilityTrusted()
            detector = DoubleTapModifierDetector(modifier: .option)
            installEventMonitors(for: .option)
            if !lastKnownTrusted {
                schedulePermissionWatcherIfNeeded()
            } else {
                permissionTimer?.invalidate()
                permissionTimer = nil
            }
            return TriggerShortcutStatus.forHotKeyWithDoubleOption(
                spec: spec,
                result: result,
                accessibilityTrusted: lastKnownTrusted
            )
        }
    }

    private func unregisterCurrentHotKey() {
        if case .hotKey = activeShortcut {
            unregisterHotKey(Self.hotKeyID)
        }
    }

    private func schedulePermissionWatcherIfNeeded() {
        guard permissionPollingEnabled, !lastKnownTrusted, permissionTimer == nil else { return }
        permissionTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            self?.refreshPermissionAndReinstallIfNeeded()
        }
    }

    private func installEventMonitors(for modifier: DoubleTapModifier) {
        removeEventMonitors()
        guard canInstallEventMonitors() else { return }
        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: Self.eventMask) { [weak self] event in
            self?.handleEvent(event)
        }
        // 本地监听原样返回 event，绝不吞掉面板/窗口内的按键与鼠标事件。
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: Self.eventMask) { [weak self] event in
            self?.handleEvent(event)
            return event
        }
    }

    private func removeEventMonitors() {
        if let globalMonitor {
            NSEvent.removeMonitor(globalMonitor)
            self.globalMonitor = nil
        }
        if let localMonitor {
            NSEvent.removeMonitor(localMonitor)
            self.localMonitor = nil
        }
        detector.resetForBlocked(modifierStillDown: false)
    }

    private func handleEvent(_ event: NSEvent) {
        switch event.type {
        case .flagsChanged:
            _ = handleFlagsChanged(
                keyCode: event.keyCode,
                modifierFlags: event.modifierFlags,
                timestamp: event.timestamp
            )
        case .keyDown:
            handleKeyDown()
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            handleMouseDown()
        default:
            break
        }
    }

    /// 处理修饰键变化（真实监听与离屏单测共用同一入口）；返回是否完成一次有效双击。
    @discardableResult
    func handleFlagsChanged(
        keyCode: UInt16,
        modifierFlags: NSEvent.ModifierFlags,
        timestamp: TimeInterval
    ) -> Bool {
        if isBlocked() {
            detector.resetForBlocked(modifierStillDown: modifierFlags.contains(detector.modifier.flag))
            return false
        }
        let fired = detector.handleFlagsChanged(
            keyCode: keyCode,
            modifierFlags: modifierFlags,
            timestamp: timestamp
        )
        if fired {
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.isBlocked() else { return }
                self.onTrigger(.doubleTapOption)
            }
        }
        return fired
    }

    /// 任意普通按键按下：重置双击状态机，避免 Option+其他键误触发。
    func handleKeyDown() {
        detector.handleKeyDown()
    }

    /// 任意鼠标按下：重置双击状态机，避免 Option+拖拽误触发。
    func handleMouseDown() {
        detector.handleMouseDown()
    }

    private func notifyStatusChanged() {
        onStatusChanged?(status)
    }
}
