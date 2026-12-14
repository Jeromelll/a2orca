import AppKit
import Carbon.HIToolbox

/// 取「当前前台 App 里选中的文字」。两条路：无障碍 API，再退到模拟 ⌘C。
enum SelectionReader {
    /// 只有包含非空白字符才算有效选中文字（纯空格/换行不算有效选区）。
    static func isValidSelection(_ text: String?) -> Bool {
        guard let text else { return false }
        return !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// 1) `AXUIElementCreateSystemWide`（失败时退到前台 App 的 `AXUIElementCreateApplication`）
    /// → 焦点元素 → `kAXSelectedTextAttribute`（失败时再试 `kAXSelectedTextRangeAttribute` + `kAXStringForRangeParameterizedAttribute`）。
    /// 所有 AX IPC 均设 0.4s 超时，防止卡死主流程。未授权或无有效选中文字时返回 nil。
    static func selectedTextViaAccessibility(frontmostPID: pid_t? = nil) -> String? {
        guard Permissions.accessibilityTrusted else { return nil }
        guard let element = focusedElement(frontmostPID: frontmostPID) else { return nil }
        AXUIElementSetMessagingTimeout(element, 0.4)

        var value: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(
            element,
            kAXSelectedTextAttribute as CFString,
            &value
        )
        if status == .success, let text = value as? String, isValidSelection(text) {
            return text
        }

        // 部分 WebView / 编辑器不暴露 kAXSelectedTextAttribute，但支持 SelectedTextRange + StringForRange。
        var rangeRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &rangeRef) == .success,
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
                   let text = rangedText as? String,
                   isValidSelection(text) {
                    return text
                }
            }
        }
        return nil
    }

    private static func focusedElement(frontmostPID: pid_t?) -> AXUIElement? {
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.4)
        var focused: CFTypeRef?
        if AXUIElementCopyAttributeValue(system, kAXFocusedUIElementAttribute as CFString, &focused) == .success,
           let element = focused,
           CFGetTypeID(element) == AXUIElementGetTypeID() {
            return (element as! AXUIElement)
        }

        // Electron / Chrome / Cursor 在部分状态下 SystemWide 查不到焦点元素，退到前台 App 句柄。
        if let pid = frontmostPID {
            let appElement = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(appElement, 0.4)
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
        modifierTimeout: TimeInterval = 1.0
    ) -> String? {
        guard Permissions.accessibilityTrusted else { return nil }
        // 热键是 ⌥⌘O / ⌥⇧⌘S：刚按完时手指往往还压着 ⌥⌘，此刻发 ⌘C 会叠成 ⌥⌘C
        // （Finder 变「拷贝路径」、Chrome 开控制台）。等物理修饰键松手再发。
        guard waitForModifiersReleased(timeout: modifierTimeout) else {
            NSLog("A2Orca selectedTextViaCopy aborted: physical modifiers still held after %.2fs", modifierTimeout)
            return nil
        }

        let pasteboard = NSPasteboard.general
        let snapshot = PasteboardSnapshot(pasteboard)
        defer { snapshot.restore(to: pasteboard) }

        pasteboard.clearContents()
        // 基线必须记在 clearContents() 之后：clearContents() 自己就会让 changeCount +1，
        // 记在前面的话 `changeCount != before` 永远成立，读到的只是清空后的空剪贴板。
        let before = pasteboard.changeCount
        postCommandC()

        // 先小等 25ms 让快应用尽快返回，总轮询上限至少 550ms（覆盖 Electron/Chrome/微信等慢应用）。
        let totalTimeout = max(0.55, TimeInterval(waitMilliseconds) / 1000.0 + 0.43)
        let deadline = Date().addingTimeInterval(totalTimeout)
        usleep(25_000)
        var copied: String?
        while Date() < deadline {
            if pasteboard.changeCount != before {
                if let text = pasteboard.string(forType: .string), isValidSelection(text) {
                    copied = text
                    break
                }
                // 剪贴板已变动但尚无纯文本（可能分步写入或复制了非文本内容），短等一次再看。
                usleep(25_000)
                if let text = pasteboard.string(forType: .string), isValidSelection(text) {
                    copied = text
                }
                break
            }
            usleep(15_000)
        }
        if copied == nil,
           pasteboard.changeCount != before,
           let text = pasteboard.string(forType: .string),
           isValidSelection(text) {
            copied = text
        }

        return copied
    }

    private static let watchedModifiers: CGEventFlags = [.maskCommand, .maskAlternate, .maskControl, .maskShift]

    /// 物理修饰键全部松开才返回 true；超时仍按着就返回 false（宁可不复制，也不发错组合键）。
    private static func waitForModifiersReleased(timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if isModifierFree() { return true }
            usleep(15_000)
        }
        return isModifierFree()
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
