import AppKit
import Carbon.HIToolbox

/// 线程安全的读取取消令牌：用于选区读取超时或框选取消后通知后台线程立即中止，
/// 避免旧读取继续执行 `clearContents` / `postCommandC` / `restore` 污染剪贴板或向新前台 App 发迟到的 `⌘C`。
final class ReadCancellationToken {
    private let lock = NSLock()
    private var cancelled = false
    private var parents: [ReadCancellationToken] = []

    var isCancelled: Bool {
        lock.lock()
        if cancelled {
            lock.unlock()
            return true
        }
        let currentParents = parents
        lock.unlock()
        for parent in currentParents where parent.isCancelled {
            return true
        }
        return false
    }

    func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }

    /// 合并父令牌：任一父令牌取消时本令牌也视为取消（供整屏回退同时响应总取消与「禁止整屏回退」）。
    func addParent(_ parent: ReadCancellationToken) {
        lock.lock()
        if !parents.contains(where: { $0 === parent }) {
            parents.append(parent)
        }
        lock.unlock()
    }
}

/// 无障碍 API 读取选区的三态结果：
/// 区分「明确空选区」与「AX 不可用」，避免在 VS Code / Cursor 等支持 AX 的编辑器里
/// 没选字时回退 ⌘C 把整行误复制，同时让无选字秒进框选截图且零触碰剪贴板。
enum AXSelectionResult: Equatable {
    /// AX 读到非空选中文字（保留原始缩进与换行）。
    case text(String)
    /// AX 明确确认焦点元素支持 SelectedTextRange 且 range.length == 0（真没选字），直接跳过 ⌘C 回退。
    case confirmedEmpty
    /// AX 未授权 / 焦点元素不支持选区属性 / 报错，需回退模拟 ⌘C 探测剪贴板。
    case unavailable
}

/// 取「当前前台 App 里选中的文字」。两条路：无障碍 API（三态判别），仅在 AX 不可用时退到模拟 ⌘C。
enum SelectionReader {
    /// 串行化剪贴板「快照 → 清空 → ⌘C → 轮询 → 还原」临界区，
    /// 确保超时旧任务与新一次热键绝不同时读写剪贴板。
    private static let copyLock = NSLock()

