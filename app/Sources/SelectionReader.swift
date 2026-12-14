import AppKit
import Carbon.HIToolbox

/// 线程安全的读取取消令牌：用于选区读取超时或框选取消后通知后台线程立即中止，
/// 避免旧读取继续执行 `clearContents` / `postCommandC` / `restore` 污染剪贴板或向新前台 App 发迟到的 `⌘C`。
final class ReadCancellationToken {
    private let lock = NSLock()
    private var cancelled = false

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }
}

/// 取「当前前台 App 里选中的文字」。两条路：无障碍 API，再退到模拟 ⌘C。
enum SelectionReader {
    /// 串行化剪贴板「快照 → 清空 → ⌘C → 轮询 → 还原」临界区，
    /// 确保超时旧任务与新一次热键绝不同时读写剪贴板。
    private static let copyLock = NSLock()

    /// 只有包含非空白字符才算有效选中文字（纯空格/换行不算有效选区）。
    static func isValidSelection(_ text: String?) -> Bool {
        guard let text else { return false }
        return !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// 1) `AXUIElementCreateSystemWide`（失败时退到前台 App 的 `AXUIElementCreateApplication`）
    /// → 焦点元素 → `kAXSelectedTextAttribute`（失败时再试 `kAXSelectedTextRangeAttribute` + `kAXStringForRangeParameterizedAttribute`）。
    /// 所有 AX IPC 均设短超时并检查取消令牌，防止卡死主流程。未授权或无有效选中文字时返回 nil。
    static func selectedTextViaAccessibility(
        frontmostPID: pid_t? = nil,
        cancellation: ReadCancellationToken = ReadCancellationToken(),
        axTimeout: Float = 0.4
    ) -> String? {
        guard !cancellation.isCancelled else { return nil }
        guard Permissions.accessibilityTrusted else { return nil }
        guard let element = focusedElement(frontmostPID: frontmostPID, cancellation: cancellation, axTimeout: axTimeout) else {
            return nil
        }
        guard !cancellation.isCancelled else { return nil }
        AXUIElementSetMessagingTimeout(element, axTimeout)

        var value: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(
            element,
            kAXSelectedTextAttribute as CFString,
            &value
        )
        guard !cancellation.isCancelled else { return nil }
        if status == .success, let text = value as? String, isValidSelection(text) {
            return text
        }

        // 部分 WebView / 编辑器不暴露 kAXSelectedTextAttribute，但支持 SelectedTextRange + StringForRange。
        var rangeRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &rangeRef) == .success,
           !cancellation.isCancelled,
           let rangeVal = rangeRef,
           CFGetTypeID(rangeVal) == AXValueGetTypeID() {
            var range = CFRange(location: 0, length: 0)
            if AXValueGetValue(rangeVal as! AXValue, .cfRange, &range), range.length > 0 {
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
                    return text
                }
            }
        }
        return nil
    }

    private static func focusedElement(
        frontmostPID: pid_t?,
        cancellation: ReadCancellationToken,
        axTimeout: Float
    ) -> AXUIElement? {
        guard !cancellation.isCancelled else { return nil }
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, axTimeout)
        var focused: CFTypeRef?
        if AXUIElementCopyAttributeValue(system, kAXFocusedUIElementAttribute as CFString, &focused) == .success,
           let element = focused,
           CFGetTypeID(element) == AXUIElementGetTypeID() {
            return (element as! AXUIElement)
        }

        guard !cancellation.isCancelled else { return nil }
        // Electron / Chrome / Cursor 在部分状态下 SystemWide 查不到焦点元素，退到前台 App 句柄。
        if let pid = frontmostPID {
            let appElement = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(appElement, axTimeout)
            var appFocused: CFTypeRef?
            if AXUIElementCopyAttributeValue(appElement, kAXFocusedUIElementAttribute as CFString, &appFocused) == .success,
               let element = appFocused,
               CFGetTypeID(element) == AXUIElementGetTypeID() {
                return (element as! AXUIElement)
            }
        }
        return nil
    }

    /// 2) 模拟 ⌘C → 读剪贴板 → 把原剪贴板内容还原。
    /// 会等物理修饰键松手（最多 1.0s）、再轮询剪贴板（最多 550ms），
    /// **不要在主线程调**：调用方放到后台队列，别用 usleep 冻住 App。
    static func selectedTextViaCopy(
        waitMilliseconds: UInt32 = 120,
        modifierTimeout: TimeInterval = 1.0,
        cancellation: ReadCancellationToken = ReadCancellationToken()
    ) -> String? {
        guard !cancellation.isCancelled else { return nil }
        guard Permissions.accessibilityTrusted else { return nil }
        let totalTimeout = max(0.55, TimeInterval(waitMilliseconds) / 1000.0 + 0.43)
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
            postCopy: { postCommandC() },
            totalTimeout: totalTimeout
        )
    }

    /// 可注入剪贴板、修饰键等待与触发复制动作的核心读取逻辑（供离屏测试在私有剪贴板上验证取消、并发与分步写入）。
    static func copySelectionUsingPasteboard(
        _ pasteboard: NSPasteboard,
        cancellation: ReadCancellationToken,
        waitModifiers: () -> Bool,
        postCopy: () -> Void,
        totalTimeout: TimeInterval = 0.55,
        initialWaitMicroseconds: useconds_t = 25_000,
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

        // 先小等让快应用尽快返回，随后持续轮询至 deadline（或取消）。
        // 分步写入的 App 先改 changeCount、稍后才写入文本：不能提前 break，否则 defer 还原后会反被延迟写入顶掉原剪贴板。
        let deadline = Date().addingTimeInterval(totalTimeout)
        if initialWaitMicroseconds > 0 {
            let firstStep = min(initialWaitMicroseconds, pollIntervalMicroseconds)
            var slept: useconds_t = 0
            while slept < initialWaitMicroseconds && !cancellation.isCancelled {
                usleep(firstStep)
                slept += firstStep
            }
        }

        var copied: String?
        while Date() < deadline {
            if cancellation.isCancelled { return nil }
            if pasteboard.changeCount != before,
               let text = pasteboard.string(forType: .string),
               isValidSelection(text) {
                copied = text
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

    private static func postCommandC() {
        // 用 .privateState 独立事件源，避免物理或会话残留修饰键叠到合成的 ⌘C 上。
        let source = CGEventSource(stateID: .privateState)
        let keyDown = CGEvent(keyboardEventSource: source, virtualKey: UInt16(kVK_ANSI_C), keyDown: true)
        let keyUp = CGEvent(keyboardEventSource: source, virtualKey: UInt16(kVK_ANSI_C), keyDown: false)
        keyDown?.flags = .maskCommand
        keyUp?.flags = .maskCommand
        keyDown?.post(tap: .cghidEventTap)
        usleep(10_000)
        keyUp?.post(tap: .cghidEventTap)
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
