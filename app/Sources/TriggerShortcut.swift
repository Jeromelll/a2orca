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

    /// 组合键至少带一个修饰键，或是不带修饰键的 F1–F12，避免抢占普通打字。
    static func isAllowedHotKey(_ spec: HotKeySpec) -> Bool {
        if spec.carbonModifiers != 0 { return true }
        return HotKeySpec.isFunctionKey(spec)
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

    static let comboPresets: [String] = ["⌥⌘Space", "⌥⌘O", "⌃⌥O", "F6", "F7", "⌥⇧⌘S"]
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
                message: "\(display) 已被其他程序占用（status=\(status)），请换一个快捷键或保留上一个可用快捷键。"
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

    static func hotKeySpec(keyCode: UInt16, modifierFlags: NSEvent.ModifierFlags) -> HotKeySpec? {
        guard HotKeySpec.keyName(forKeyCode: keyCode) != nil else { return nil }
        let spec = HotKeySpec(
            keyCode: UInt32(keyCode),
            carbonModifiers: carbonModifiers(from: modifierFlags)
        )
        return TriggerShortcut.isAllowedHotKey(spec) ? spec : nil
    }
}

/// 原生浮动录制浮窗：用户在 Orca 面板点「直接按下录制」后弹出，直接按下组合键即保存。
final class ShortcutRecorderController: NSObject, NSWindowDelegate {
    private var panel: NSPanel?
    private var keyMonitor: Any?
    private var messageLabel: NSTextField?
    private let onRecorded: (HotKeySpec) -> String?
    private let onCancel: () -> Void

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

        let hint = NSTextField(wrappingLabelWithString: "例如 ⌥⌘Space 或 F6；按 Esc 取消。组合键走 Carbon 全局热键，不需要辅助功能权限。")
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
            let plainEscape = event.keyCode == 53
                && event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty
            if plainEscape {
                self.finishCancel()
                return nil
            }
            if let spec = ShortcutRecorderMapping.hotKeySpec(
                keyCode: event.keyCode,
                modifierFlags: event.modifierFlags
            ) {
                if let error = self.onRecorded(spec), !error.isEmpty {
                    self.showMessage(error)
                } else {
                    let callback = self.onCancel
                    self.close()
                    callback()
                }
                return nil
            }
            self.showMessage("不支持的按键：请按带修饰键的组合键（如 ⌥⌘Space）或 F1–F12。")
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

    private func finishCancel() {
        let callback = onCancel
        close()
        callback()
    }

    private func showMessage(_ text: String) {
        messageLabel?.stringValue = text
    }
}

/// 统一的唤起快捷键监听器：双击修饰键走 NSEvent 监听，组合键走 Carbon HotKeyCenter；
/// 支持运行中即时切换，并在新快捷键冲突/失败时回退到上一个可用快捷键。
final class ShortcutTriggerMonitor {
    static let hotKeyID: UInt32 = 1

    private let isBlocked: () -> Bool
    private let onTrigger: () -> Void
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
        onTrigger: @escaping () -> Void,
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

    /// 辅助功能授权变化时刷新状态；双击修饰键在授权后自动重挂监听，无需重启 App。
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
            permissionTimer?.invalidate()
            permissionTimer = nil
            removeEventMonitors()
            detector.resetForBlocked(modifierStillDown: false)
            let result = registerHotKey(Self.hotKeyID, spec) { [weak self] in
                guard let self, !self.isBlocked() else { return }
                self.onTrigger()
            }
            return TriggerShortcutStatus.fromHotKeyRegistration(spec: spec, result: result)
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
        if isBlocked() {
            let modifier = activeShortcut.doubleModifier ?? .option
            detector.resetForBlocked(modifierStillDown: event.modifierFlags.contains(modifier.flag))
            return
        }
        switch event.type {
        case .flagsChanged:
            let fired = detector.handleFlagsChanged(
                keyCode: event.keyCode,
                modifierFlags: event.modifierFlags,
                timestamp: event.timestamp
            )
            if fired {
                DispatchQueue.main.async { [weak self] in
                    guard let self, !self.isBlocked() else { return }
                    self.onTrigger()
                }
            }
        case .keyDown:
            detector.handleKeyDown()
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            detector.handleMouseDown()
        default:
            break
        }
    }

    private func notifyStatusChanged() {
        onStatusChanged?(status)
    }
}