    /// 只有包含非空白字符才算有效选中文字（纯空格/换行不算有效选区）。
    static func isValidSelection(_ text: String?) -> Bool {
        guard let text else { return false }
        return !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// 按三态策略组合 AX 与剪贴板回退（纯函数组合器，供单测直接覆盖三分支）。
    static func readSelection(
        probeAX: () -> AXSelectionResult,
        copyFallback: () -> String?
    ) -> String? {
        switch probeAX() {
        case .text(let text):
            return text
        case .confirmedEmpty:
            return nil
        case .unavailable:
            return copyFallback()
        }
    }

    /// 生产入口：优先三态 AX 探测；仅在 `.unavailable` 时才退到紧凑剪贴板 ⌘C。
    static func readCurrentSelection(
        frontmostPID: pid_t? = nil,
        cancellation: ReadCancellationToken = ReadCancellationToken()
    ) -> String? {
        readSelection(
            probeAX: {
                probeSelectionViaAccessibility(frontmostPID: frontmostPID, cancellation: cancellation)
            },
            copyFallback: {
                selectedTextViaCopy(targetPID: frontmostPID, cancellation: cancellation)
            }
        )
    }

    /// 唯一允许触发 `.confirmedEmpty` 的原生单一文本控件角色集合。
    /// 绝不包括 `AXWebArea` / `AXGroup` / `AXScrollArea` 等容器角色，避免 Chrome/Electron/WebView
    /// 焦点落在外层容器时把 iframe/子节点里的选字误判为空并跳过 ⌘C。
    static let singleTextControlRoles: Set<String> = [
        "AXTextField",
        "AXTextArea",
        "AXComboBox",
    ]

    /// 纯判定：当 AX 未读到有效选中文字时，是否可以确信当前确实为空选区（跳过 ⌘C）。
    /// 必须同时满足：
    /// 1) 焦点元素角色属于原生单一文本控件（`AXTextField` / `AXTextArea` / `AXComboBox`）；
    /// 2) `kAXSelectedTextAttribute` 查询明确成功（`.success`）且返回空字符串 `""`；
    /// 3) `kAXSelectedTextRangeAttribute` 查询明确成功（`.success`）且 `length == 0`。
    /// 其余任意情况一律返回 `.unavailable`，老实走 `⌘C` 回退。
    static func classifyEmptyAXSelection(
        role: String?,
        selectedTextStatus: AXError,
        selectedText: String?,
        selectedRangeStatus: AXError,
        selectedRangeLength: Int?
    ) -> AXSelectionResult {
        guard let role, singleTextControlRoles.contains(role) else { return .unavailable }
        guard selectedTextStatus == .success, selectedText == "" else { return .unavailable }
        guard selectedRangeStatus == .success, selectedRangeLength == 0 else { return .unavailable }
        return .confirmedEmpty
    }

    /// 1) 三态无障碍选区探测：
    /// - 读到非空选中文字 → `.text`
    /// - 满足 `classifyEmptyAXSelection` 全部三条严格条件 → `.confirmedEmpty`（跳过 ⌘C）
    /// - 其他任意情况（容器角色 / 不支持 / 报错 / 无法判定）→ `.unavailable`（回退 ⌘C）
    static func probeSelectionViaAccessibility(
        frontmostPID: pid_t? = nil,
        cancellation: ReadCancellationToken = ReadCancellationToken(),
        axTimeout: Float = 0.4
    ) -> AXSelectionResult {
        guard !cancellation.isCancelled else { return .unavailable }
        guard Permissions.accessibilityTrusted else { return .unavailable }
        guard let element = focusedElement(frontmostPID: frontmostPID, cancellation: cancellation, axTimeout: axTimeout) else {
            return .unavailable
        }
        guard !cancellation.isCancelled else { return .unavailable }
        AXUIElementSetMessagingTimeout(element, axTimeout)

        var value: CFTypeRef?
        let textStatus = AXUIElementCopyAttributeValue(
            element,
            kAXSelectedTextAttribute as CFString,
            &value
        )
        guard !cancellation.isCancelled else { return .unavailable }
        let selectedText = value as? String
        if textStatus == .success, let text = selectedText, isValidSelection(text) {
            return .text(text)
        }

        var rangeRef: CFTypeRef?
        let rangeStatus = AXUIElementCopyAttributeValue(
            element,
            kAXSelectedTextRangeAttribute as CFString,
            &rangeRef
        )
        guard !cancellation.isCancelled else { return .unavailable }

        var parsedRangeLength: Int?
        if rangeStatus == .success,
           let rangeVal = rangeRef,
           CFGetTypeID(rangeVal) == AXValueGetTypeID() {
            var range = CFRange(location: 0, length: 0)
            if AXValueGetValue(rangeVal as! AXValue, .cfRange, &range) {
                parsedRangeLength = range.length
                if range.length > 0 {
                    var rangedText: CFTypeRef?
                    if AXUIElementCopyParameterizedAttributeValue(
                        element,
                        kAXStringForRangeParameterizedAttribute as CFString,
                        rangeVal,
                        &rangedText
                    ) == .success,
                       !cancellation.isCancelled,
                       let text = rangedText as? String,
                       isValidSelection(text) {
                        return .text(text)
                    }
                }
            }
        }

        guard !cancellation.isCancelled else { return .unavailable }
        var roleRef: CFTypeRef?
        let roleStatus = AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &roleRef)
        let role = (roleStatus == .success) ? (roleRef as? String) : nil

        return classifyEmptyAXSelection(
            role: role,
            selectedTextStatus: textStatus,
            selectedText: selectedText,
            selectedRangeStatus: rangeStatus,
            selectedRangeLength: parsedRangeLength
        )
    }

    /// 便捷包装：只取 AX 读到的有效选中文字。
    static func selectedTextViaAccessibility(
        frontmostPID: pid_t? = nil,
        cancellation: ReadCancellationToken = ReadCancellationToken(),
        axTimeout: Float = 0.4
    ) -> String? {
        if case .text(let text) = probeSelectionViaAccessibility(
            frontmostPID: frontmostPID,
            cancellation: cancellation,
            axTimeout: axTimeout
        ) {
            return text
        }
        return nil
    }

    /// 校验 AX 元素确实属于目标进程（防止面板抢到 key 后用 SystemWide 读到 A2Orca 自己的焦点元素）。
    static func elementBelongsToPID(_ element: AXUIElement, pid: pid_t) -> Bool {
        var elementPID: pid_t = 0
        return AXUIElementGetPid(element, &elementPID) == .success && elementPID == pid
    }

