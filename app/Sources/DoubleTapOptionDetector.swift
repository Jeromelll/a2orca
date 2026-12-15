import AppKit

/// 纯逻辑双击 Option（⌥）检测状态机（零 AppKit 副作用，供离屏与 `--self-check` 直接单测）。
///
/// 规则：
/// - 只认左 Option（keyCode=58）或右 Option（keyCode=61），无 Command / Control / Shift / Function 修饰键
///   （允许 CapsLock / NumericPad）；
/// - 完整两次「按下→松开」（down1 → up1 → down2 → up2）：
///   - 每次按住时长 `<= maxHoldDuration`（默认 0.35s）；
///   - 第一次松开到第二次按下间隔 `<= maxTapInterval`（默认 0.35s）；
///   - 触发后进入 `cooldownDuration`（默认 0.50s）冷却期，防三击或抖动连发；
/// - 任何其他修饰键、普通按键 `keyDown` 或鼠标按下（`leftMouseDown`/`rightMouseDown`/`otherMouseDown`）
///   立即重置状态机，避免误吃 `⌥⌘O`、`⌥+←`、`⌥+e`、`⌥+拖拽` 等常见操作。
struct DoubleTapOptionDetector {
    static let leftOptionKeyCode: UInt16 = 58
    static let rightOptionKeyCode: UInt16 = 61
    static let forbiddenModifiers: NSEvent.ModifierFlags = [.command, .control, .shift, .function]

    let maxHoldDuration: TimeInterval
    let maxTapInterval: TimeInterval
    let cooldownDuration: TimeInterval

    enum State: Equatable {
        case idle
        case firstDown(downAt: TimeInterval, keyCode: UInt16)
        case firstUp(upAt: TimeInterval)
        case secondDown(downAt: TimeInterval, keyCode: UInt16)
    }

    private(set) var state: State = .idle
    private var lastTriggeredAt: TimeInterval = -.infinity
    /// 按 keyCode（58 / 61）跟踪当前按下的 Option 键集合，防止左右 Option 重叠按误触。
    private var pressedOptionKeyCodes: Set<UInt16> = []
    /// 若本次按压期间出现过双 Option 同时按下或被其他键打断，则在全部松开前禁止记作有效松开。
    private var pressInvalidated = false

    init(
        maxHoldDuration: TimeInterval = 0.35,
        maxTapInterval: TimeInterval = 0.35,
        cooldownDuration: TimeInterval = 0.50
    ) {
        self.maxHoldDuration = maxHoldDuration
        self.maxTapInterval = maxTapInterval
        self.cooldownDuration = cooldownDuration
    }

    static func isOptionKeyCode(_ keyCode: UInt16) -> Bool {
        keyCode == leftOptionKeyCode || keyCode == rightOptionKeyCode
    }

    /// 处理 `.flagsChanged` 事件；返回 `true` 表示刚刚完成一次有效双击 ⌥。
    mutating func handleFlagsChanged(
        keyCode: UInt16,
        modifierFlags: NSEvent.ModifierFlags,
        timestamp: TimeInterval
    ) -> Bool {
        let optionStillDown = modifierFlags.contains(.option)

        // 出现任何非 Option 的实质修饰键（⌘/⌃/⇧/fn），或者事件来自非 Option 修饰键：立刻重置。
        if !modifierFlags.intersection(Self.forbiddenModifiers).isEmpty {
            if !optionStillDown {
                pressedOptionKeyCodes.removeAll()
                pressInvalidated = false
            } else {
                pressInvalidated = true
            }
            reset()
            return false
        }
        guard Self.isOptionKeyCode(keyCode) else {
            if !optionStillDown {
                pressedOptionKeyCodes.removeAll()
                pressInvalidated = false
            } else {
                pressInvalidated = true
            }
            reset()
            return false
        }

        let prevCount = pressedOptionKeyCodes.count
        if !optionStillDown {
            pressedOptionKeyCodes.removeAll()
        } else if pressedOptionKeyCodes.contains(keyCode) {
            // 另一颗 Option 仍按着，当前这颗松开
            pressedOptionKeyCodes.remove(keyCode)
        } else {
            pressedOptionKeyCodes.insert(keyCode)
        }
        let newCount = pressedOptionKeyCodes.count

        // 左右 Option 同时按下（count > 1）：立刻重置并标记本次按压作废，全部松开前绝不计入双击。
        if newCount > 1 {
            pressInvalidated = true
            reset()
            return false
        }

        // 冷却期内忽略所有敲击，防三击/抖动连发两次。
        if timestamp >= lastTriggeredAt && (timestamp - lastTriggeredAt) < cooldownDuration {
            if newCount == 0 { pressInvalidated = false }
            reset()
            return false
        }

        // 仅 0 -> 1 记作有效按下，1 -> 0（且未被重叠/打断作废）记作有效松开。
        if prevCount == 0 && newCount == 1 {
            pressInvalidated = false
            switch state {
            case .idle:
                state = .firstDown(downAt: timestamp, keyCode: keyCode)
            case .firstUp(let upAt):
                let gap = timestamp - upAt
                if gap >= 0 && gap <= maxTapInterval {
                    state = .secondDown(downAt: timestamp, keyCode: keyCode)
                } else {
                    // 间隔超时：把这一次按下直接当作新序列的第一次按下，手感自然。
                    state = .firstDown(downAt: timestamp, keyCode: keyCode)
                }
            case .firstDown, .secondDown:
                state = .idle
            }
            return false
        }

        if prevCount == 1 && newCount == 0 {
            if pressInvalidated {
                pressInvalidated = false
                state = .idle
                return false
            }
            switch state {
            case .firstDown(let downAt, _):
                let hold = timestamp - downAt
                if hold >= 0 && hold <= maxHoldDuration {
                    state = .firstUp(upAt: timestamp)
                } else {
                    state = .idle
                }
                return false
            case .secondDown(let downAt, _):
                state = .idle
                let hold = timestamp - downAt
                if hold >= 0 && hold <= maxHoldDuration {
                    lastTriggeredAt = timestamp
                    return true
                }
                return false
            case .idle, .firstUp:
                state = .idle
                return false
            }
        }

        // 例如 2 -> 1（松开双 Option 中的一颗）：保持重置，等待全部松开。
        if newCount == 0 {
            pressInvalidated = false
        }
        state = .idle
        return false
    }

