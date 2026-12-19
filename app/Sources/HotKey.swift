import AppKit
import Carbon.HIToolbox

/// 一个全局热键：Carbon 的键码 + Carbon 修饰键位。
struct HotKeySpec: Equatable {
    var keyCode: UInt32
    var carbonModifiers: UInt32

    var display: String { HotKeySpec.format(self) }
}

extension HotKeySpec {
    // MARK: 修饰键

    static let modifierAliases: [String: UInt32] = [
        "cmd": UInt32(cmdKey), "command": UInt32(cmdKey), "⌘": UInt32(cmdKey),
        "opt": UInt32(optionKey), "option": UInt32(optionKey), "alt": UInt32(optionKey), "⌥": UInt32(optionKey),
        "shift": UInt32(shiftKey), "⇧": UInt32(shiftKey),
        "ctrl": UInt32(controlKey), "control": UInt32(controlKey), "⌃": UInt32(controlKey),
    ]

    /// 名字 → 键码。字母、数字、F 键与几个常用键；够预设组合用即可。
    static let keyCodes: [String: Int] = [
        "A": kVK_ANSI_A, "B": kVK_ANSI_B, "C": kVK_ANSI_C, "D": kVK_ANSI_D, "E": kVK_ANSI_E,
        "F": kVK_ANSI_F, "G": kVK_ANSI_G, "H": kVK_ANSI_H, "I": kVK_ANSI_I, "J": kVK_ANSI_J,
        "K": kVK_ANSI_K, "L": kVK_ANSI_L, "M": kVK_ANSI_M, "N": kVK_ANSI_N, "O": kVK_ANSI_O,
        "P": kVK_ANSI_P, "Q": kVK_ANSI_Q, "R": kVK_ANSI_R, "S": kVK_ANSI_S, "T": kVK_ANSI_T,
        "U": kVK_ANSI_U, "V": kVK_ANSI_V, "W": kVK_ANSI_W, "X": kVK_ANSI_X, "Y": kVK_ANSI_Y,
        "Z": kVK_ANSI_Z,
        "0": kVK_ANSI_0, "1": kVK_ANSI_1, "2": kVK_ANSI_2, "3": kVK_ANSI_3, "4": kVK_ANSI_4,
        "5": kVK_ANSI_5, "6": kVK_ANSI_6, "7": kVK_ANSI_7, "8": kVK_ANSI_8, "9": kVK_ANSI_9,
        "F1": kVK_F1, "F2": kVK_F2, "F3": kVK_F3, "F4": kVK_F4, "F5": kVK_F5, "F6": kVK_F6,
        "F7": kVK_F7, "F8": kVK_F8, "F9": kVK_F9, "F10": kVK_F10, "F11": kVK_F11, "F12": kVK_F12,
        "SPACE": kVK_Space, "TAB": kVK_Tab, "RETURN": kVK_Return, "ESC": kVK_Escape,
    ]

    /// 键码 → 规范显示名（keyCodes 的反查）；与 orca-plugin/src/protocol.ts 的 KEY_NAMES 保持一致。
    static let keyNames: [UInt32: String] = {
        var out: [UInt32: String] = [:]
        for (name, code) in keyCodes {
            switch name {
            case "SPACE": out[UInt32(code)] = "Space"
            case "TAB": out[UInt32(code)] = "Tab"
            case "RETURN": out[UInt32(code)] = "Return"
            case "ESC": out[UInt32(code)] = "Esc"
            default: out[UInt32(code)] = name
            }
        }
        return out
    }()

    private static let functionKeyCodes: Set<UInt32> = {
        var out: Set<UInt32> = []
        for n in 1...12 {
            if let code = keyCodes["F\(n)"] { out.insert(UInt32(code)) }
        }
        return out
    }()

    static func keyName(forKeyCode keyCode: UInt16) -> String? {
        keyNames[UInt32(keyCode)]
    }

    static func isFunctionKey(_ spec: HotKeySpec) -> Bool {
        functionKeyCodes.contains(spec.keyCode)
    }

    // MARK: 解析

    /// 接受 `option+command+O`、`⌥⌘O`、`F6` 三种写法，修饰键顺序任意。
    static func parse(_ raw: String) -> HotKeySpec? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }

        var mods: UInt32 = 0
        var keyPart = ""

        if text.contains("+") {
            let tokens = text
                .split(separator: "+", omittingEmptySubsequences: false)
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
            guard !tokens.isEmpty else { return nil }
            for (index, token) in tokens.enumerated() {
                if let bit = modifierAliases[token.lowercased()] {
                    mods |= bit
                } else if index == tokens.count - 1 {
                    keyPart = token
                } else {
                    return nil // 修饰键之外的东西只能出现在最后一位
                }
            }
        } else {
            for character in text {
                let piece = String(character)
                if let bit = modifierAliases[piece] {
                    mods |= bit
                } else {
                    keyPart.append(character)
                }
            }
        }

        let name = keyPart.trimmingCharacters(in: .whitespaces).uppercased()
        guard let code = keyCodes[name] else { return nil }
        return HotKeySpec(keyCode: UInt32(code), carbonModifiers: mods)
    }

    // MARK: 格式化

    /// 规范写法固定按 ⌃⌥⇧⌘ 排序，保证 parse → format → parse 稳定。
    static func format(_ spec: HotKeySpec) -> String {
        var out = ""
        if spec.carbonModifiers & UInt32(controlKey) != 0 { out += "⌃" }
        if spec.carbonModifiers & UInt32(optionKey) != 0 { out += "⌥" }
        if spec.carbonModifiers & UInt32(shiftKey) != 0 { out += "⇧" }
        if spec.carbonModifiers & UInt32(cmdKey) != 0 { out += "⌘" }
        let name = keyNames[spec.keyCode] ?? "VK\(spec.keyCode)"
        // 规范写法不插空格：⌥⌘O、⌥⌘Space、⌥⌘F6，parse → format → parse 稳定。
        out += name
        return out
    }

    // MARK: 预设

    static let textPresets = ["⌥⌘O", "⌥⌘K", "⌃⌥O", "F6"]
    static let shotPresets = ["⌥⇧⌘S", "⌥⇧⌘K", "⌃⇧O", "F7"]
}

