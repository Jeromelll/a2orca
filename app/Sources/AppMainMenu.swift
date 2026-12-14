import AppKit

/// 最小应用主菜单：让无菜单栏的 LSUIElement/accessory App 内的 NSTextView / NSTextField
/// 正常响应标准编辑快捷键（⌘Z / ⇧⌘Z / ⌘X / ⌘C / ⌘V / ⌘A）与隐藏/退出快捷键。
enum AppMainMenu {
    static func make() -> NSMenu {
        let mainMenu = NSMenu(title: "MainMenu")

        // App 菜单
        let appItem = NSMenuItem()
        let appMenu = NSMenu(title: "A2Orca")
        appMenu.addItem(
            withTitle: "隐藏 A2Orca",
            action: #selector(NSApplication.hide(_:)),
            keyEquivalent: "h"
        )
        let hideOthers = appMenu.addItem(
            withTitle: "隐藏其他",
            action: #selector(NSApplication.hideOtherApplications(_:)),
            keyEquivalent: "h"
        )
        hideOthers.keyEquivalentModifierMask = [.command, .option]
        appMenu.addItem(
            withTitle: "全部显示",
            action: #selector(NSApplication.unhideAllApplications(_:)),
            keyEquivalent: ""
        )
        appMenu.addItem(.separator())
        appMenu.addItem(
            withTitle: "退出 A2Orca",
            action: #selector(NSApplication.terminate(_:)),
            keyEquivalent: "q"
        )
        appItem.submenu = appMenu
        mainMenu.addItem(appItem)

        // Edit 菜单（target = nil，走标准 responder chain）
        let editItem = NSMenuItem()
        let editMenu = NSMenu(title: "编辑")

        let undoItem = editMenu.addItem(
            withTitle: "撤销",
            action: Selector(("undo:")),
            keyEquivalent: "z"
        )
        undoItem.keyEquivalentModifierMask = [.command]

        let redoItem = editMenu.addItem(
            withTitle: "重做",
            action: Selector(("redo:")),
            keyEquivalent: "z"
        )
        redoItem.keyEquivalentModifierMask = [.command, .shift]

        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "剪切", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "拷贝", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")

        editItem.submenu = editMenu
        mainMenu.addItem(editItem)

        // 窗口菜单：让控制台主窗口支持标准 ⌘W 关闭（仅隐藏不退出进程）
        let windowItem = NSMenuItem()
        let windowMenu = NSMenu(title: "窗口")
        windowMenu.addItem(
            withTitle: "关闭窗口",
            action: #selector(NSWindow.performClose(_:)),
            keyEquivalent: "w"
        )
        windowMenu.addItem(
            withTitle: "最小化",
            action: #selector(NSWindow.performMiniaturize(_:)),
            keyEquivalent: "m"
        )
        windowItem.submenu = windowMenu
        mainMenu.addItem(windowItem)

        return mainMenu
    }

    @discardableResult
    static func install(on app: NSApplication = .shared) -> NSMenu {
        let menu = make()
        app.mainMenu = menu
        return menu
    }

    /// 在主菜单的「编辑」子菜单中按按键事件匹配对应的标准编辑菜单项。
    static func matchingEditMenuItem(for event: NSEvent, in mainMenu: NSMenu? = NSApp.mainMenu) -> NSMenuItem? {
        guard event.type == .keyDown, let mainMenu else { return nil }
        let relevant: NSEvent.ModifierFlags = [.command, .option, .control, .shift]
        let eventMods = event.modifierFlags.intersection(relevant)
        guard eventMods.contains(.command) else { return nil }
        guard let key = event.charactersIgnoringModifiers?.lowercased(), !key.isEmpty else { return nil }

        guard let editMenu = mainMenu.items.compactMap(\.submenu).first(where: { $0.title == "编辑" }) else {
            return nil
        }
        return editMenu.items.first { item in
            // 不依赖缓存的 item.isEnabled：autoenablesItems 会在无 keyWindow 时暂时把菜单项置灰，
            // 实际能否执行由下方对 firstResponder 的 tryToPerform / undoManager 决定。
            guard item.action != nil, !item.keyEquivalent.isEmpty else { return false }
            let itemKey = item.keyEquivalent.lowercased()
            let itemMods = item.keyEquivalentModifierMask.intersection(relevant)
            return itemKey == key && itemMods == eventMods
        }
    }

    /// 把匹配到的标准编辑快捷键直接派发给当前窗口的 firstResponder（含 undo/redo 支持）。
    /// 让无标题栏浮动面板在任何激活/离屏环境下都能可靠响应 ⌘V/⌘C/⌘X/⌘A/⌘Z/⇧⌘Z。
    static func performEditKeyEquivalent(_ event: NSEvent, in window: NSWindow) -> Bool {
        guard let item = matchingEditMenuItem(for: event),
              let action = item.action,
              let responder = window.firstResponder
        else { return false }

        if action == Selector(("undo:")) {
            if let um = (responder as? NSTextView)?.undoManager ?? window.undoManager {
                if um.canUndo { um.undo() }
                return true
            }
            return responder.tryToPerform(action, with: item)
        }
        if action == Selector(("redo:")) {
            if let um = (responder as? NSTextView)?.undoManager ?? window.undoManager {
                if um.canRedo { um.redo() }
                return true
            }
            return responder.tryToPerform(action, with: item)
        }
        return responder.tryToPerform(action, with: item)
    }
}