    /// 任意普通按键按下（如 ⌥+←、⌥+e、正常打字）：立刻重置，防止误触发。
    mutating func handleKeyDown() {
        if !pressedOptionKeyCodes.isEmpty { pressInvalidated = true }
        reset()
    }

    /// 任意鼠标点击/拖拽按下（如 ⌥+拖拽复制文件或缩放画布）：立刻重置，防止误触发。
    mutating func handleMouseDown() {
        if !pressedOptionKeyCodes.isEmpty { pressInvalidated = true }
        reset()
    }

    mutating func reset() {
        state = .idle
    }

    /// 阻塞期间（面板已打开 / 正在框选 / 正在读选区）的硬重置：
    /// 清空残留的 `pressedOptionKeyCodes` 并按 `optionStillDown` 决定是否标记 `pressInvalidated`，
    /// 避免「按住 Option 时进入阻塞 → 松开事件被阻塞吞掉 → 解除阻塞后下次要按三下才触发」的粘滞状态。
    mutating func resetForBlocked(optionStillDown: Bool) {
        state = .idle
        pressedOptionKeyCodes.removeAll()
        pressInvalidated = optionStillDown
    }
}

/// 挂载全局 + 本地事件监听驱动 `DoubleTapOptionDetector`，并支持辅助功能授权后动态重挂无需重启 App。
final class OptionDoubleTapMonitor {
    private var detector = DoubleTapOptionDetector()
    private var globalMonitor: Any?
    private var localMonitor: Any?
    private var permissionTimer: Timer?
    private var lastKnownTrusted: Bool = false

    private let isBlocked: () -> Bool
    private let onTrigger: () -> Void
    private let onPermissionRefreshed: (() -> Void)?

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
        onPermissionRefreshed: (() -> Void)? = nil
    ) {
        self.isBlocked = isBlocked
        self.onTrigger = onTrigger
        self.onPermissionRefreshed = onPermissionRefreshed
    }

    deinit {
        stop()
    }

    func start() {
        // 安全护栏：离屏测试进程（.prohibited）绝不挂载全局监听。
        guard NSApp.activationPolicy() != .prohibited else { return }
        lastKnownTrusted = Permissions.accessibilityTrusted
        installMonitors()
        schedulePermissionWatcherIfNeeded()
    }

    func stop() {
        permissionTimer?.invalidate()
        permissionTimer = nil
        removeMonitors()
        detector.resetForBlocked(optionStillDown: false)
    }

    /// 检查辅助功能权限是否刚刚由未授权变为已授权；若是则自动重挂全局监听（无需重启 App）。
    func refreshPermissionAndReinstallIfNeeded() {
        guard NSApp.activationPolicy() != .prohibited else { return }
        let trustedNow = Permissions.accessibilityTrusted
        if trustedNow && !lastKnownTrusted {
            lastKnownTrusted = true
            NSLog("A2Orca Accessibility newly granted; reinstalling double-tap Option monitors")
            installMonitors()
            permissionTimer?.invalidate()
            permissionTimer = nil
        } else if !trustedNow {
            lastKnownTrusted = false
            schedulePermissionWatcherIfNeeded()
        }
        onPermissionRefreshed?()
    }

    private func schedulePermissionWatcherIfNeeded() {
        guard !lastKnownTrusted, permissionTimer == nil else { return }
        permissionTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            self?.refreshPermissionAndReinstallIfNeeded()
        }
    }

    private func installMonitors() {
        removeMonitors()
        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: Self.eventMask) { [weak self] event in
            self?.handleEvent(event)
        }
        // 本地监听原样返回 event，绝不吞掉面板/窗口内的按键与鼠标事件。
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: Self.eventMask) { [weak self] event in
            self?.handleEvent(event)
            return event
        }
    }

    private func removeMonitors() {
        if let globalMonitor {
            NSEvent.removeMonitor(globalMonitor)
            self.globalMonitor = nil
        }
        if let localMonitor {
            NSEvent.removeMonitor(localMonitor)
            self.localMonitor = nil
        }
    }

    private func handleEvent(_ event: NSEvent) {
        if isBlocked() {
            detector.resetForBlocked(optionStillDown: event.modifierFlags.contains(.option))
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
}