    private static func focusedElement(
        frontmostPID: pid_t?,
        cancellation: ReadCancellationToken,
        axTimeout: Float
    ) -> AXUIElement? {
        guard !cancellation.isCancelled else { return nil }
        // 提供源 PID 时优先走目标 App 句柄，并校验 AXUIElementGetPid 归属；
        // 面板可能已经在截图到达后激活抢走 key，绝不能读成 A2Orca 面板的焦点元素。
        if let pid = frontmostPID {
            let appElement = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(appElement, axTimeout)
            var appFocused: CFTypeRef?
            if AXUIElementCopyAttributeValue(appElement, kAXFocusedUIElementAttribute as CFString, &appFocused) == .success,
               let element = appFocused,
               CFGetTypeID(element) == AXUIElementGetTypeID() {
                let axElement = element as! AXUIElement
                if elementBelongsToPID(axElement, pid: pid) {
                    return axElement
                }
            }
        }

        guard !cancellation.isCancelled else { return nil }
        // SystemWide 只作补充：提供了源 PID 时必须校验归属，不属于源进程的焦点元素直接丢弃。
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, axTimeout)
        var focused: CFTypeRef?
        if AXUIElementCopyAttributeValue(system, kAXFocusedUIElementAttribute as CFString, &focused) == .success,
           let element = focused,
           CFGetTypeID(element) == AXUIElementGetTypeID() {
            let axElement = element as! AXUIElement
            if let pid = frontmostPID {
                return elementBelongsToPID(axElement, pid: pid) ? axElement : nil
            }
            return axElement
        }
        return nil
    }

    /// 2) 模拟 ⌘C → 读剪贴板 → 把原剪贴板内容还原。
    /// 等待 `changeCount` 变化使用与旧版对齐的稳健窗口（默认 0.55s），总 deadline 0.65s，
    /// 避免 Electron / WebView / 微信等慢应用（~250ms 才响应复制）被过早判空误跳截图或反过来覆盖已还原的用户剪贴板。
    /// **不要在主线程调**：调用方放到后台队列，别用 usleep 冻住 App。
    static func selectedTextViaCopy(
        targetPID: pid_t? = nil,
        changeCountTimeout: TimeInterval = 0.55,
        totalTimeout: TimeInterval = 0.65,
        modifierTimeout: TimeInterval = 0.80,
        cancellation: ReadCancellationToken = ReadCancellationToken()
    ) -> String? {
        guard !cancellation.isCancelled else { return nil }
        guard Permissions.accessibilityTrusted else { return nil }
        return copySelectionUsingPasteboard(
            NSPasteboard.general,
            cancellation: cancellation,
            waitModifiers: {
                let ok = waitForModifiersReleased(timeout: modifierTimeout, cancellation: cancellation)
                if !ok && !cancellation.isCancelled {
                    NSLog("A2Orca selectedTextViaCopy aborted: physical modifiers still held after %.2fs", modifierTimeout)
                }
                return ok
            },
            postCopy: { postCommandC(to: targetPID) },
            changeCountTimeout: changeCountTimeout,
            totalTimeout: totalTimeout
        )
    }

    /// 可注入剪贴板、修饰键等待与触发复制动作的核心读取逻辑（供离屏测试在私有剪贴板上验证取消、并发与分步写入）。
    static func copySelectionUsingPasteboard(
        _ pasteboard: NSPasteboard,
        cancellation: ReadCancellationToken,
        waitModifiers: () -> Bool,
        postCopy: () -> Void,
        changeCountTimeout: TimeInterval = 0.55,
        totalTimeout: TimeInterval = 0.65,
        initialWaitMicroseconds: useconds_t = 20_000,
        pollIntervalMicroseconds: useconds_t = 15_000
    ) -> String? {
        guard !cancellation.isCancelled else { return nil }
        guard waitModifiers() else { return nil }
        guard !cancellation.isCancelled else { return nil }

        copyLock.lock()
        defer { copyLock.unlock() }

        // 拿到锁后再次检查取消：若等待锁期间已经超时取消，绝不触碰剪贴板也不发 ⌘C。
        guard !cancellation.isCancelled else { return nil }

        let snapshot = PasteboardSnapshot(pasteboard)
        defer { snapshot.restore(to: pasteboard) }

        pasteboard.clearContents()
        // 基线必须记在 clearContents() 之后：clearContents() 自己就会让 changeCount +1，
        // 记在前面的话 `changeCount != before` 永远成立，读到的只是清空后的空剪贴板。
        let before = pasteboard.changeCount
        guard !cancellation.isCancelled else { return nil }
        postCopy()

        // 两段超时：
        // 1) 首变探测窗口（默认 0.55s）：覆盖慢 Electron / WebView / 微信等应用响应 ⌘C；
        // 2) 分步写入保护窗口（默认 0.65s）：一旦看到 changeCount 变化，继续轮询至总 deadline，
        //    确保延迟落文本的 App 写完后再由 defer 完整还原原剪贴板。
        let started = Date()
        let probeDeadline = started.addingTimeInterval(min(changeCountTimeout, totalTimeout))
        let totalDeadline = started.addingTimeInterval(totalTimeout)
        if initialWaitMicroseconds > 0 {
            let firstStep = min(initialWaitMicroseconds, pollIntervalMicroseconds)
            var slept: useconds_t = 0
            while slept < initialWaitMicroseconds && !cancellation.isCancelled {
                usleep(firstStep)
                slept += firstStep
            }
        }

        var sawChange = false
        var copied: String?
        while Date() < totalDeadline {
            if cancellation.isCancelled { return nil }
            if pasteboard.changeCount != before {
                sawChange = true
                if let text = pasteboard.string(forType: .string), isValidSelection(text) {
                    copied = text
                    break
                }
            } else if !sawChange && Date() >= probeDeadline {
                break
            }
            usleep(pollIntervalMicroseconds)
        }
        if copied == nil, !cancellation.isCancelled,
           pasteboard.changeCount != before,
           let text = pasteboard.string(forType: .string),
           isValidSelection(text) {
            copied = text
        }

        return cancellation.isCancelled ? nil : copied
    }

    private static let watchedModifiers: CGEventFlags = [.maskCommand, .maskAlternate, .maskControl, .maskShift]

    /// 物理修饰键全部松开才返回 true；超时仍按着或已取消返回 false（宁可不复制，也不发错组合键）。
    private static func waitForModifiersReleased(timeout: TimeInterval, cancellation: ReadCancellationToken) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if cancellation.isCancelled { return false }
            if isModifierFree() { return true }
            usleep(15_000)
        }
        return !cancellation.isCancelled && isModifierFree()
    }

    private static func isModifierFree() -> Bool {
        // 用 .hidSystemState 读物理键盘修饰键状态，避免其他程序合成事件留下的脏 session 标志误阻塞。
        CGEventSource.flagsState(.hidSystemState).intersection(watchedModifiers).isEmpty
    }

    /// 合成 ⌘C：有源 PID 时用 `CGEvent.postToPid` 定向投递，避免面板已激活后把复制快捷键发给 A2Orca 自己。
    static func postCommandC(to pid: pid_t? = nil) {
        // 用 .privateState 独立事件源，避免物理或会话残留修饰键叠到合成的 ⌘C 上。
        let source = CGEventSource(stateID: .privateState)
        let keyDown = CGEvent(keyboardEventSource: source, virtualKey: UInt16(kVK_ANSI_C), keyDown: true)
        let keyUp = CGEvent(keyboardEventSource: source, virtualKey: UInt16(kVK_ANSI_C), keyDown: false)
        postCommandC(
            keyDown: keyDown,
            keyUp: keyUp,
            to: pid,
            postGlobal: { $0.post(tap: .cghidEventTap) },
            postToPid: { event, target in event.postToPid(target) },
            sleep: { usleep(10_000) }
        )
    }

    /// 可注入投递闭包的 ⌘C 分发核心（离屏测试只验证投递目标，不真的向系统发键）。
    static func postCommandC(
        keyDown: CGEvent?,
        keyUp: CGEvent?,
        to pid: pid_t?,
        postGlobal: (CGEvent) -> Void,
        postToPid: (CGEvent, pid_t) -> Void,
        sleep: () -> Void
    ) {
        guard let keyDown, let keyUp else { return }
        keyDown.flags = .maskCommand
        keyUp.flags = .maskCommand
        if let pid {
            postToPid(keyDown, pid)
            sleep()
            postToPid(keyUp, pid)
        } else {
            postGlobal(keyDown)
            sleep()
            postGlobal(keyUp)
        }
    }
}