/// Carbon 热键注册的细粒度结果，避免失败或冲突被静默吞掉。
enum HotKeyRegistrationResult: Equatable {
    case registered
    case handlerInstallFailed(OSStatus)
    case conflict(OSStatus)
    case failed(OSStatus)

    var isRegistered: Bool {
        if case .registered = self { return true }
        return false
    }

    func reasonText(display: String) -> String {
        switch self {
        case .registered:
            return ""
        case .handlerInstallFailed(let status):
            return "\(display) 热键事件处理器安装失败（status=\(status)）"
        case .conflict(let status):
            return "\(display) 已被其他程序占用（status=\(status)）"
        case .failed(let status):
            return "\(display) 注册失败（status=\(status)）"
        }
    }
}

/// Carbon 全局热键注册。`RegisterEventHotKey` 不需要辅助功能权限，
/// 也不依赖应用是否在前台；这是唯一能绕开 `NSEvent` 全局监听（要辅助功能）的路。
final class HotKeyCenter {
    static let shared = HotKeyCenter()

    private var eventHandler: EventHandlerRef?
    private(set) var lastHandlerInstallStatus: OSStatus = noErr
    private var refs: [UInt32: EventHotKeyRef] = [:]
    private var actions: [UInt32: () -> Void] = [:]

    private init() {}

    /// 在应用事件目标上装一次热键回调。返回是否装上。
    @discardableResult
    func installEventHandler() -> Bool {
        if eventHandler != nil { return true }
        var spec = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        let status = InstallEventHandler(
            GetApplicationEventTarget(),
            a2orcaHotKeyHandler,
            1,
            &spec,
            nil,
            &eventHandler
        )
        lastHandlerInstallStatus = status
        if status != noErr {
            NSLog("A2Orca InstallEventHandler failed status=%d", status)
            return false
        }
        return true
    }

    @discardableResult
    func registerDetailed(id: UInt32, spec: HotKeySpec, action: @escaping () -> Void) -> HotKeyRegistrationResult {
        unregister(id: id)
        guard installEventHandler() else {
            return .handlerInstallFailed(lastHandlerInstallStatus)
        }
        var ref: EventHotKeyRef?
        let hotKeyID = EventHotKeyID(signature: OSType(0x414F5243), id: id) // 'AORC'
        let status = RegisterEventHotKey(
            spec.keyCode,
            spec.carbonModifiers,
            hotKeyID,
            GetApplicationEventTarget(),
            0,
            &ref
        )
        if status == OSStatus(eventHotKeyExistsErr) {
            NSLog("A2Orca hotkey conflict id=%u spec=%@ status=%d", id, spec.display, status)
            return .conflict(status)
        }
        guard status == noErr, let ref else {
            NSLog("A2Orca hotkey register failed id=%u spec=%@ status=%d", id, spec.display, status)
            return .failed(status)
        }
        refs[id] = ref
        actions[id] = action
        NSLog("A2Orca hotkey registered id=%u spec=%@ keyCode=%u mods=%u", id, spec.display, spec.keyCode, spec.carbonModifiers)
        return .registered
    }

    @discardableResult
    func register(id: UInt32, spec: HotKeySpec, action: @escaping () -> Void) -> Bool {
        registerDetailed(id: id, spec: spec, action: action).isRegistered
    }

    func unregister(id: UInt32) {
        if let ref = refs.removeValue(forKey: id) {
            UnregisterEventHotKey(ref)
        }
        actions.removeValue(forKey: id)
    }

    func unregisterAll() {
        for id in Array(refs.keys) { unregister(id: id) }
    }

    fileprivate func fire(id: UInt32) {
        actions[id]?()
    }
}

/// C 回调只能是无捕获函数，转发回单例。
private func a2orcaHotKeyHandler(
    _ nextHandler: EventHandlerCallRef?,
    _ event: EventRef?,
    _ userData: UnsafeMutableRawPointer?
) -> OSStatus {
    guard let event else { return OSStatus(eventNotHandledErr) }
    var hotKeyID = EventHotKeyID()
    let status = GetEventParameter(
        event,
        EventParamName(kEventParamDirectObject),
        EventParamType(typeEventHotKeyID),
        nil,
        MemoryLayout<EventHotKeyID>.size,
        nil,
        &hotKeyID
    )
    guard status == noErr else { return OSStatus(eventNotHandledErr) }
    let id = hotKeyID.id
    DispatchQueue.main.async { HotKeyCenter.shared.fire(id: id) }
    return noErr
}
