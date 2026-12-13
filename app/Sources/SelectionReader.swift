import AppKit
import Carbon.HIToolbox

/// 取「当前前台 App 里选中的文字」。两条路：无障碍 API，再退到模拟 ⌘C。
enum SelectionReader {
    /// 1) `AXUIElementCreateSystemWide` → 焦点元素 → `kAXSelectedTextAttribute`。
    /// 未授权或应用不暴露该属性时返回 nil。
    static func selectedTextViaAccessibility() -> String? {
        guard Permissions.accessibilityTrusted else { return nil }
        let system = AXUIElementCreateSystemWide()
        var focused: CFTypeRef?
        guard AXUIElementCopyAttributeValue(system, kAXFocusedUIElementAttribute as CFString, &focused) == .success,
              let element = focused, CFGetTypeID(element) == AXUIElementGetTypeID()
        else { return nil }
        var value: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(
            element as! AXUIElement,
            kAXSelectedTextAttribute as CFString,
            &value
        )
        guard status == .success, let text = value as? String, !text.isEmpty else { return nil }
        return text
    }

    /// 2) 模拟 ⌘C → 读剪贴板 → 把原剪贴板内容还原。
    static func selectedTextViaCopy(waitMilliseconds: UInt32 = 120) -> String? {
        guard Permissions.accessibilityTrusted else { return nil }
        let pasteboard = NSPasteboard.general
        let snapshot = PasteboardSnapshot(pasteboard)
        let before = pasteboard.changeCount

        pasteboard.clearContents()
        postCommandC()

        // 先固定等 120ms（应用来不及响应是常态），再最多补等 400ms。
        usleep(waitMilliseconds * 1000)
        let deadline = Date().addingTimeInterval(0.4)
        var copied: String?
        while Date() < deadline {
            if pasteboard.changeCount != before,
               let text = pasteboard.string(forType: .string),
               !text.isEmpty {
                copied = text
                break
            }
            usleep(20_000)
        }
        if copied == nil {
            // 有些应用翻页慢，但剪贴板确实变了；再兜一次直读。
            if let text = pasteboard.string(forType: .string), !text.isEmpty, pasteboard.changeCount != before {
                copied = text
            }
        }

        snapshot.restore(to: pasteboard)
        return copied
    }

    private static func postCommandC() {
        let source = CGEventSource(stateID: .combinedSessionState)
        // 键盘事件挂在 HID 层，前台 App 收到的是普通 ⌘C。
        let keyDown = CGEvent(keyboardEventSource: source, virtualKey: UInt16(kVK_ANSI_C), keyDown: true)
        let keyUp = CGEvent(keyboardEventSource: source, virtualKey: UInt16(kVK_ANSI_C), keyDown: false)
        keyDown?.flags = .maskCommand
        keyUp?.flags = .maskCommand
        keyDown?.post(tap: .cghidEventTap)
        usleep(8_000)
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
            return item
        }
        pasteboard.writeObjects(restored)
    }
}