/// 剪贴板全量快照：每种类型的数据都留一份，模拟复制后原样写回。
struct PasteboardSnapshot {
    private let items: [[NSPasteboard.PasteboardType: Data]]

    init(_ pasteboard: NSPasteboard) {
        var captured: [[NSPasteboard.PasteboardType: Data]] = []
        for item in pasteboard.pasteboardItems ?? [] {
            var slot: [NSPasteboard.PasteboardType: Data] = [:]
            for type in item.types {
                if let data = item.data(forType: type) { slot[type] = data }
            }
            if !slot.isEmpty { captured.append(slot) }
        }
        items = captured
    }

    var isEmpty: Bool { items.isEmpty }

    func restore(to pasteboard: NSPasteboard) {
        pasteboard.clearContents()
        guard !items.isEmpty else { return }
        let restored = items.map { slot -> NSPasteboardItem in
            let item = NSPasteboardItem()
            for (type, data) in slot { item.setData(data, forType: type) }
            // 标成临时内容：剪贴板历史工具（Paste、Maccy 等）不会把它记成新的一条。
            item.setData(Data(), forType: PasteboardSnapshot.transientType)
            return item
        }
        pasteboard.writeObjects(restored)
    }

    /// 剪贴板历史工具认的「别记这条」标记。
    static let transientType = NSPasteboard.PasteboardType("org.nspasteboard.TransientType")
}
