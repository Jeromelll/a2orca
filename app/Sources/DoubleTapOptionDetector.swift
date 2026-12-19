import AppKit

/// 纯逻辑双击修饰键检测状态机（零 AppKit 副作用，供离屏与 `--self-check` 直接单测）。
///
/// 默认配置为双击 Option（⌥），保持 2.x 行为不变；可通过 `modifier` 泛化为 ⌥ / ⌘ / ⌃ / ⇧。
/// 规则：
/// - 只认目标修饰键的左右键（⌥ 58/61、⌘ 55/54、⌃ 59/62、⇧ 56/60），无其他实质修饰键
///   （允许 CapsLock / NumericPad）；
/// - 完整两次「按下→松开」（down1 → up1 → down2 → up2）：
///   - 每次按住时长 `<= maxHoldDuration`（默认 0.35s）；
///   - 第一次松开到第二次按下间隔 `<= maxTapInterval`（默认 0.35s）；
///   - 触发后进入 `cooldownDuration`（默认 0.50s）冷却期，防三击或抖动连发；
/// - 任何其他修饰键、普通按键 `keyDown` 或鼠标按下（`leftMouseDown`/`rightMouseDown`/`otherMouseDown`）
///   立即重置状态机，避免误吃组合键、`⌥+←`、`⌥+e`、`⌥+拖拽` 等常见操作。
struct DoubleTapModifierDetector {
    static let leftOptionKeyCode = DoubleTapModifier.leftOptionKeyCode
    static let rightOptionKeyCode = DoubleTapModifier.rightOptionKeyCode

    let modifier: DoubleTapModifier
    let maxHoldDuration: TimeInterval
    let maxTapInterval: TimeInterval
    let cooldownDuration: TimeInterval

    var forbiddenModifiers: NSEvent.ModifierFlags { modifier.forbiddenFlags }

    enum State: Equatable {
        case idle
        case firstDown(downAt: TimeInterval, keyCode: UInt16)
        case firstUp(upAt: TimeInterval)
        case secondDown(downAt: TimeInterval, keyCode: UInt16)
    }

    private(set) var state: State = .idle
    private var lastTriggeredAt: TimeInterval = -.infinity
    /// 按左右键 keyCode 跟踪当前按下的目标修饰键集合，防止左右键重叠按误触。
    private var pressedTargetKeyCodes: Set<UInt16> = []
    /// 若本次按压期间出现过左右同时按下或被其他键打断，则在全部松开前禁止记作有效松开。
    private var pressInvalidated = false

    init(
        modifier: DoubleTapModifier = .option,
        maxHoldDuration: TimeInterval = 0.35,
        maxTapInterval: TimeInterval = 0.35,
        cooldownDuration: TimeInterval = 0.50
    ) {
        self.modifier = modifier
        self.maxHoldDuration = maxHoldDuration
        self.maxTapInterval = maxTapInterval
        self.cooldownDuration = cooldownDuration
    }

    static func isOptionKeyCode(_ keyCode: UInt16) -> Bool {
        DoubleTapModifier.option.matches(keyCode: keyCode)
    }

    func isTargetKeyCode(_ keyCode: UInt16) -> Bool {
        modifier.matches(keyCode: keyCode)
    }

    /// 处理 `.flagsChanged` 事件；返回 `true` 表示刚刚完成一次有效双击目标修饰键。
    mutating func handleFlagsChanged(
        keyCode: UInt16,
        modifierFlags: NSEvent.ModifierFlags,
        timestamp: TimeInterval
    ) -> Bool {
        let targetStillDown = modifierFlags.contains(modifier.flag)

        // 出现任何非目标修饰键的实质修饰键（其余 ⌘/⌃/⇧/⌥ 与 fn），或者事件来自非目标修饰键：立刻重置。
        if !modifierFlags.intersection(forbiddenModifiers).isEmpty {
            if !targetStillDown {
                pressedTargetKeyCodes.removeAll()
                pressInvalidated = false
            } else {
                pressInvalidated = true
            }
            reset()
            return false
        }
        guard isTargetKeyCode(keyCode) else {
            if !targetStillDown {
                pressedTargetKeyCodes.removeAll()
                pressInvalidated = false
            } else {
                pressInvalidated = true
            }
            reset()
            return false
        }

        let prevCount = pressedTargetKeyCodes.count
        if !targetStillDown {
            pressedTargetKeyCodes.removeAll()
        } else if pressedTargetKeyCodes.contains(keyCode) {
            // 另一颗同修饰键仍按着，当前这颗松开
            pressedTargetKeyCodes.remove(keyCode)
        } else {
            pressedTargetKeyCodes.insert(keyCode)
        }
        let newCount = pressedTargetKeyCodes.count

        // 左右目标键同时按下（count > 1）：立刻重置并标记本次按压作废，全部松开前绝不计入双击。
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

        // 例如 2 -> 1（松开双键中的一颗）：保持重置，等待全部松开。
        if newCount == 0 {
            pressInvalidated = false
        }
        state = .idle
        return false
    }

    /// 任意普通按键按下（如组合键里的字母/方向键、正常打字）：立刻重置，防止误触发。
    mutating func handleKeyDown() {
        if !pressedTargetKeyCodes.isEmpty { pressInvalidated = true }
        reset()
    }

    /// 任意鼠标点击/拖拽按下（如修饰键+拖拽）：立刻重置，防止误触发。
    mutating func handleMouseDown() {
        if !pressedTargetKeyCodes.isEmpty { pressInvalidated = true }
        reset()
    }

    mutating func reset() {
        state = .idle
    }

    /// 阻塞期间（面板已打开 / 正在框选 / 正在读选区）的硬重置：
    /// 清空残留的按下集合并按目标键是否仍按着决定是否标记 `pressInvalidated`，
    /// 避免「按住修饰键时进入阻塞 → 松开事件被阻塞吞掉 → 解除阻塞后下次要按三下才触发」的粘滞状态。
    mutating func resetForBlocked(modifierStillDown: Bool) {
        state = .idle
        pressedTargetKeyCodes.removeAll()
        pressInvalidated = modifierStillDown
    }

    /// 兼容旧调用标签。
    mutating func resetForBlocked(optionStillDown: Bool) {
        resetForBlocked(modifierStillDown: optionStillDown)
    }
}

/// 旧名兼容别名：默认仍是双击 Option（⌥）。
typealias DoubleTapOptionDetector = DoubleTapModifierDetector
