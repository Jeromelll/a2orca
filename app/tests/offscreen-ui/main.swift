import AppKit
import Carbon.HIToolbox

// 离屏自动化测试套件（零可见窗口、零焦点抢占、零真实 UserDefaults、零全局按键模拟）。
//
// 硬性约束：
// - NSApp.setActivationPolicy(.prohibited)
// - 不调用 NSApp.activate / makeKeyAndOrderFront / orderFront / orderFrontRegardless
// - 面板坐标固定在 (-10000, -10000)
// - 偏好设置使用独立 suite（com.onorca.a2orca.test），退出前删除
// - 剪贴板测试使用私有命名 NSPasteboard，绝不碰 NSPasteboard.general
// - 通知使用注入的假实现，绝不弹桌面通知

final class SpyPanelDelegate: NSObject, ComposePanelDelegate {
    var sendCount = 0
    var cancelCount = 0
    var lastBot: String?

    func composePanelDidSend(_ controller: ComposePanelController, bot: String) {
        sendCount += 1
        lastBot = bot
    }

    func composePanelDidCancel(_ controller: ComposePanelController) {
        cancelCount += 1
        controller.close()
    }
}

/// 模拟真实 AppDelegate：发送成功后立刻收起面板（3.2.0 回归：正常发送 accepted 仍立即关闭）。
final class ClosingSendDelegate: NSObject, ComposePanelDelegate {
    var sendCount = 0
    var closeCount = 0
    var lastBot: String?

    func composePanelDidSend(_ controller: ComposePanelController, bot: String) {
        sendCount += 1
        lastBot = bot
        closeCount += 1
        controller.close()
    }

    func composePanelDidCancel(_ controller: ComposePanelController) {
        controller.close()
    }
}

var total = 0
var failed = 0

func check(_ name: String, _ condition: @autoclosure () -> Bool, _ detail: String = "") {
    total += 1
    let ok = condition()
    if !ok { failed += 1 }
    let suffix = detail.isEmpty ? "" : " —— \(detail)"
    print("  \(ok ? "✓" : "✗") \(name)\(suffix)")
}

/// 离屏异步回调等待：轮询条件直到成立或超时，避免固定 sleep 在慢机器上竞态失败。
@discardableResult
func waitUntil(timeout: TimeInterval = 2.0, _ condition: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while !condition() && Date() < deadline {
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
    }
    return condition()
}

private final class OffscreenAXBackend: AXWindowBackend {
    var isLive: Bool { false }
    var trusted: Bool = true
    var result: AXFetchResult = .unavailable
    var fetchCount: Int = 0

    func isAccessibilityTrusted() -> Bool { trusted }

    func fetchWindows(
        target: AXCaptureTarget,
        deadline: Date,
        cancellation: ReadCancellationToken,
        axTimeout: Float
    ) -> AXFetchResult {
        fetchCount += 1
        return result
    }
}

private struct OffscreenAXResponse {
    let status: AXError
    let value: CFTypeRef?
}

private final class OffscreenSelectionNode: AXSelectionNode {
    var role: String?
    var subrole: String?
    var attributes: [String: OffscreenAXResponse] = [:]
    var parameterized: [String: OffscreenAXResponse] = [:]
    var parent: OffscreenSelectionNode?
    var parentStatus: AXError?
    var window: OffscreenSelectionNode?
    var windowStatus: AXError?
    var requested: [String] = []
    var parentRequests = 0
    var onAccess: ((String) -> Void)?

    init(role: String? = nil, subrole: String? = nil) {
        self.role = role
        self.subrole = subrole
    }

    func copyAttribute(_ attribute: String, timeout: Float) -> (status: AXError, value: CFTypeRef?) {
        requested.append(attribute)
        onAccess?(attribute)
        if let explicit = attributes[attribute] {
            return (explicit.status, explicit.value)
        }
        if attribute == kAXRoleAttribute as String {
            guard let role else { return (.noValue, nil) }
            return (.success, role as CFTypeRef)
        }
        if attribute == kAXSubroleAttribute as String {
            guard let subrole else { return (.noValue, nil) }
            return (.success, subrole as CFTypeRef)
        }
        return (.attributeUnsupported, nil)
    }

    func copyParameterizedAttribute(
        _ attribute: String,
        parameter: CFTypeRef,
        timeout: Float
    ) -> (status: AXError, value: CFTypeRef?) {
        requested.append(attribute)
        onAccess?(attribute)
        if let explicit = parameterized[attribute] {
            return (explicit.status, explicit.value)
        }
        return (.attributeUnsupported, nil)
    }

    func parentNode(timeout: Float) -> (status: AXError, node: AXSelectionNode?) {
        parentRequests += 1
        if let parentStatus { return (parentStatus, nil) }
        if let parent { return (.success, parent) }
        return (.noValue, nil)
    }

    func windowNode(timeout: Float) -> (status: AXError, node: AXSelectionNode?) {
        if let windowStatus { return (windowStatus, nil) }
        if let window { return (.success, window) }
        return (.noValue, nil)
    }

    func isSameElement(as other: AXSelectionNode) -> Bool {
        (other as? OffscreenSelectionNode) === self
    }
}

func makeKeyEvent(
    windowNumber: Int,
    characters: String,
    keyCode: UInt16,
    modifiers: NSEvent.ModifierFlags = []
) -> NSEvent {
    NSEvent.keyEvent(
        with: .keyDown,
        location: .zero,
        modifierFlags: modifiers,
        timestamp: ProcessInfo.processInfo.systemUptime,
        windowNumber: windowNumber,
        context: nil,
        characters: characters,
        charactersIgnoringModifiers: characters.lowercased(),
        isARepeat: false,
        keyCode: keyCode
    )!
}

func makeEscEvent(windowNumber: Int, modifiers: NSEvent.ModifierFlags = []) -> NSEvent {
    makeKeyEvent(windowNumber: windowNumber, characters: "\u{1b}", keyCode: 53, modifiers: modifiers)
}

func makeF5Event(windowNumber: Int) -> NSEvent {
    let scalar = String(UnicodeScalar(NSF5FunctionKey)!)
    return makeKeyEvent(windowNumber: windowNumber, characters: scalar, keyCode: UInt16(kVK_F5), modifiers: [])
}

/// 仅供编辑快捷键分发测试：覆写 cut/copy/paste 防止触碰真实 NSPasteboard.general。
final class RecordingTextView: NSTextView {
    var cutCount = 0
    var copyCount = 0
    var pasteCount = 0
    var selectAllCount = 0

    override func cut(_ sender: Any?) { cutCount += 1 }
    override func copy(_ sender: Any?) { copyCount += 1 }
    override func paste(_ sender: Any?) { pasteCount += 1 }
    override func selectAll(_ sender: Any?) {
        selectAllCount += 1
        super.selectAll(sender)
    }
}

func makeController(
    text: String = "被选中的一段测试文字",
    installMonitor: Bool = false,
    sendHandler: ComposePanelController.SendHandler? = nil
) -> (ComposePanelController, SpyPanelDelegate) {
    let bots = [
        BotInfo(name: "主", directory: URL(fileURLWithPath: "/tmp/bot-main")),
        BotInfo(name: "开发", directory: URL(fileURLWithPath: "/tmp/bot-dev")),
    ]
    let context = ComposeContext(
        sourceAppName: "Safari",
        sourceAppIcon: nil,
        text: text,
        screenshot: nil,
        bots: bots,
        initialBot: "主",
        notice: nil,
        restoreApp: nil
    )
    let controller = ComposePanelController(context: context, sendHandler: sendHandler)
    let spy = SpyPanelDelegate()
    controller.delegate = spy
    controller.prepareOffscreenForTesting(origin: CGPoint(x: -10000, y: -10000), installMonitor: installMonitor)
    return (controller, spy)
}

// 必须先设为 .prohibited：不进 Dock、不激活、不弹窗。
let app = NSApplication.shared
app.setActivationPolicy(.prohibited)
AppProcessGuard.markProhibited(true)
AppMainMenu.install(on: app)

// 独立测试 defaults suite，绝不碰真实 com.onorca.entry（在 exit 前显式清理，不靠顶层 defer）。
let testSuiteName = "com.onorca.a2orca.test"
let testDefaults = UserDefaults(suiteName: testSuiteName)!
testDefaults.removePersistentDomain(forName: testSuiteName)
Settings.storage = testDefaults

func cleanupAndExit(_ code: Int32) -> Never {
    testDefaults.removePersistentDomain(forName: testSuiteName)
    exit(code)
}

print("A2Orca 离屏自动化测试（activationPolicy=.prohibited）")
print("")

// =========================================================================
// [1] ComposePanel Esc 闭环 + 中文输入法保护 + 发送中保护
// =========================================================================
print("[1] ComposePanel Esc 闭环 / IME 保护 / 发送中保护")

do {
    let (controller, spy) = makeController()
    let panel = controller.testPanel
    check("测试面板未上屏（isVisible == false）", !panel.isVisible)
    check("面板 level 为 .floating", panel.level == .floating)
    check(
        "面板 collectionBehavior 含 .canJoinAllSpaces 与 .fullScreenAuxiliary",
        panel.collectionBehavior.contains(.canJoinAllSpaces)
            && panel.collectionBehavior.contains(.fullScreenAuxiliary)
    )
    check("面板 canBecomeKey == true 且 canBecomeMain == false", panel.canBecomeKey && !panel.canBecomeMain)
    check("面板不使用 .nonactivatingPanel（避免键盘焦点滞留原 App）", !panel.styleMask.contains(.nonactivatingPanel))

    let tv = controller.testInstructionTextView
    check("输入框成为 firstResponder", panel.firstResponder === tv)

    panel.sendEvent(makeEscEvent(windowNumber: panel.windowNumber))
    check("正常状态：instructionTextView 焦点下 sendEvent(Esc) 立刻关闭并触发 cancel", spy.cancelCount == 1 && controller.isCancelled)
}

do {
    let (controller, spy) = makeController()
    let tv = controller.testInstructionTextView
    tv.keyDown(with: makeEscEvent(windowNumber: controller.testPanel.windowNumber))
    check("正常状态：instructionTextView.keyDown(Esc) 触发 cancel", spy.cancelCount == 1 && controller.isCancelled)
}

// complete: 误触发保护（F5 / ⌥Esc 绝不能关面板丢草稿）
do {
    let (controller, spy) = makeController(text: "重要草稿内容")
    let panel = controller.testPanel
    let tv = controller.testInstructionTextView
    tv.string = "未发出的指令"
    _ = panel.makeFirstResponder(tv)

    let plainEsc = makeEscEvent(windowNumber: panel.windowNumber)
    let optEsc = makeEscEvent(windowNumber: panel.windowNumber, modifiers: [.option])
    let f5 = makeF5Event(windowNumber: panel.windowNumber)

    check(
        "shouldTreatCommandAsEscape：cancelOperation 返回 true",
        ComposePanelController.shouldTreatCommandAsEscape(#selector(NSResponder.cancelOperation(_:)), currentEvent: nil)
    )
    check(
        "shouldTreatCommandAsEscape：complete: 无当前事件返回 false",
        !ComposePanelController.shouldTreatCommandAsEscape(#selector(NSResponder.complete(_:)), currentEvent: nil)
    )
    check(
        "shouldTreatCommandAsEscape：complete: + F5 返回 false",
        !ComposePanelController.shouldTreatCommandAsEscape(#selector(NSResponder.complete(_:)), currentEvent: f5)
    )
    check(
        "shouldTreatCommandAsEscape：complete: + ⌥Esc 返回 false",
        !ComposePanelController.shouldTreatCommandAsEscape(#selector(NSResponder.complete(_:)), currentEvent: optEsc)
    )
    check(
        "shouldTreatCommandAsEscape：complete: + 纯 Esc 返回 true",
        ComposePanelController.shouldTreatCommandAsEscape(#selector(NSResponder.complete(_:)), currentEvent: plainEsc)
    )

    tv.doCommand(by: #selector(NSResponder.complete(_:)))
    panel.sendEvent(optEsc)
    panel.sendEvent(f5)
    check(
        "F5 / ⌥Esc / 非纯 Esc 的 complete: 不关闭面板且草稿完整",
        spy.cancelCount == 0 && !controller.isCancelled
            && controller.testContentTextView.string == "重要草稿内容"
            && tv.string == "未发出的指令"
    )
}

// Local Esc monitor 真实测试（装 monitor → 经 NSApp.postEvent / nextEvent / sendEvent 喂事件 → 关面板并移除 monitor）
do {
    let (controller, spy) = makeController(installMonitor: true)
    let panel = controller.testPanel
    check("local monitor 测试：面板未上屏且 monitor 已安装", !panel.isVisible && controller.hasActiveEscapeMonitor)

    // 喂 ⌥Esc（windowNumber=0，只能靠 local monitor 触达）：monitor 放行，不关面板
    let optEsc = makeEscEvent(windowNumber: 0, modifiers: [.option])
    check("local monitor 对 ⌥Esc 返回原事件（不消费）", controller.processLocalMonitorEvent(optEsc) != nil)
    app.postEvent(optEsc, atStart: true)
    if let ev = app.nextEvent(matching: .keyDown, until: Date(timeIntervalSinceNow: 0.05), inMode: .default, dequeue: true) {
        app.sendEvent(ev)
    }
    check("local monitor 收到 ⌥Esc（经 NSApp.sendEvent）：不关面板且 monitor 保持安装", spy.cancelCount == 0 && controller.hasActiveEscapeMonitor)

    // 喂普通字母键 'a'：monitor 放行，不关面板
    let letterA = makeKeyEvent(windowNumber: 0, characters: "a", keyCode: UInt16(kVK_ANSI_A))
    check("local monitor 对普通键 'a' 返回原事件（不消费）", controller.processLocalMonitorEvent(letterA) != nil)
    app.postEvent(letterA, atStart: true)
    if let ev = app.nextEvent(matching: .keyDown, until: Date(timeIntervalSinceNow: 0.05), inMode: .default, dequeue: true) {
        app.sendEvent(ev)
    }
    check("local monitor 收到普通键 'a'（经 NSApp.sendEvent）：不关面板且 monitor 保持安装", spy.cancelCount == 0 && controller.hasActiveEscapeMonitor)

    // 喂纯 Esc（windowNumber=0，event.window == nil 且 panel 非 keyWindow，
    // 唯有真实 NSEvent.addLocalMonitorForEvents 回调能拦截并关面板）
    let plainEsc = makeEscEvent(windowNumber: 0)
    app.postEvent(plainEsc, atStart: true)
    let dequeued = app.nextEvent(matching: .keyDown, until: Date(timeIntervalSinceNow: 0.05), inMode: .default, dequeue: true)
    if let dequeued {
        app.sendEvent(dequeued)
    }
    check(
        "local monitor 收到纯 Esc（经 NSApp.postEvent→nextEvent→sendEvent）：真实拦截、触发 cancel 并移除 monitor",
        dequeued != nil && spy.cancelCount == 1 && controller.isCancelled && !controller.hasActiveEscapeMonitor,
        "dequeued=\(dequeued != nil) cancelCount=\(spy.cancelCount) monitor=\(controller.hasActiveEscapeMonitor)"
    )

    // 再单独验证 processLocalMonitorEvent 对纯 Esc 返回 nil（消费事件）
    let (controller2, spy2) = makeController(installMonitor: true)
    let consumed = controller2.processLocalMonitorEvent(makeEscEvent(windowNumber: 0))
    check("local monitor 对纯 Esc 返回 nil（消费事件）并卸载 monitor", consumed == nil && spy2.cancelCount == 1 && !controller2.hasActiveEscapeMonitor)
}

// NSApp.mainMenu 与面板内标准编辑快捷键（⌘V / ⌘C / ⌘X / ⌘A / ⌘Z / ⇧⌘Z）
do {
    check("NSApp.mainMenu 已装配", app.mainMenu != nil)
    let editMenu = app.mainMenu?.items.compactMap(\.submenu).first(where: { $0.title == "编辑" })
    let editKeys = Set((editMenu?.items ?? []).map(\.keyEquivalent))
    check(
        "Edit 菜单包含 ⌘Z / ⌘X / ⌘C / ⌘V / ⌘A",
        ["z", "x", "c", "v", "a"].allSatisfy { editKeys.contains($0) },
        "keys=\(editKeys)"
    )

    let (controller, _) = makeController()
    let panel = controller.testPanel
    let recorder = RecordingTextView(frame: NSRect(x: 0, y: 0, width: 200, height: 60))
    recorder.allowsUndo = true
    recorder.string = "hello world"
    panel.contentView?.addSubview(recorder)
    _ = panel.makeFirstResponder(recorder)

    let cmdA = makeKeyEvent(windowNumber: panel.windowNumber, characters: "a", keyCode: UInt16(kVK_ANSI_A), modifiers: [.command])
    let cmdC = makeKeyEvent(windowNumber: panel.windowNumber, characters: "c", keyCode: UInt16(kVK_ANSI_C), modifiers: [.command])
    let cmdX = makeKeyEvent(windowNumber: panel.windowNumber, characters: "x", keyCode: UInt16(kVK_ANSI_X), modifiers: [.command])
    let cmdV = makeKeyEvent(windowNumber: panel.windowNumber, characters: "v", keyCode: UInt16(kVK_ANSI_V), modifiers: [.command])
    let cmdZ = makeKeyEvent(windowNumber: panel.windowNumber, characters: "z", keyCode: UInt16(kVK_ANSI_Z), modifiers: [.command])
    let shiftCmdZ = makeKeyEvent(windowNumber: panel.windowNumber, characters: "Z", keyCode: UInt16(kVK_ANSI_Z), modifiers: [.command, .shift])

    check("面板 performKeyEquivalent 处理 ⌘A 并全选文本", panel.performKeyEquivalent(with: cmdA) && recorder.selectAllCount == 1 && recorder.selectedRange().length == "hello world".count)
    check("面板 performKeyEquivalent 处理 ⌘C", panel.performKeyEquivalent(with: cmdC) && recorder.copyCount == 1)
    check("面板 performKeyEquivalent 处理 ⌘X", panel.performKeyEquivalent(with: cmdX) && recorder.cutCount == 1)
    check("面板 performKeyEquivalent 处理 ⌘V", panel.performKeyEquivalent(with: cmdV) && recorder.pasteCount == 1)

    // 真实 instructionTextView 测 ⌘Z / ⇧⌘Z 撤销与重做（不碰系统剪贴板）
    let tv = controller.testInstructionTextView
    _ = panel.makeFirstResponder(tv)
    tv.insertText("abc", replacementRange: NSRange(location: 0, length: 0))
    check("真实输入框写入后为 abc", tv.string == "abc")
    check("面板 performKeyEquivalent 处理 ⌘Z 并撤销", panel.performKeyEquivalent(with: cmdZ) && tv.string == "")
    check("面板 performKeyEquivalent 处理 ⇧⌘Z 并重做", panel.performKeyEquivalent(with: shiftCmdZ) && tv.string == "abc")
}

// 发送快捷键映射：默认 Enter 与主发送按钮新建会话（newChat=true），⌘Enter 复用入口（newChat=false）
do {
    let (controller, _) = makeController()
    check(
        "面板底部快捷键提示写明 Enter 新建（自动路由）与 ⌘Enter 入口（固定入口）",
        controller.testShortcutHintText.contains("Enter 新建（自动路由）")
            && controller.testShortcutHintText.contains("⌘Enter 入口（固定入口）"),
        controller.testShortcutHintText
    )
    check(
        "3.2.0 面板默认不显示状态行（仅错误/提示/发送中时内联显示）",
        !controller.testStatusVisible && controller.testStatusText.isEmpty,
        "visible=\(controller.testStatusVisible) text=\(controller.testStatusText)"
    )
}

do {
    var captured: SendRequest?
    let (controller, _) = makeController(text: "测试选中文字") { req, completion in
        captured = req
        completion(SendOutcome(code: 0, stderr: "", stdout: "", timedOut: false))
    }
    let tv = controller.testInstructionTextView
    tv.string = "总结要点"
    _ = controller.textView(tv, doCommandBy: #selector(NSResponder.insertNewline(_:)))
    check(
        "按 Enter 发送：默认 newChat == true 且 from == app:a2orca",
        captured?.newChat == true && captured?.from == "app:a2orca",
        "captured=\(String(describing: captured))"
    )
}

do {
    var captured: SendRequest?
    let (controller, _) = makeController(text: "测试选中文字") { req, completion in
        captured = req
        completion(SendOutcome(code: 0, stderr: "", stdout: "", timedOut: false))
    }
    let panel = controller.testPanel
    let tv = controller.testInstructionTextView
    tv.string = "续聊到入口"
    _ = panel.makeFirstResponder(tv)
    let cmdEnter = makeKeyEvent(
        windowNumber: panel.windowNumber,
        characters: "\r",
        keyCode: UInt16(kVK_Return),
        modifiers: [.command]
    )
    let handled = panel.performKeyEquivalent(with: cmdEnter)
    check(
        "按 ⌘Enter 发送：newChat == false（复用入口）且 from == app:a2orca",
        handled && captured?.newChat == false && captured?.from == "app:a2orca",
        "handled=\(handled) captured=\(String(describing: captured))"
    )
}

do {
    var sentCount = 0
    let (controller, _) = makeController(text: "Shift+Enter 与 IME 保护测试") { _, completion in
        sentCount += 1
        completion(SendOutcome(code: 0, stderr: "", stdout: "", timedOut: false))
    }
    let panel = controller.testPanel
    let tv = controller.testInstructionTextView
    _ = panel.makeFirstResponder(tv)

    let plainEnter = makeKeyEvent(windowNumber: panel.windowNumber, characters: "\r", keyCode: UInt16(kVK_Return), modifiers: [])
    let shiftEnter = makeKeyEvent(windowNumber: panel.windowNumber, characters: "\r", keyCode: UInt16(kVK_Return), modifiers: [.shift])
    let cmdEnter = makeKeyEvent(windowNumber: panel.windowNumber, characters: "\r", keyCode: UInt16(kVK_Return), modifiers: [.command])

    // 1) ⇧Enter（instructionTextView 为 firstResponder）：绝不能被按钮 keyEquivalent 劫持发送
    let shiftHandled = panel.performKeyEquivalent(with: shiftEnter)
    check("⇧Enter（普通态）：performKeyEquivalent 返回 false 且不误发", !shiftHandled && sentCount == 0, "handled=\(shiftHandled) sent=\(sentCount)")

    // 2) ⇧Enter + IME 组字态
    tv.setMarkedText("zhong", selectedRange: NSRange(location: 5, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
    let shiftImeHandled = panel.performKeyEquivalent(with: shiftEnter)
    check("⇧Enter（IME 组字态）：performKeyEquivalent 返回 false 且不误发", !shiftImeHandled && sentCount == 0, "handled=\(shiftImeHandled) sent=\(sentCount)")

    // 3) 普通 Enter + IME 组字态
    tv.setMarkedText("zhong", selectedRange: NSRange(location: 5, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
    let enterImeHandled = panel.performKeyEquivalent(with: plainEnter)
    check("普通 Enter（IME 组字态）：performKeyEquivalent 返回 false 且不误发", !enterImeHandled && sentCount == 0, "handled=\(enterImeHandled) sent=\(sentCount)")

    // 4) ⌘Enter + IME 组字态
    tv.setMarkedText("zhong", selectedRange: NSRange(location: 5, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
    let cmdImeHandled = panel.performKeyEquivalent(with: cmdEnter)
    check("⌘Enter（IME 组字态）：performKeyEquivalent 返回 false 且不误发", !cmdImeHandled && sentCount == 0, "handled=\(cmdImeHandled) sent=\(sentCount)")
}

do {
    var captured: SendRequest?
    let (controller, _) = makeController(text: "点击按钮发送") { req, completion in
        captured = req
        completion(SendOutcome(code: 0, stderr: "", stdout: "", timedOut: false))
    }
    controller.testSendButton.performClick(nil)
    check(
        "点击主发送按钮：newChat == true 且 from == app:a2orca",
        captured?.newChat == true && captured?.from == "app:a2orca",
        "captured=\(String(describing: captured))"
    )
}

// Bridge.childEnvironment 前缀剔除全部非白名单 ORCA_* 变量（含 16 个已知键 + 未来未知键）
do {
    let polluted: [String: String] = [
        "HOME": "/Users/test",
        "PATH": "/usr/bin:/bin",
        "ORCA_TERMINAL_HANDLE": "structworker_fake",
        "ORCA_RUN_ID": "run_fake",
        "ORCA_DISPATCH_ID": "ctx_fake",
        "ORCA_TASK_ID": "task_fake",
        "ORCA_SESSION_ID": "sess_fake",
        "ORCA_AGENT_SESSION_ID": "agent_fake",
        "ORCA_CALLER_HANDLE": "caller_fake",
        "ORCA_PANE_KEY": "pane_fake",
        "ORCA_ENVIRONMENT": "remote_fake",
        "ORCA_PAIRING_CODE": "pair_fake",
        "ORCA_REMOTE_PAIRING": "1",
        "ORCA_USER_DATA_PATH": "/tmp/orca-data",
        "ORCA_STRUCTURED_SESSION": "1",
        "ORCA_AGENT_SESSION_SPAWN_TOKEN": "spawn_tok",
        "ORCA_BOT_TOOLS_TOKEN": "bot_tok",
        "ORCA_MCP_TOKEN": "mcp_tok",
        "ORCA_FUTURE_TEST_KEY": "future_val",
        "ORCA_CLI_COMMAND": "/opt/custom/orca",
        "ORCA_BIN": "/opt/custom/orca-bin",
    ]
    let cleaned = Bridge.childEnvironment(base: polluted)
    let leaked = cleaned.keys.filter { $0.hasPrefix("ORCA_") && !Bridge.preservedOrcaEnvKeys.contains($0) }
    check("Bridge.childEnvironment 前缀剔除全部非白名单 ORCA_*（含 16 已知键与 ORCA_FUTURE_TEST_KEY）", leaked.isEmpty, "leaked=\(leaked)")
    check(
        "Bridge.childEnvironment 保留 ORCA_CLI_COMMAND / ORCA_BIN / HOME / PATH",
        cleaned["ORCA_CLI_COMMAND"] == "/opt/custom/orca"
            && cleaned["ORCA_BIN"] == "/opt/custom/orca-bin"
            && cleaned["HOME"] == "/Users/test"
            && (cleaned["PATH"] ?? "").contains("/opt/homebrew/bin")
    )

    let newArgv = Bridge.arguments(for: SendRequest(bot: "主", text: "hi", files: [], instruction: "", sourceApp: "Safari", newChat: true))
    let reuseArgv = Bridge.arguments(for: SendRequest(bot: "主", text: "hi", files: [], instruction: "", sourceApp: "Safari", newChat: false))
    check("Bridge.arguments(newChat=true) 含 --from app:a2orca 与 --new-chat",
          newArgv.contains("--new-chat") && newArgv.contains("--from") && newArgv.contains("app:a2orca"),
          "\(newArgv)")
    check("Bridge.arguments(newChat=false) 含 --from app:a2orca 且不含 --new-chat",
          !reuseArgv.contains("--new-chat") && reuseArgv.contains("--from") && reuseArgv.contains("app:a2orca"),
          "\(reuseArgv)")
}

do {
    let (controller, spy) = makeController()
    let sendButton = controller.testSendButton
    _ = controller.testPanel.makeFirstResponder(sendButton)
    controller.testPanel.sendEvent(makeEscEvent(windowNumber: controller.testPanel.windowNumber))
    check("正常状态：焦点在发送按钮时按 Esc 触发 cancel", spy.cancelCount == 1 && controller.isCancelled)
}

do {
    let (controller, spy) = makeController()
    controller.testPanel.cancelOperation(nil)
    check("正常状态：panel.cancelOperation 触发 cancel", spy.cancelCount == 1 && controller.isCancelled)
}

// 中文输入法组字保护
do {
    check(
        "纯函数判定：hasMarkedText=true 时返回 .passToInputMethod",
        ComposePanelController.evaluateEscAction(hasMarkedText: true, isSending: false) == .passToInputMethod
    )
    check(
        "纯函数判定：hasMarkedText=true 且 isSending=true 时仍优先 .passToInputMethod",
        ComposePanelController.evaluateEscAction(hasMarkedText: true, isSending: true) == .passToInputMethod
    )
    check(
        "纯函数判定：isSending=true 时返回 .blockedWhileSending",
        ComposePanelController.evaluateEscAction(hasMarkedText: false, isSending: true) == .blockedWhileSending
    )
    check(
        "纯函数判定：正常状态返回 .closePanel",
        ComposePanelController.evaluateEscAction(hasMarkedText: false, isSending: false) == .closePanel
    )

    // 分别独立验证每条 Esc 路径在 hasMarkedText()==true 时都不会关面板
    do {
        let (controller, spy) = makeController()
        let panel = controller.testPanel
        let tv = controller.testInstructionTextView
        tv.setMarkedText("zhongwen", selectedRange: NSRange(location: 8, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        check("真实 NSTextView 已进入 hasMarkedText() == true 状态", tv.hasMarkedText())
        let esc = makeEscEvent(windowNumber: panel.windowNumber)
        let pkeHandled = panel.performKeyEquivalent(with: esc)
        check("IME 组字态 performKeyEquivalent(Esc)：返回 false 交还输入法且不关面板", !pkeHandled && spy.cancelCount == 0 && !controller.isCancelled)
        panel.sendEvent(esc)
        check("IME 组字态 panel.sendEvent(Esc)：绝不关闭面板", spy.cancelCount == 0 && !controller.isCancelled, "cancelCount=\(spy.cancelCount)")
    }

    do {
        let (controller, spy) = makeController()
        let panel = controller.testPanel
        let tv = controller.testInstructionTextView
        tv.setMarkedText("zhongwen", selectedRange: NSRange(location: 8, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        tv.keyDown(with: makeEscEvent(windowNumber: panel.windowNumber))
        check("IME 组字态 instructionTextView.keyDown(Esc)：绝不关闭面板", spy.cancelCount == 0 && !controller.isCancelled)
    }

    do {
        let (controller, spy) = makeController()
        let panel = controller.testPanel
        let tv = controller.testInstructionTextView
        tv.setMarkedText("zhongwen", selectedRange: NSRange(location: 8, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        tv.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
        check("IME 组字态 doCommand(cancelOperation:) 不关闭面板", spy.cancelCount == 0 && !controller.isCancelled, "hasMarked=\(tv.hasMarkedText())")
        tv.setMarkedText("zhongwen", selectedRange: NSRange(location: 8, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        tv.doCommand(by: #selector(NSResponder.complete(_:)))
        check("IME 组字态 doCommand(complete:) 不关闭面板", spy.cancelCount == 0 && !controller.isCancelled, "hasMarked=\(tv.hasMarkedText())")
        tv.setMarkedText("zhongwen", selectedRange: NSRange(location: 8, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        panel.cancelOperation(nil)
        check("IME 组字态 panel.cancelOperation 不关闭面板", spy.cancelCount == 0 && !controller.isCancelled, "hasMarked=\(tv.hasMarkedText())")

        // 取消组字后，再按 Esc 必须立刻关闭
        tv.unmarkText()
        check("unmarkText 后 hasMarkedText() == false", !tv.hasMarkedText())
        panel.sendEvent(makeEscEvent(windowNumber: panel.windowNumber))
        check("IME 结束组字后再按 Esc 立刻关闭", spy.cancelCount == 1 && controller.isCancelled)
    }
}

// 发送中保护（不误关、不丢草稿；失败后恢复 Esc 可关）
do {
    var pendingCompletion: ((SendOutcome) -> Void)?
    let (controller, spy) = makeController(text: "重要选中文字") { _, completion in
        pendingCompletion = completion
    }
    let panel = controller.testPanel
    let tv = controller.testInstructionTextView
    tv.string = "请帮我精炼成三条要点"

    // 按 Enter 发起发送（不跑真实桥，停留在 sending=true）
    _ = controller.textView(tv, doCommandBy: #selector(NSResponder.insertNewline(_:)))
    check("发起发送后 isSending == true", controller.isSending)

    let esc = makeEscEvent(windowNumber: panel.windowNumber)
    panel.sendEvent(esc)
    tv.keyDown(with: esc)
    panel.cancelOperation(nil)
    check(
        "发送中按 Esc：不关闭面板、不触发 cancel",
        spy.cancelCount == 0 && !controller.isCancelled && controller.isSending
    )
    check(
        "发送中按 Esc：选中文字与指令草稿完好",
        controller.testContentTextView.string == "重要选中文字"
            && controller.testInstructionTextView.string == "请帮我精炼成三条要点"
    )
    check(
        "发送中按 Esc：状态行提示发送中暂不关闭",
        controller.testStatusText.contains("发送中")
    )

    // 模拟桥失败返回（exit 1）
    pendingCompletion?(SendOutcome(code: 1, stderr: "模拟网络错误", stdout: "", timedOut: false))
    let waitDeadline = Date().addingTimeInterval(0.5)
    while controller.isSending && Date() < waitDeadline {
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
    }
    check("发送失败后 isSending == false 且草稿保留", !controller.isSending && tv.string == "请帮我精炼成三条要点",
          "isSending=\(controller.isSending) tv=\(tv.string) status=\(controller.testStatusText)")

    // 失败后 Esc 可以关闭
    panel.sendEvent(esc)
    check("发送失败后再按 Esc 可以关闭面板", spy.cancelCount == 1 && controller.isCancelled,
          "cancelCount=\(spy.cancelCount) isSending=\(controller.isSending)")
}

// exit 2（已入队 outbox）后 Esc 可关、发送按钮禁用
do {
    var pendingCompletion: ((SendOutcome) -> Void)?
    let (controller, spy) = makeController(text: "待入队内容") { _, completion in
        pendingCompletion = completion
    }
    let tv = controller.testInstructionTextView
    _ = controller.textView(tv, doCommandBy: #selector(NSResponder.insertNewline(_:)))
    pendingCompletion?(SendOutcome(code: 2, stderr: "orca 未运行", stdout: "", timedOut: false))
    let qDeadline = Date().addingTimeInterval(0.5)
    while controller.isSending && Date() < qDeadline {
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
    }
    check("exit 2 后 isSending == false 且状态提示已入队", !controller.isSending && controller.testStatusText.contains("outbox"))
    controller.testPanel.sendEvent(makeEscEvent(windowNumber: controller.testPanel.windowNumber))
    check("exit 2 后按 Esc 可正常关闭面板", spy.cancelCount == 1 && controller.isCancelled)
}

print("")

// =========================================================================
// [2] 双击 Option 检测器 + 「双击 ⌥ 一键通吃」触发策略 + reading 状态机
// =========================================================================
print("[2] DoubleTapOptionDetector / 双击 ⌥ 一键通吃 / reading 状态机")

// 2.0 DoubleTapOptionDetector 全套纯逻辑单测
do {
    // 左 Option 正常双击
    var d = DoubleTapOptionDetector()
    check("左 ⌥ down1 不触发", !d.handleFlagsChanged(keyCode: 58, modifierFlags: [.option], timestamp: 1.00))
    check("左 ⌥ up1 不触发", !d.handleFlagsChanged(keyCode: 58, modifierFlags: [], timestamp: 1.12))
    check("左 ⌥ down2 不触发", !d.handleFlagsChanged(keyCode: 58, modifierFlags: [.option], timestamp: 1.25))
    check("左 ⌥ up2 触发双击", d.handleFlagsChanged(keyCode: 58, modifierFlags: [], timestamp: 1.35))

    // 冷却期（0.50s）内三击 / 抖动绝不二次触发
    check("冷却期内 down3 不触发", !d.handleFlagsChanged(keyCode: 58, modifierFlags: [.option], timestamp: 1.45))
    check("冷却期内 up3 不触发", !d.handleFlagsChanged(keyCode: 58, modifierFlags: [], timestamp: 1.52))
    check("冷却期内 down4 不触发", !d.handleFlagsChanged(keyCode: 58, modifierFlags: [.option], timestamp: 1.60))
    check("冷却期内 up4 不触发", !d.handleFlagsChanged(keyCode: 58, modifierFlags: [], timestamp: 1.70))

    // 冷却期过后（> 1.35 + 0.50 = 1.85）右 Option（keyCode=61）双击正常触发（即使开着 CapsLock）
    check("冷却期后右 ⌥ down1（带 CapsLock）", !d.handleFlagsChanged(keyCode: 61, modifierFlags: [.option, .capsLock], timestamp: 2.00))
    check("冷却期后右 ⌥ up1", !d.handleFlagsChanged(keyCode: 61, modifierFlags: [.capsLock], timestamp: 2.10))
    check("冷却期后右 ⌥ down2", !d.handleFlagsChanged(keyCode: 61, modifierFlags: [.option, .capsLock], timestamp: 2.25))
    check("冷却期后右 ⌥ up2 触发双击", d.handleFlagsChanged(keyCode: 61, modifierFlags: [.capsLock], timestamp: 2.34))

    // 长按超时（> 0.35s）不触发
    var dHold = DoubleTapOptionDetector()
    _ = dHold.handleFlagsChanged(keyCode: 58, modifierFlags: [.option], timestamp: 10.00)
    _ = dHold.handleFlagsChanged(keyCode: 58, modifierFlags: [], timestamp: 10.45) // 0.45s > 0.35s
    _ = dHold.handleFlagsChanged(keyCode: 58, modifierFlags: [.option], timestamp: 10.55)
    check("第一次长按超时（0.45s > 0.35s）不触发", !dHold.handleFlagsChanged(keyCode: 58, modifierFlags: [], timestamp: 10.65))

    // 第二次长按超时（> 0.35s）不触发
    var dHold2 = DoubleTapOptionDetector()
    _ = dHold2.handleFlagsChanged(keyCode: 58, modifierFlags: [.option], timestamp: 10.00)
    _ = dHold2.handleFlagsChanged(keyCode: 58, modifierFlags: [], timestamp: 10.10)
    _ = dHold2.handleFlagsChanged(keyCode: 58, modifierFlags: [.option], timestamp: 10.20)
    check("第二次长按超时（0.40s > 0.35s）不触发", !dHold2.handleFlagsChanged(keyCode: 58, modifierFlags: [], timestamp: 10.60))

    // 两次间隔超时（> 0.35s）不触发，且第二下自动作为新序列的第一下
    var dGap = DoubleTapOptionDetector()
    _ = dGap.handleFlagsChanged(keyCode: 58, modifierFlags: [.option], timestamp: 20.00)
    _ = dGap.handleFlagsChanged(keyCode: 58, modifierFlags: [], timestamp: 20.10)
    _ = dGap.handleFlagsChanged(keyCode: 58, modifierFlags: [.option], timestamp: 20.60) // 间隔 0.50s > 0.35s
    check("间隔超时（0.50s > 0.35s）第二下不触发", !dGap.handleFlagsChanged(keyCode: 58, modifierFlags: [], timestamp: 20.70))
    // 紧接再敲一下应与 20.60-20.70 构成有效双击
    _ = dGap.handleFlagsChanged(keyCode: 58, modifierFlags: [.option], timestamp: 20.85)
    check("间隔超时后的新首击紧跟第二击可正常触发", dGap.handleFlagsChanged(keyCode: 58, modifierFlags: [], timestamp: 20.95))

    // 夹杂其他修饰键（⌥⌘ / ⌥⇧ / ⌥⌃ / fn）立即重置不误触发
    for (label, extraMod) in [("⌥⌘", NSEvent.ModifierFlags.command), ("⌥⇧", .shift), ("⌥⌃", .control), ("⌥+fn", .function)] {
        var dm = DoubleTapOptionDetector()
        _ = dm.handleFlagsChanged(keyCode: 58, modifierFlags: [.option], timestamp: 30.00)
        _ = dm.handleFlagsChanged(keyCode: 55, modifierFlags: [.option, extraMod], timestamp: 30.05)
        _ = dm.handleFlagsChanged(keyCode: 55, modifierFlags: [.option], timestamp: 30.10)
        _ = dm.handleFlagsChanged(keyCode: 58, modifierFlags: [], timestamp: 30.15)
        _ = dm.handleFlagsChanged(keyCode: 58, modifierFlags: [.option], timestamp: 30.25)
        check("夹杂 \(label) 组合键：重置状态机绝不误触发", !dm.handleFlagsChanged(keyCode: 58, modifierFlags: [], timestamp: 30.32))
    }

    // 夹杂普通按键 keyDown（如 ⌥+← / ⌥+e）立即重置
    var dk = DoubleTapOptionDetector()
    _ = dk.handleFlagsChanged(keyCode: 58, modifierFlags: [.option], timestamp: 40.00)
    dk.handleKeyDown()
    _ = dk.handleFlagsChanged(keyCode: 58, modifierFlags: [], timestamp: 40.10)
    _ = dk.handleFlagsChanged(keyCode: 58, modifierFlags: [.option], timestamp: 40.20)
    check("夹杂普通键 keyDown（如 ⌥+←）：重置状态机绝不误触发", !dk.handleFlagsChanged(keyCode: 58, modifierFlags: [], timestamp: 40.28))

    // 两次单敲之间夹杂打字 keyDown 也重置
    var dkMid = DoubleTapOptionDetector()
    _ = dkMid.handleFlagsChanged(keyCode: 58, modifierFlags: [.option], timestamp: 41.00)
    _ = dkMid.handleFlagsChanged(keyCode: 58, modifierFlags: [], timestamp: 41.08)
    dkMid.handleKeyDown()
    _ = dkMid.handleFlagsChanged(keyCode: 58, modifierFlags: [.option], timestamp: 41.18)
    check("两次 ⌥ 之间夹杂 keyDown：重置状态机绝不误触发", !dkMid.handleFlagsChanged(keyCode: 58, modifierFlags: [], timestamp: 41.25))

    // 夹杂鼠标按下（⌥+拖拽）立即重置
    var dMouse = DoubleTapOptionDetector()
    _ = dMouse.handleFlagsChanged(keyCode: 58, modifierFlags: [.option], timestamp: 50.00)
    dMouse.handleMouseDown()
    _ = dMouse.handleFlagsChanged(keyCode: 58, modifierFlags: [], timestamp: 50.10)
    _ = dMouse.handleFlagsChanged(keyCode: 58, modifierFlags: [.option], timestamp: 50.20)
    check("夹杂鼠标按下（⌥+拖拽）：重置状态机绝不误触发", !dMouse.handleFlagsChanged(keyCode: 58, modifierFlags: [], timestamp: 50.28))

    // 左右 Option 重叠按防误触：左 down → 右 down → 右 up → 左 up → 再单按一次 绝不误触发
    var dOverlap = DoubleTapOptionDetector()
    check("重叠按：左 ⌥ down", !dOverlap.handleFlagsChanged(keyCode: 58, modifierFlags: [.option], timestamp: 60.00))
    check("重叠按：右 ⌥ down（双键同时按下立即重置）", !dOverlap.handleFlagsChanged(keyCode: 61, modifierFlags: [.option], timestamp: 60.05))
    check("重叠按：右 ⌥ up（左键仍按着，仍带 .option）", !dOverlap.handleFlagsChanged(keyCode: 61, modifierFlags: [.option], timestamp: 60.10))
    check("重叠按：左 ⌥ up（全部松开，不记作有效首击）", !dOverlap.handleFlagsChanged(keyCode: 58, modifierFlags: [], timestamp: 60.15))
    check("重叠按后再单按一次左 ⌥ down", !dOverlap.handleFlagsChanged(keyCode: 58, modifierFlags: [.option], timestamp: 60.22))
    check("重叠按后再单按一次左 ⌥ up：绝不误触发双击", !dOverlap.handleFlagsChanged(keyCode: 58, modifierFlags: [], timestamp: 60.28))
}

// 2.1 未授辅助功能 + 未授录屏：绝不弹面板也不进截图，仅轻量通知
do {
    var openedPanels = 0
    var startedShots = 0
    var notifications: [(String, String)] = []
    var promptCount = 0

    let coordinator = TextTriggerCoordinator(
        isBlocked: { false },
        isAccessibilityTrusted: { false },
        isScreenCaptureGranted: { false },
        promptAccessibility: { promptCount += 1 },
        readSelection: { _, _, _ in fatalError("未授权时不该读选区") },
        openPanel: { _, _, _, _ in openedPanels += 1 },
        startScreenshot: { _ in startedShots += 1 },
        notify: { title, msg in notifications.append((title, msg)) }
    )
    coordinator.trigger(source: .doubleTapOption, isFrontmostSelf: false)
    check("未授辅助功能+无录屏双击 ⌥：绝不开面板、不进截图", openedPanels == 0 && startedShots == 0)
    check("未授辅助功能+无录屏双击 ⌥：触发非阻塞权限提示", promptCount == 1)
    check("未授辅助功能+无录屏双击 ⌥：发送轻量通知", notifications.count == 1 && notifications[0].1.contains("辅助功能"))
    check("未授辅助功能+无录屏双击 ⌥：isReading 保持 false", !coordinator.isReading)
}

// 2.1b 未授辅助功能但已授录屏（autoAppShot=false）：直接进入框选截图并轻量提示补授辅助功能
do {
    var openedPanels = 0
    var shotNotices: [String?] = []
    let coordinator = TextTriggerCoordinator(
        isBlocked: { false },
        isAccessibilityTrusted: { false },
        isScreenCaptureGranted: { true },
        isAutoAppShotEnabled: { false },
        promptAccessibility: { },
        readSelection: { _, _, _ in fatalError("未授辅助功能时不该读选区") },
        openPanel: { _, _, _, _ in openedPanels += 1 },
        startScreenshot: { notice in shotNotices.append(notice) },
        notify: { _, _ in }
    )
    coordinator.trigger(source: .doubleTapOption, isFrontmostSelf: false)
    check("未授辅助功能但有录屏双击 ⌥（autoAppShot=false）：不弹空面板，直接切入框选截图并带提示",
          openedPanels == 0 && shotNotices.count == 1 && (shotNotices[0]?.contains("辅助功能") == true))
}

// 2.2 已授辅助功能 + 有录屏 + autoAppShot=false + 读到空/全空白/nil：一键切入框选截图，绝不弹空面板
for (label, sample) in [("nil", Optional<String>.none), ("空串", ""), ("全空白换行", "   \n\t  ")] {
    var openedPanels = 0
    var startedShots = 0
    var notifications = 0
    let coordinator = TextTriggerCoordinator(
        isBlocked: { false },
        isAccessibilityTrusted: { true },
        isScreenCaptureGranted: { true },
        isAutoAppShotEnabled: { false },
        promptAccessibility: { },
        readSelection: { _, _, _ in sample },
        openPanel: { _, _, _, _ in openedPanels += 1 },
        startScreenshot: { _ in startedShots += 1 },
        notify: { _, _ in notifications += 1 },
        readQueue: .global(qos: .userInitiated),
        mainQueue: .main
    )
    coordinator.trigger(source: .doubleTapOption, isFrontmostSelf: false)
    let deadline = Date().addingTimeInterval(1.0)
    while coordinator.isReading && Date() < deadline {
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
    }
    check("双击 ⌥ 读到 \(label)（已授录屏、autoAppShot=false）：自动进入框选截图、绝不弹空面板",
          openedPanels == 0 && startedShots == 1 && notifications == 0 && !coordinator.isReading)
}

// 2.2b 已授辅助功能 + 无录屏 + 读到空：仅发轻量通知提示开启录屏，绝不弹空面板也不强开截图
do {
    var openedPanels = 0
    var startedShots = 0
    var notifications: [(String, String)] = []
    let coordinator = TextTriggerCoordinator(
        isBlocked: { false },
        isAccessibilityTrusted: { true },
        isScreenCaptureGranted: { false },
        isAutoAppShotEnabled: { false },
        promptAccessibility: { },
        readSelection: { _, _, _ in nil },
        openPanel: { _, _, _, _ in openedPanels += 1 },
        startScreenshot: { _ in startedShots += 1 },
        notify: { title, msg in notifications.append((title, msg)) },
        readQueue: .global(qos: .userInitiated),
        mainQueue: .main
    )
    coordinator.trigger(source: .doubleTapOption, isFrontmostSelf: false)
    let deadline = Date().addingTimeInterval(1.0)
    while coordinator.isReading && Date() < deadline {
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
    }
    check("双击 ⌥ 无选字且无录屏权限：仅发轻量通知、绝不弹空面板",
          openedPanels == 0 && startedShots == 0 && notifications.count == 1 && notifications[0].1.contains("屏幕录制"))
}

// 2.3 已授辅助功能双击 ⌥ 抓到有效选中文字：直接打开文字派活面板且保留原缩进
do {
    var openedText: String?
    var openedNotice: String?
    var openedRestore: Bool?
    var startedShots = 0
    var notifications = 0
    let coordinator = TextTriggerCoordinator(
        isBlocked: { false },
        isAccessibilityTrusted: { true },
        isScreenCaptureGranted: { true },
        isAutoAppShotEnabled: { false },
        promptAccessibility: { },
        readSelection: { _, _, _ in "  let x = 1\n  let y = 2" },
        openPanel: { text, _, notice, shouldRestore in
            openedText = text
            openedNotice = notice
            openedRestore = shouldRestore
        },
        startScreenshot: { _ in startedShots += 1 },
        notify: { _, _ in notifications += 1 }
    )
    coordinator.trigger(source: .doubleTapOption, isFrontmostSelf: false)
    let deadline = Date().addingTimeInterval(1.0)
    while openedText == nil && Date() < deadline {
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
    }
    check("双击 ⌥ 抓到有效文字：打开文字面板且保留原始缩进、不进截图", openedText == "  let x = 1\n  let y = 2" && startedShots == 0)
    check("双击 ⌥ 抓到有效文字：无多余 notice、无通知、归还焦点标志为 true", openedNotice == nil && notifications == 0 && openedRestore == true)
    check("双击 ⌥ 抓到有效文字：reading 复位为 false", !coordinator.isReading)
}

// 2.4 手动入口（控制台「试着派活」/ 菜单）：未授权或空选区允许打开手输面板
do {
    var openedText: String?
    var openedNotice: String?
    let coordinator = TextTriggerCoordinator(
        isBlocked: { false },
        isAccessibilityTrusted: { false },
        isScreenCaptureGranted: { false },
        promptAccessibility: { },
        readSelection: { _, _, _ in nil },
        openPanel: { text, _, notice, _ in openedText = text; openedNotice = notice },
        startScreenshot: { _ in },
        notify: { _, _ in }
    )
    coordinator.trigger(source: .manual, isFrontmostSelf: true)
    check("手动入口（未授权）：允许打开手输面板并带提示", openedText == "" && (openedNotice?.contains("手输") == true))
}

do {
    var openedText: String?
    var openedNotice: String?
    var readCalled = false
    let coordinator = TextTriggerCoordinator(
        isBlocked: { false },
        isAccessibilityTrusted: { true },
        isScreenCaptureGranted: { true },
        promptAccessibility: { },
        readSelection: { _, _, _ in readCalled = true; return "" },
        openPanel: { text, _, notice, _ in openedText = text; openedNotice = notice },
        startScreenshot: { _ in },
        notify: { _, _ in }
    )
    // 当从控制台点击「试着派活」时前台是本 App 自己，不应在自己身上模拟 ⌘C
    coordinator.trigger(source: .manual, isFrontmostSelf: true)
    check("手动入口（前台为本 App）：跳过跨进程读选区直接开手输面板", !readCalled && openedText == "" && openedNotice != nil)
}

// 2.5 readingSelection 超时看门狗防卡死 + 取消令牌 + 过期回调丢弃
do {
    let gate = SelectionReadGate(queue: .main)
    var timedOut = 0
    let ticket1 = gate.begin(timeout: 0.08) { timedOut += 1 }
    check("SelectionReadGate 首次 begin 成功且 isReading == true", ticket1 != nil && gate.isReading)
    check("SelectionReadGate 初始 cancellation.isCancelled == false", ticket1?.cancellation.isCancelled == false)
    check("SelectionReadGate 读取期间重入 begin 返回 nil", gate.begin(timeout: 0.08) { } == nil)

    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.14))
    check("SelectionReadGate 超时后自动复位 isReading == false 并触发超时回调", !gate.isReading && timedOut == 1)
    check("SelectionReadGate 超时后自动标记 cancellation.isCancelled == true", ticket1?.cancellation.isCancelled == true)
    check("SelectionReadGate 过期 token 的 finish 返回 false（丢弃迟到结果）", !gate.finish(token: ticket1!.id))

    let ticket2 = gate.begin(timeout: 0.5) { timedOut += 1 }
    check("SelectionReadGate 超时复位后下次触发可正常进入", ticket2 != nil && gate.isReading)
    check("SelectionReadGate 正常 finish 返回 true 且复位 isReading", gate.finish(token: ticket2!.id) && !gate.isReading)
}

// 2.5b TextTriggerCoordinator 端到端超时恢复 + 后台取消令牌生效 + 迟到结果丢弃
do {
    var openedTexts: [String] = []
    var notifications: [(String, String)] = []
    var shouldHang = true
    var sawCancelInHungRead = false
    let coordinator = TextTriggerCoordinator(
        isBlocked: { false },
        isAccessibilityTrusted: { true },
        isScreenCaptureGranted: { true },
        promptAccessibility: { },
        readSelection: { _, _, cancellation in
            if shouldHang {
                let end = Date().addingTimeInterval(0.25)
                while Date() < end {
                    if cancellation.isCancelled {
                        sawCancelInHungRead = true
                        return nil
                    }
                    usleep(10_000)
                }
                return "迟到的过期选区"
            }
            return "恢复后的新选区"
        },
        openPanel: { text, _, _, _ in openedTexts.append(text) },
        startScreenshot: { _ in },
        notify: { title, msg in notifications.append((title, msg)) },
        readQueue: DispatchQueue(label: "com.onorca.a2orca.test.hang", attributes: .concurrent),
        mainQueue: .main,
        readTimeout: 0.06
    )

    coordinator.trigger(source: .doubleTapOption, isFrontmostSelf: false)
    let t1 = Date().addingTimeInterval(0.35)
    while coordinator.isReading && Date() < t1 {
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
    }
    check("读选区卡死超时：isReading 自动复位为 false", !coordinator.isReading)
    check("读选区卡死超时：发超时通知且不开面板", notifications.count == 1 && openedTexts.isEmpty)

    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.12))
    check("读选区超时后后台线程收到 cancellation.isCancelled 立即中止且不补弹面板", sawCancelInHungRead && openedTexts.isEmpty)

    // 下一次双击 ⌥ 正常恢复
    shouldHang = false
    coordinator.trigger(source: .doubleTapOption, isFrontmostSelf: false)
    let t2 = Date().addingTimeInterval(0.5)
    while openedTexts.isEmpty && Date() < t2 {
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
    }
    check("超时恢复后下一次双击 ⌥ 正常读选区并开面板", openedTexts == ["恢复后的新选区"] && !coordinator.isReading)
}

// 2.6 SystemNotifier AppleScript 转义（先截断后转义，防止尾部反斜杠炸脚本）
do {
    let longEvil = String(repeating: "a", count: 159) + "\\\"quoted\"\nline2"
    let script = SystemNotifier.appleScript(title: "A2\"Orca\\", message: longEvil)
    check("SystemNotifier 脚本包含 display notification", script.hasPrefix("display notification \""))
    check("SystemNotifier 换行被拍平且不包含未转义双引号", !script.contains("\n"))
    // 159 个 a + 1 个 \ 截断到 160 字符后再转义，尾部应是成对的 \\" with title，绝不会是单个悬挂 \"
    check(
        "SystemNotifier 截断在转义之前，尾部反斜杠成对转义（不会悬挂）",
        script.contains("a\\\\\" with title \"A2'Orca\\\\\""),
        script
    )
}

print("")

// =========================================================================
// [3] SelectionReader 与 PasteboardSnapshot（私有剪贴板，不碰系统剪贴板）
// =========================================================================
print("[3] SelectionReader 选区校验与私有剪贴板还原")

check("SelectionReader.isValidSelection 拒绝 nil", !SelectionReader.isValidSelection(nil))
check("SelectionReader.isValidSelection 拒绝空串", !SelectionReader.isValidSelection(""))
check("SelectionReader.isValidSelection 拒绝全空白/换行", !SelectionReader.isValidSelection("  \t\n\r "))
check("SelectionReader.isValidSelection 接受有效文本", SelectionReader.isValidSelection("  hello  "))

// AX 选区策略（3.5.4 Shift Left 契约）：
// 只有 AX 明确确认有真实文本选区（range.length > 0）且上下文安全时才允许 ⌘C 回退；
// .confirmedEmpty / .unavailable 绝不调用 copyFallback（零键盘合成、零剪贴板读写）。
do {
    var fallbackCalls = 0
    let hit = SelectionReader.readSelection(
        probeAX: { .text("AX 选区") },
        copyFallback: { fallbackCalls += 1; return "不应调用" }
    )
    check("AX 返回 .text：直接返回且不触发 ⌘C 回退", hit == "AX 选区" && fallbackCalls == 0)

    let empty = SelectionReader.readSelection(
        probeAX: { .confirmedEmpty },
        copyFallback: { fallbackCalls += 1; return "误复制整行" }
    )
    check("AX 返回 .confirmedEmpty（range.length==0）：明确判空并跳过 ⌘C 回退", empty == nil && fallbackCalls == 0)

    let unavailable = SelectionReader.readSelection(
        probeAX: { .unavailable },
        copyFallback: { fallbackCalls += 1; return "不应复制" }
    )
    check("AX 返回 .unavailable：无真实选区/不安全上下文，绝不回退 ⌘C", unavailable == nil && fallbackCalls == 0)

    let fallback = SelectionReader.readSelection(
        probeAX: { .copyFallbackAllowed },
        copyFallback: { fallbackCalls += 1; return "⌘C 读到的选区" }
    )
    check("AX 明确有真实选区但取不到文本：仅此分支回退执行 ⌘C", fallback == "⌘C 读到的选区" && fallbackCalls == 1)

    var secureFallbackCalls = 0
    let secure = SelectionReader.readSelection(
        probeAX: { .copyFallbackAllowed },
        secureInputActive: true,
        copyFallback: { secureFallbackCalls += 1; return "不应复制" }
    )
    check("Secure Event Input（密码框）激活：即使 AX 有选区也绝不合成 ⌘C", secure == nil && secureFallbackCalls == 0)

    // 复现两类真实事故的 AX 观测：
    // 1) Preview 锁定 PDF：焦点 AXGroup（AXSharedDocumentContainer），SelectedText=.noValue，SelectedTextRange=.attributeUnsupported
    // 2) 微信图片查看器：焦点 AXImage/AXGroup，无文本选区属性
    let lockedPDFObs = AXSelectionObservation(
        role: "AXGroup",
        selectedTextStatus: .noValue,
        selectedText: nil,
        selectedRangeStatus: .attributeUnsupported,
        selectedRangeLength: nil
    )
    let wechatImageObs = AXSelectionObservation(
        role: "AXImage",
        selectedTextStatus: .attributeUnsupported,
        selectedText: nil,
        selectedRangeStatus: .attributeUnsupported,
        selectedRangeLength: nil
    )
    let secureFieldObs = AXSelectionObservation(
        role: "AXSecureTextField",
        selectedTextStatus: .success,
        selectedText: "secret",
        selectedRangeStatus: .success,
        selectedRangeLength: 6
    )
    let modalAncestorObs = AXSelectionObservation(role: "AXSheet")
    let rangeOnlyObs = AXSelectionObservation(
        role: "AXWebArea",
        selectedTextStatus: .attributeUnsupported,
        selectedText: nil,
        selectedRangeStatus: .success,
        selectedRangeLength: 5,
        rangedTextStatus: .attributeUnsupported,
        rangedText: nil
    )
    let rangeWithTextObs = AXSelectionObservation(
        role: "AXWebArea",
        selectedTextStatus: .attributeUnsupported,
        selectedText: nil,
        selectedRangeStatus: .success,
        selectedRangeLength: 5,
        rangedTextStatus: .success,
        rangedText: "抓到的文本"
    )
    let unlockedPreviewObs = AXSelectionObservation(
        role: "AXGroup",
        selectedTextStatus: .success,
        selectedText: "解锁 PDF 选区",
        selectedRangeStatus: .attributeUnsupported,
        selectedRangeLength: nil
    )

    let lockedResult = SelectionReader.readSelection(
        probeAX: { SelectionReader.classifyAXSelectionChain([lockedPDFObs, AXSelectionObservation(role: "AXWindow")]) },
        copyFallback: { fallbackCalls += 1; return "不应复制" }
    )
    check("Preview 锁定 PDF（AXGroup 无选区）：判定 .unavailable 且绝不调用 ⌘C 回退", lockedResult == nil && fallbackCalls == 1)

    let wechatResult = SelectionReader.readSelection(
        probeAX: { SelectionReader.classifyAXSelectionChain([wechatImageObs]) },
        copyFallback: { fallbackCalls += 1; return "不应复制" }
    )
    check("微信图片查看器（AXImage 无文字选区）：判定 .unavailable 且绝不调用 ⌘C 回退", wechatResult == nil && fallbackCalls == 1)

    check(
        "安全禁区判定：密码框即使带选区也只返回 .unavailable（不读密码不复制）",
        SelectionReader.classifyAXSelectionChain([secureFieldObs]) == .unavailable
    )
    check(
        "安全禁区判定：选区位于 AXSheet/AXDialog 模态弹窗内禁止复制回退",
        SelectionReader.classifyAXSelectionChain([rangeOnlyObs, modalAncestorObs]) == .unavailable
    )
    check(
        "正常应用保留：Preview 解锁 PDF 的 AXSelectedText 直接返回 .text",
        SelectionReader.classifyAXSelectionChain([unlockedPreviewObs]) == .text("解锁 PDF 选区")
    )
    check(
        "正常应用保留：WebArea 仅有 SelectedTextRange 时用 StringForRange 取文本，取不到才允许复制回退",
        SelectionReader.classifyAXSelectionChain([rangeWithTextObs]) == .text("抓到的文本")
            && SelectionReader.classifyAXSelectionChain([rangeOnlyObs]) == .copyFallbackAllowed
    )

    // 收紧 .confirmedEmpty 判定：仅原生单一文本控件（AXTextField / AXTextArea / AXComboBox）
    // 且 kAXSelectedTextAttribute=.success 返回空串 + kAXSelectedTextRangeAttribute=.success 且 length==0
    check(
        "confirmedEmpty 判定：AXTextField 双确认空 → .confirmedEmpty",
        SelectionReader.classifyEmptyAXSelection(
            role: "AXTextField",
            selectedTextStatus: .success,
            selectedText: "",
            selectedRangeStatus: .success,
            selectedRangeLength: 0
        ) == .confirmedEmpty
    )
    check(
        "confirmedEmpty 判定：AXTextArea 双确认空 → .confirmedEmpty",
        SelectionReader.classifyEmptyAXSelection(
            role: "AXTextArea",
            selectedTextStatus: .success,
            selectedText: "",
            selectedRangeStatus: .success,
            selectedRangeLength: 0
        ) == .confirmedEmpty
    )
    check(
        "confirmedEmpty 判定：AXComboBox 双确认空 → .confirmedEmpty",
        SelectionReader.classifyEmptyAXSelection(
            role: "AXComboBox",
            selectedTextStatus: .success,
            selectedText: "",
            selectedRangeStatus: .success,
            selectedRangeLength: 0
        ) == .confirmedEmpty
    )
    check(
        "confirmedEmpty 判定：AXWebArea 即使 range==0 也必须返回 .unavailable（不走 ⌘C 回退）",
        SelectionReader.classifyEmptyAXSelection(
            role: "AXWebArea",
            selectedTextStatus: .success,
            selectedText: "",
            selectedRangeStatus: .success,
            selectedRangeLength: 0
        ) == .unavailable
    )
    check(
        "confirmedEmpty 判定：AXGroup 即使 range==0 也必须返回 .unavailable（不走 ⌘C 回退）",
        SelectionReader.classifyEmptyAXSelection(
            role: "AXGroup",
            selectedTextStatus: .success,
            selectedText: "",
            selectedRangeStatus: .success,
            selectedRangeLength: 0
        ) == .unavailable
    )
    check(
        "confirmedEmpty 判定：AXTextField 但 AXSelectedText 失败/不支持 → .unavailable",
        SelectionReader.classifyEmptyAXSelection(
            role: "AXTextField",
            selectedTextStatus: .attributeUnsupported,
            selectedText: nil,
            selectedRangeStatus: .success,
            selectedRangeLength: 0
        ) == .unavailable
    )
    check(
        "confirmedEmpty 判定：AXTextField 但 range.length > 0 → .unavailable",
        SelectionReader.classifyEmptyAXSelection(
            role: "AXTextField",
            selectedTextStatus: .success,
            selectedText: "",
            selectedRangeStatus: .success,
            selectedRangeLength: 5
        ) == .unavailable
    )
}

// 独立复审补充：AXSubrole 安全门、真实弹窗、marker/ranges 支持与精确回退安全策略。
do {
    let realisticSecure = AXSelectionObservation(
        role: "AXTextField",
        subrole: "AXSecureTextField",
        selectedTextStatus: .success,
        selectedText: "hunter2",
        selectedRangeStatus: .success,
        selectedRangeLength: 7,
        rangedTextStatus: .success,
        rangedText: "hunter2",
        markerRangeStatus: .success,
        markerTextStatus: .success,
        markerText: "hunter2",
        selectedRangesStatus: .success,
        selectedRangesLengths: [7],
        selectedRangesTextStatus: .success,
        selectedRangesText: "hunter2"
    )
    check(
        "AXSubrole：真实密码框（AXTextField + AXSecureTextField）所有选区文字均不采信，判 .unavailable",
        SelectionReader.classifyAXSelectionChain([realisticSecure]) == .unavailable
            && SelectionReader.classifyElementSelection(realisticSecure) == .unavailable
            && SelectionReader.classifyAXSelectionChain([AXSelectionObservation(role: "AXSecureTextField", selectedTextStatus: .success, selectedText: "x", selectedRangeStatus: .success, selectedRangeLength: 1)]) == .unavailable
    )

    let rangeOnlyObs2 = AXSelectionObservation(
        role: "AXWebArea",
        selectedTextStatus: .attributeUnsupported,
        selectedText: nil,
        selectedRangeStatus: .success,
        selectedRangeLength: 5,
        rangedTextStatus: .attributeUnsupported,
        rangedText: nil
    )
    let modalDialogObs = AXSelectionObservation(role: "AXWindow", subrole: "AXDialog")
    let modalSystemObs = AXSelectionObservation(role: "AXWindow", subrole: "AXSystemDialog")
    let modalTextObs = AXSelectionObservation(
        role: "AXTextArea",
        selectedTextStatus: .success,
        selectedText: "对话框里的文字"
    )
    check(
        "AXSubrole：真实弹窗 AXWindow + AXDialog/AXSystemDialog 禁用复制回退，文字节点在弹窗内也不放行",
        SelectionReader.classifyAXSelectionChain([rangeOnlyObs2, modalDialogObs], appBundleIdentifier: "com.google.Chrome") == .unavailable
            && SelectionReader.classifyAXSelectionChain([rangeOnlyObs2, modalSystemObs], appBundleIdentifier: "com.google.Chrome") == .unavailable
            && SelectionReader.classifyAXSelectionChain([modalTextObs, modalDialogObs], appBundleIdentifier: "com.apple.TextEdit") == .unavailable
    )

    let safariMarker = AXSelectionObservation(
        role: "AXWebArea",
        markerRangeStatus: .success,
        markerTextStatus: .success,
        markerText: "Safari marker 选区"
    )
    let safariEmptyMarker = AXSelectionObservation(
        role: "AXWebArea",
        markerRangeStatus: .success,
        markerTextStatus: .success,
        markerText: ""
    )
    let selectedRanges = AXSelectionObservation(
        role: "AXWebArea",
        selectedRangesStatus: .success,
        selectedRangesLengths: [3, 4],
        selectedRangesTextStatus: .success,
        selectedRangesText: "多选一\n多选二"
    )
    check(
        "AX 选区支持：Safari MarkerRange 与 SelectedTextRanges 返回文字；容器角色空 marker/ranges 不判 confirmedEmpty",
        SelectionReader.classifyAXSelectionChain([safariMarker], appBundleIdentifier: "com.apple.Safari") == .text("Safari marker 选区")
            && SelectionReader.classifyAXSelectionChain([safariEmptyMarker], appBundleIdentifier: "com.apple.Safari") == .copyFallbackAllowed
            && SelectionReader.classifyAXSelectionChain([selectedRanges], appBundleIdentifier: "com.google.Chrome") == .text("多选一\n多选二")
            && SelectionReader.classifyAXSelectionChain([AXSelectionObservation(role: "AXWebArea", selectedRangesStatus: .success, selectedRangesLengths: [])], appBundleIdentifier: "com.google.Chrome") == .copyFallbackAllowed
    )

    let previewUnlocked = AXSelectionObservation(
        role: "AXGroup",
        selectedTextStatus: .success,
        selectedText: "解锁 PDF 选区"
    )
    let previewLocked = AXSelectionObservation(
        role: "AXGroup",
        selectedTextStatus: .noValue,
        selectedRangeStatus: .attributeUnsupported
    )
    let wechatImage = AXSelectionObservation(role: "AXImage")
    let unknownContainer = AXSelectionObservation(role: "AXGroup")
    check(
        "精确回退策略：Chrome/Electron AXWebArea 与终端允许 ⌘C；Preview 完全禁回退；图片查看器/未知容器禁回退",
        SelectionReader.classifyAXSelectionChain([rangeOnlyObs2], appBundleIdentifier: "com.google.Chrome") == .copyFallbackAllowed
            && SelectionReader.classifyAXSelectionChain([AXSelectionObservation(role: "AXWebArea")], appBundleIdentifier: "com.bytedance.feishu") == .copyFallbackAllowed
            && SelectionReader.classifyAXSelectionChain([AXSelectionObservation(role: "AXTextArea")], appBundleIdentifier: "com.apple.Terminal") == .copyFallbackAllowed
            && SelectionReader.classifyAXSelectionChain([AXSelectionObservation(role: "AXGroup")], appBundleIdentifier: "com.googlecode.iterm2") == .copyFallbackAllowed
            && SelectionReader.classifyAXSelectionChain([AXSelectionObservation(role: "AXGroup")], appBundleIdentifier: "com.mitchellh.ghostty") == .copyFallbackAllowed
            && SelectionReader.classifyAXSelectionChain([previewUnlocked], appBundleIdentifier: "com.apple.Preview") == .text("解锁 PDF 选区")
            && SelectionReader.classifyAXSelectionChain([previewLocked, AXSelectionObservation(role: "AXWindow")], appBundleIdentifier: "com.apple.Preview") == .unavailable
            && SelectionReader.classifyAXSelectionChain([rangeOnlyObs2], appBundleIdentifier: "com.apple.Preview") == .unavailable
            && SelectionReader.classifyAXSelectionChain([wechatImage], appBundleIdentifier: "com.tencent.xinWeChat") == .unavailable
            && SelectionReader.classifyAXSelectionChain([unknownContainer], appBundleIdentifier: "com.example.unknown") == .unavailable
    )

    // 仪器化探针：真实密码框 subrole 只读 role+subrole，不尝试任何选区属性读取。
    let secureNode = OffscreenSelectionNode(role: "AXTextField", subrole: "AXSecureTextField")
    secureNode.parent = OffscreenSelectionNode(role: "AXWindow", subrole: "AXDialog")
    let secureProbe = SelectionReader.probeSelectionChain(from: secureNode, appBundleIdentifier: "com.google.Chrome")
    check(
        "AX 遍历安全门：密码框 subrole 只请求 AXRole+AXSubrole，绝不读取 SelectedText/SelectedTextRange/StringForRange/MarkerRanges",
        secureProbe == .unavailable
            && secureNode.requested == [kAXRoleAttribute as String, kAXSubroleAttribute as String]
            && secureNode.parentRequests == 0
    )

    // 真实 marker range / selected ranges 属性经由仪器化节点读取。
    let markerNode = OffscreenSelectionNode(role: "AXWebArea")
    markerNode.attributes[kAXSelectedTextMarkerRangeAttribute as String] = OffscreenAXResponse(status: .success, value: "marker-range" as CFTypeRef)
    markerNode.parameterized[kAXStringForTextMarkerRangeParameterizedAttribute as String] = OffscreenAXResponse(status: .success, value: "Safari 文本" as CFTypeRef)
    let markerProbe = SelectionReader.probeSelectionChain(from: markerNode, appBundleIdentifier: "com.apple.Safari")
    check(
        "AX 遍历读取 SelectedTextMarkerRange 并用 StringForTextMarkerRange 取回文字",
        markerProbe == .text("Safari 文本")
            && markerNode.requested.contains(kAXSelectedTextMarkerRangeAttribute as String)
            && markerNode.requested.contains(kAXStringForTextMarkerRangeParameterizedAttribute as String)
    )

    let rangeNode = OffscreenSelectionNode(role: "AXTextArea")
    var cfRange = CFRange(location: 0, length: 4)
    let axRange = AXValueCreate(.cfRange, &cfRange) as CFTypeRef
    rangeNode.attributes[kAXSelectedTextRangeAttribute as String] = OffscreenAXResponse(status: .success, value: axRange)
    rangeNode.parameterized[kAXStringForRangeParameterizedAttribute as String] = OffscreenAXResponse(status: .success, value: "范围文本" as CFTypeRef)
    let rangeProbe = SelectionReader.probeSelectionChain(from: rangeNode, appBundleIdentifier: "com.apple.TextEdit")
    check(
        "AX 遍历读取 SelectedTextRange 并用 StringForRange 取回文字",
        rangeProbe == .text("范围文本")
            && rangeNode.requested.contains(kAXStringForRangeParameterizedAttribute as String)
    )

    let rangesNode = OffscreenSelectionNode(role: "AXWebArea")
    let rangesArray = [axRange] as CFArray
    rangesNode.attributes[kAXSelectedTextRangesAttribute as String] = OffscreenAXResponse(status: .success, value: rangesArray)
    rangesNode.parameterized[kAXStringForRangeParameterizedAttribute as String] = OffscreenAXResponse(status: .success, value: "多范围文本" as CFTypeRef)
    let rangesProbe = SelectionReader.probeSelectionChain(from: rangesNode, appBundleIdentifier: "com.google.Chrome")
    check(
        "AX 遍历读取 SelectedTextRanges 并用 StringForRange 取回文字",
        rangesProbe == .text("多范围文本")
            && rangesNode.requested.contains(kAXSelectedTextRangesAttribute as String)
    )

    // 深层祖先模态（>6 层）+ 错误早退 + 循环守卫。
    let deepDialog = OffscreenSelectionNode(role: "AXWindow", subrole: "AXDialog")
    var deep = deepDialog
    var deepNodes: [OffscreenSelectionNode] = [deepDialog]
    for _ in 0..<12 {
        let group = OffscreenSelectionNode(role: "AXGroup")
        group.parent = deep
        deep = group
        deepNodes.append(group)
    }
    let deepFocus = OffscreenSelectionNode(role: "AXGroup")
    deepFocus.parent = deep
    deepNodes.append(deepFocus)
    let deepProbe = SelectionReader.probeSelectionChain(from: deepFocus, appBundleIdentifier: "com.google.Chrome")
    let deepParentRequests = deepNodes.reduce(0) { $0 + $1.parentRequests }
    check(
        "AX 遍历祖先深度 >6：深层 AXWindow + AXDialog 仍判 .unavailable",
        deepProbe == .unavailable && deepParentRequests > 6
    )

    let cycleNode = OffscreenSelectionNode(role: "AXGroup")
    cycleNode.parent = cycleNode
    check(
        "AX 遍历循环守卫：自循环父节点不死循环",
        SelectionReader.probeSelectionChain(from: cycleNode) == .unavailable
            && cycleNode.requested.filter { $0 == kAXRoleAttribute as String }.count == 1
    )

    let abortNode = OffscreenSelectionNode(role: "AXGroup")
    abortNode.attributes[kAXRoleAttribute as String] = OffscreenAXResponse(status: .invalidUIElement, value: nil)
    check(
        "AX 遍历错误早退：.invalidUIElement 立即中断且不继续读属性",
        SelectionReader.probeSelectionChain(from: abortNode) == .unavailable
            && abortNode.requested == [kAXRoleAttribute as String]
    )

    var fakeClock = Date(timeIntervalSince1970: 5000)
    var budgetNodes: [OffscreenSelectionNode] = []
    for index in 0..<24 {
        let node = OffscreenSelectionNode(role: "AXGroup")
        node.onAccess = { _ in fakeClock = fakeClock.addingTimeInterval(0.15) }
        budgetNodes.append(node)
        if index > 0 { budgetNodes[index - 1].parent = node }
    }
    let budgetProbe = SelectionReader.probeSelectionChain(
        from: budgetNodes[0],
        deadline: Date(timeIntervalSince1970: 5000.5),
        now: { fakeClock }
    )
    check(
        "AX 遍历总时间预算：deadline 前提前停止，不遍历完整链条",
        budgetProbe == .unavailable && budgetNodes.filter { !$0.requested.isEmpty }.count < budgetNodes.count
    )

    check(
        "Chromium/Electron AX 打开开关按 bundle 限制且按 PID 缓存",
        SelectionReader.shouldAttemptAXAccessibilityEnabler(bundleIdentifier: "com.google.Chrome")
            && !SelectionReader.shouldAttemptAXAccessibilityEnabler(bundleIdentifier: "com.apple.Safari")
            && SelectionReader.claimAXAccessibilityEnablerAttempt(pid: -515151)
            && !SelectionReader.claimAXAccessibilityEnablerAttempt(pid: -515151)
    )
}

// 独立复审（Eggbot）：容器空标记不判空 / malformed SelectedTextRanges / parent 状态 fail-closed /
// 找到文本后祖先不再查选区属性 / 无焦点元素回退（Chromium/GPU 终端/WeChat/模态安全门）/ enabler 超时重算。
do {
    // (3a) Canvas / Feishu / Notion / iframe / 白名单 Web 的容器空 marker/ranges 不能判 confirmedEmpty，仍允许回退。
    let containerEmptyMarker = AXSelectionObservation(
        role: "AXGroup",
        markerRangeStatus: .success,
        markerTextStatus: .success,
        markerText: ""
    )
    let containerEmptyRanges = AXSelectionObservation(
        role: "AXGroup",
        selectedRangesStatus: .success,
        selectedRangesLengths: []
    )
    let webEmptyMarker = AXSelectionObservation(
        role: "AXWebArea",
        markerRangeStatus: .success,
        markerTextStatus: .success,
        markerText: ""
    )
    let webEmptyRanges = AXSelectionObservation(
        role: "AXWebArea",
        selectedRangesStatus: .success,
        selectedRangesLengths: []
    )
    check(
        "confirmedEmpty 仅限单一文本控件：Canvas/iframe/Feishu/Notion/白名单 Web 容器空 marker/ranges 仍允许回退",
        SelectionReader.classifyAXSelectionChain([containerEmptyMarker], appBundleIdentifier: "com.google.Chrome") == .copyFallbackAllowed
            && SelectionReader.classifyAXSelectionChain([containerEmptyRanges], appBundleIdentifier: "com.google.Chrome") == .copyFallbackAllowed
            && SelectionReader.classifyAXSelectionChain([containerEmptyMarker], appBundleIdentifier: "com.bytedance.feishu") == .copyFallbackAllowed
            && SelectionReader.classifyAXSelectionChain([containerEmptyRanges], appBundleIdentifier: "notion.id") == .copyFallbackAllowed
            && SelectionReader.classifyAXSelectionChain([webEmptyMarker], appBundleIdentifier: "com.apple.Safari") == .copyFallbackAllowed
            && SelectionReader.classifyAXSelectionChain([webEmptyRanges], appBundleIdentifier: "com.google.Chrome") == .copyFallbackAllowed
            && SelectionReader.classifyAXSelectionChain([AXSelectionObservation(role: "AXTextArea", markerRangeStatus: .success, markerTextStatus: .success, markerText: "")]) == .confirmedEmpty
            && SelectionReader.classifyAXSelectionChain([AXSelectionObservation(role: "AXTextArea", selectedRangesStatus: .success, selectedRangesLengths: [])]) == .confirmedEmpty
    )

    // (3b) selectedRangesText 为空但 lengths 为正 / markerText=="" 但 SelectedTextRange 正长度，都不能误判空。
    let rangesPositiveTextEmpty = AXSelectionObservation(
        role: "AXTextArea",
        selectedRangesStatus: .success,
        selectedRangesLengths: [5],
        selectedRangesTextStatus: .success,
        selectedRangesText: ""
    )
    let markerEmptyPositiveRange = AXSelectionObservation(
        role: "AXTextArea",
        selectedRangeStatus: .success,
        selectedRangeLength: 5,
        markerRangeStatus: .success,
        markerTextStatus: .success,
        markerText: ""
    )
    check(
        "空选区反例：lengths=[5]+text=\"\" 与 markerText=\"\"+正 rangeLength 均不判 confirmedEmpty",
        SelectionReader.classifyAXSelectionChain([rangesPositiveTextEmpty]) == .copyFallbackAllowed
            && SelectionReader.classifyAXSelectionChain([markerEmptyPositiveRange]) == .copyFallbackAllowed
            && !SelectionReader.confirmsEmptySelection(rangesPositiveTextEmpty)
            && !SelectionReader.confirmsEmptySelection(markerEmptyPositiveRange)
    )

    // (3c) 非空但不可解析的 CFArray 不能退化成 lengths=[] 判空；>16 条也不设 lengths。
    let malformedNode = OffscreenSelectionNode(role: "AXTextArea")
    let malformedArray = NSMutableArray()
    malformedArray.add("not-a-range")
    malformedArray.add(NSNumber(value: 9))
    malformedNode.attributes[kAXSelectedTextRangesAttribute as String] = OffscreenAXResponse(status: .success, value: malformedArray)
    let malformedProbe = SelectionReader.probeSelectionChain(from: malformedNode, appBundleIdentifier: "com.apple.TextEdit")
    var zeroRangeValues: [CFTypeRef] = []
    for _ in 0..<17 {
        var range = CFRange(location: 0, length: 0)
        zeroRangeValues.append(AXValueCreate(.cfRange, &range) as CFTypeRef)
    }
    let tooManyRangesNode = OffscreenSelectionNode(role: "AXTextArea")
    tooManyRangesNode.attributes[kAXSelectedTextRangesAttribute as String] = OffscreenAXResponse(status: .success, value: (zeroRangeValues as CFArray))
    let tooManyRangesProbe = SelectionReader.probeSelectionChain(from: tooManyRangesNode, appBundleIdentifier: "com.apple.TextEdit")
    check(
        "malformed / 超 16 条 SelectedTextRanges 不设置 lengths，不得误判 confirmedEmpty",
        malformedProbe == .copyFallbackAllowed
            && tooManyRangesProbe == .copyFallbackAllowed
    )

    // (1) parentNode 状态丢失导致 fail-open：.cannotComplete / .invalidUIElement / .apiDisabled 必须 .unavailable（即使已读到文本）。
    var parentAbortOkay = true
    for status in [AXError.cannotComplete, .invalidUIElement, .apiDisabled] {
        let node = OffscreenSelectionNode(role: "AXGroup")
        node.attributes[kAXSelectedTextAttribute as String] = OffscreenAXResponse(status: .success, value: "祖先状态失败也不能放行" as CFTypeRef)
        node.parentStatus = status
        if SelectionReader.probeSelectionChain(from: node, appBundleIdentifier: "com.google.Chrome") != .unavailable {
            parentAbortOkay = false
        }
    }
    check("AXParent 返回 .cannotComplete/.invalidUIElement/.apiDisabled → .unavailable（fail-closed，不因已有文字放行）", parentAbortOkay)

    // (1) 直接检查焦点元素 kAXWindowAttribute：窗口是模态弹窗或窗口查询中止时 fail-closed。
    let modalDialogWindow = OffscreenSelectionNode(role: "AXWindow", subrole: "AXDialog")
    let modalWindowFocus = OffscreenSelectionNode(role: "AXGroup")
    modalWindowFocus.attributes[kAXSelectedTextAttribute as String] = OffscreenAXResponse(status: .success, value: "弹窗内文字" as CFTypeRef)
    modalWindowFocus.window = modalDialogWindow
    let sheetWindow = OffscreenSelectionNode(role: "AXSheet")
    let sheetWindowFocus = OffscreenSelectionNode(role: "AXGroup")
    sheetWindowFocus.window = sheetWindow
    let abortWindowFocus = OffscreenSelectionNode(role: "AXGroup")
    abortWindowFocus.windowStatus = .cannotComplete
    check(
        "焦点元素 kAXWindowAttribute 直接检查：AXSheet/AXDialog 窗口或窗口查询中止 → .unavailable",
        SelectionReader.probeSelectionChain(from: modalWindowFocus, appBundleIdentifier: "com.apple.TextEdit") == .unavailable
            && SelectionReader.probeSelectionChain(from: sheetWindowFocus, appBundleIdentifier: "com.apple.TextEdit") == .unavailable
            && SelectionReader.probeSelectionChain(from: abortWindowFocus, appBundleIdentifier: "com.apple.TextEdit") == .unavailable
    )

    // (2) 找到文本后：当前节点不再查剩余选区属性；祖先只读 role+subrole+parent，绝不查选区属性；安全门继续扫完整链。
    let rootWindow = OffscreenSelectionNode(role: "AXWindow")
    var deepest = rootWindow
    var ancestors: [OffscreenSelectionNode] = []
    for _ in 0..<6 {
        let group = OffscreenSelectionNode(role: "AXGroup")
        group.parent = deepest
        deepest = group
        ancestors.append(group)
    }
    let textFocus = OffscreenSelectionNode(role: "AXTextArea")
    textFocus.parent = deepest
    textFocus.attributes[kAXSelectedTextAttribute as String] = OffscreenAXResponse(status: .success, value: "已选文字" as CFTypeRef)
    let textProbe = SelectionReader.probeSelectionChain(from: textFocus, appBundleIdentifier: "com.google.Chrome")
    let selectionAttributes: Set<String> = [
        kAXSelectedTextAttribute as String,
        kAXSelectedTextRangeAttribute as String,
        kAXStringForRangeParameterizedAttribute as String,
        kAXSelectedTextMarkerRangeAttribute as String,
        kAXStringForTextMarkerRangeParameterizedAttribute as String,
        kAXSelectedTextRangesAttribute as String,
    ]
    let ancestorRequested = ([rootWindow] + ancestors).flatMap { $0.requested }
    let ancestorSelectionQueries = ancestorRequested.filter { selectionAttributes.contains($0) }
    let ancestorNonRoleQueries = ancestorRequested.filter { $0 != kAXRoleAttribute as String && $0 != kAXSubroleAttribute as String }
    let focusSelectionQueries = textFocus.requested.filter { selectionAttributes.contains($0) }
    check(
        "找到有效选中文字后：当前节点跳过剩余选区属性，祖先只读 role+subrole（0 次选区属性查询，<=3 IPC/层）",
        textProbe == .text("已选文字")
            && focusSelectionQueries == [kAXSelectedTextAttribute as String]
            && ancestorSelectionQueries.isEmpty
            && ancestorNonRoleQueries.isEmpty
            && ancestors.allSatisfy { $0.requested.count <= 2 }
    )
    let modalAboveText = OffscreenSelectionNode(role: "AXWindow", subrole: "AXDialog")
    let textUnderModal = OffscreenSelectionNode(role: "AXTextArea")
    textUnderModal.parent = modalAboveText
    textUnderModal.attributes[kAXSelectedTextAttribute as String] = OffscreenAXResponse(status: .success, value: "弹窗内文字" as CFTypeRef)
    check(
        "找到文本后安全门仍扫祖先：深层模态弹窗仍判 .unavailable",
        SelectionReader.probeSelectionChain(from: textUnderModal, appBundleIdentifier: "com.google.Chrome") == .unavailable
    )

    // (4) AXAccessibilityEnabler 每次 Set 前重算剩余超时；预算耗尽后跳过后续 Set。
    var remainingTimeouts: [Float?] = [0.5, 0.15]
    var timeoutAssignments: [Float] = []
    var enabledAttributes: [String] = []
    let enablerResults = AXAccessibilityEnabler.enable(
        element: 0,
        remainingTimeout: { remainingTimeouts.isEmpty ? nil : remainingTimeouts.removeFirst() },
        setTimeout: { _, timeout in timeoutAssignments.append(timeout) },
        setValue: { _, attribute in enabledAttributes.append(attribute); return true }
    )
    var expiredRemaining: [Float?] = [0.2, nil]
    var expiredSetCalls: [String] = []
    let expiredResults = AXAccessibilityEnabler.enable(
        element: 0,
        remainingTimeout: { expiredRemaining.isEmpty ? nil : expiredRemaining.removeFirst() },
        setTimeout: { _, _ in },
        setValue: { _, attribute in expiredSetCalls.append(attribute); return true }
    )
    check(
        "AXAccessibilityEnabler 两个 Set 之间重算剩余超时，预算耗尽后不再发 Set",
        timeoutAssignments == [0.5, 0.15]
            && enabledAttributes == AXAccessibilityEnabler.attributeNames
            && enablerResults.values.allSatisfy { $0 }
            && expiredSetCalls == ["AXManualAccessibility"]
            && expiredResults["AXEnhancedUserInterface"] == false
    )

    // (4) WeChat 精确区分聊天窗（允许回退）与图片查看器（禁止回退），不整包加白名单。
    let wechatChat = AXWindowCharacteristics(role: "AXWindow", title: "微信")
    let wechatContactChat = AXWindowCharacteristics(role: "AXWindow", title: "项目群")
    let wechatImageViewer = AXWindowCharacteristics(role: "AXWindow", title: "图片查看")
    let wechatBubble = AXSelectionObservation(role: "AXGroup", selectedTextStatus: .noValue, selectedRangeStatus: .attributeUnsupported)
    let wechatStaticBubble = AXSelectionObservation(role: "AXStaticText")
    let wechatImageContainer = AXSelectionObservation(role: "AXGroup", title: "图片")
    check(
        "WeChat 聊天文字（非 AXTextArea 气泡）允许回退；图片查看器 / AXImage / 无窗口特征一律禁止；不整包加入白名单",
        SelectionReader.classifyAXSelectionChain([wechatBubble], appBundleIdentifier: "com.tencent.xinWeChat", windowContext: wechatChat) == .copyFallbackAllowed
            && SelectionReader.classifyAXSelectionChain([wechatStaticBubble], appBundleIdentifier: "com.tencent.xinWeChat", windowContext: wechatContactChat) == .copyFallbackAllowed
            && SelectionReader.classifyAXSelectionChain([wechatBubble], appBundleIdentifier: "com.tencent.xinWeChat", windowContext: wechatImageViewer) == .unavailable
            && SelectionReader.classifyAXSelectionChain([AXSelectionObservation(role: "AXImage")], appBundleIdentifier: "com.tencent.xinWeChat", windowContext: wechatChat) == .unavailable
            && SelectionReader.classifyAXSelectionChain([wechatImageContainer], appBundleIdentifier: "com.tencent.xinWeChat", windowContext: wechatChat) == .unavailable
            && SelectionReader.classifyAXSelectionChain([wechatBubble], appBundleIdentifier: "com.tencent.xinWeChat", windowContext: nil) == .unavailable
            && !SelectionReader.isCopyFallbackSafeBundle("com.tencent.xinWeChat")
    )

    // (4) 无焦点元素（首次触发 Chromium/Electron、GPU 终端）经 kAXFocusedWindowAttribute 安全门回退。
    let safeWindowNode = OffscreenSelectionNode(role: "AXWindow")
    let safeWindowInspection = SelectionReader.inspectFocusedWindow(
        fetchWindow: { _ in (.success, safeWindowNode) },
        cancellation: ReadCancellationToken(),
        deadline: Date().addingTimeInterval(1)
    )
    let wechatWindowNode = OffscreenSelectionNode(role: "AXWindow")
    wechatWindowNode.attributes[kAXTitleAttribute as String] = OffscreenAXResponse(status: .success, value: "微信" as CFTypeRef)
    let wechatWindowInspection = SelectionReader.inspectFocusedWindow(
        fetchWindow: { _ in (.success, wechatWindowNode) },
        includeTitle: true
    )
    let wechatImageViewerNode = OffscreenSelectionNode(role: "AXWindow")
    wechatImageViewerNode.attributes[kAXTitleAttribute as String] = OffscreenAXResponse(status: .success, value: "图片查看" as CFTypeRef)
    let wechatImageViewerInspection = SelectionReader.inspectFocusedWindow(
        fetchWindow: { _ in (.success, wechatImageViewerNode) },
        includeTitle: true
    )
    let modalWindowNode = OffscreenSelectionNode(role: "AXWindow", subrole: "AXDialog")
    let modalWindowInspection = SelectionReader.inspectFocusedWindow(
        fetchWindow: { _ in (.success, modalWindowNode) }
    )
    let sheetWindowNode = OffscreenSelectionNode(role: "AXSheet")
    let sheetWindowInspection = SelectionReader.inspectFocusedWindow(
        fetchWindow: { _ in (.success, sheetWindowNode) }
    )
    let abortWindowInspection = SelectionReader.inspectFocusedWindow(
        fetchWindow: { _ in (.cannotComplete, nil) }
    )
    let chromeAllowed = SelectionReader.resolveNoFocusedElementFallback(
        focusedElementStatus: .noValue,
        bundleIdentifier: "com.google.Chrome",
        windowInspection: safeWindowInspection,
        secureInputActive: false
    )
    let electronAllowed = SelectionReader.resolveNoFocusedElementFallback(
        focusedElementStatus: .attributeUnsupported,
        bundleIdentifier: "com.bytedance.feishu",
        windowInspection: safeWindowInspection,
        secureInputActive: false
    )
    let gpuTerminalsAllowed = ["org.alacritty", "net.kovidgoyal.kitty", "com.github.wez.wezterm", "com.mitchellh.ghostty"].allSatisfy { bundle in
        SelectionReader.resolveNoFocusedElementFallback(
            focusedElementStatus: .attributeUnsupported,
            bundleIdentifier: bundle,
            windowInspection: safeWindowInspection,
            secureInputActive: false
        ) == .copyFallbackAllowed
    }
    check(
        "首次触发 Chromium/Electron 与 GPU 终端无焦点元素（benign 状态）→ 经窗口安全门返回 .copyFallbackAllowed",
        chromeAllowed == .copyFallbackAllowed
            && electronAllowed == .copyFallbackAllowed
            && gpuTerminalsAllowed
    )
    check(
        "无焦点元素回退安全门：模态窗口/AXSheet/窗口查询中止/Secure Event Input/Preview/非白名单全拒绝",
        SelectionReader.resolveNoFocusedElementFallback(focusedElementStatus: .noValue, bundleIdentifier: "com.google.Chrome", windowInspection: modalWindowInspection, secureInputActive: false) == .unavailable
            && SelectionReader.resolveNoFocusedElementFallback(focusedElementStatus: .noValue, bundleIdentifier: "com.google.Chrome", windowInspection: sheetWindowInspection, secureInputActive: false) == .unavailable
            && SelectionReader.resolveNoFocusedElementFallback(focusedElementStatus: .noValue, bundleIdentifier: "com.google.Chrome", windowInspection: abortWindowInspection, secureInputActive: false) == .unavailable
            && SelectionReader.resolveNoFocusedElementFallback(focusedElementStatus: .noValue, bundleIdentifier: "com.google.Chrome", windowInspection: safeWindowInspection, secureInputActive: true) == .unavailable
            && SelectionReader.resolveNoFocusedElementFallback(focusedElementStatus: .noValue, bundleIdentifier: "com.apple.Preview", windowInspection: safeWindowInspection, secureInputActive: false) == .unavailable
            && SelectionReader.resolveNoFocusedElementFallback(focusedElementStatus: .noValue, bundleIdentifier: "com.example.unknown", windowInspection: safeWindowInspection, secureInputActive: false) == .unavailable
            && SelectionReader.resolveNoFocusedElementFallback(focusedElementStatus: .cannotComplete, bundleIdentifier: "com.google.Chrome", windowInspection: safeWindowInspection, secureInputActive: false) == .unavailable
            && SelectionReader.resolveNoFocusedElementFallback(focusedElementStatus: .apiDisabled, bundleIdentifier: "com.google.Chrome", windowInspection: safeWindowInspection, secureInputActive: false) == .unavailable
    )
    let wechatFallbackAllowed = SelectionReader.resolveNoFocusedElementFallback(
        focusedElementStatus: .noValue,
        bundleIdentifier: "com.tencent.xinWeChat",
        windowInspection: wechatWindowInspection,
        secureInputActive: false
    )
    let wechatFallbackImageBlocked = SelectionReader.resolveNoFocusedElementFallback(
        focusedElementStatus: .noValue,
        bundleIdentifier: "com.tencent.xinWeChat",
        windowInspection: wechatImageViewerInspection,
        secureInputActive: false
    )
    check(
        "无焦点元素 WeChat 配对：聊天窗（窗口标题=微信）允许回退，图片查看器窗口（标题=图片查看）禁止回退",
        wechatFallbackAllowed == .copyFallbackAllowed
            && wechatFallbackImageBlocked == .unavailable
    )
}

do {
    let pbName = NSPasteboard.Name("com.onorca.a2orca.test.\(UUID().uuidString)")
    let pb = NSPasteboard(name: pbName)
    defer { pb.releaseGlobally() }

    let item1 = NSPasteboardItem()
    item1.setData(Data("原剪贴板文字".utf8), forType: .string)
    let customType = NSPasteboard.PasteboardType("com.onorca.a2orca.test.bin")
    let rawBytes = Data([0x01, 0x02, 0xFE, 0xFF])
    item1.setData(rawBytes, forType: customType)

    let item2 = NSPasteboardItem()
    item2.setData(Data("第二条".utf8), forType: .string)

    pb.clearContents()
    pb.writeObjects([item1, item2])

    let snap = PasteboardSnapshot(pb)
    pb.clearContents()
    let before = pb.changeCount
    // 模拟前台 App 响应 ⌘C：清剪贴板并写入选中文字（AppKit 中由 clearContents 推进 changeCount）
    pb.clearContents()
    pb.setString("模拟复制出来的选区", forType: .string)
    check("clearContents 后 changeCount 基线能准确感知写入", pb.changeCount != before)

    snap.restore(to: pb)
    let restoredItems = pb.pasteboardItems ?? []
    check("PasteboardSnapshot 还原条目数一致（2 条）", restoredItems.count == 2)
    check("PasteboardSnapshot 还原文本与二进制原样不变",
          restoredItems.first?.string(forType: .string) == "原剪贴板文字"
            && restoredItems.first?.data(forType: customType) == rawBytes
            && restoredItems.last?.string(forType: .string) == "第二条")
    check("PasteboardSnapshot 还原每条均带 TransientType 标记",
          restoredItems.allSatisfy { $0.types.contains(PasteboardSnapshot.transientType) })

    // 空剪贴板还原后仍为空
    pb.clearContents()
    let emptySnap = PasteboardSnapshot(pb)
    pb.setString("临时复制", forType: .string)
    emptySnap.restore(to: pb)
    check("空剪贴板还原后仍为空（不残留选区文字）", (pb.pasteboardItems ?? []).isEmpty)

    // 取消令牌：取消后绝不触碰剪贴板、绝不执行 postCopy
    pb.clearContents()
    pb.setString("用户原始剪贴板", forType: .string)
    let changeBeforeCancel = pb.changeCount
    let preCancelled = ReadCancellationToken()
    preCancelled.cancel()
    var postCopyCalled = 0
    let cancelRes = SelectionReader.copySelectionUsingPasteboard(
        pb,
        cancellation: preCancelled,
        waitModifiers: { true },
        postCopy: { postCopyCalled += 1 }
    )
    check(
        "已取消的读取绝不调用 clearContents/postCopy，剪贴板原样未动",
        cancelRes == nil && postCopyCalled == 0 && pb.changeCount == changeBeforeCancel && pb.string(forType: .string) == "用户原始剪贴板"
    )

    // 取消发生在等待修饰键之后、clearContents 之前：同样不碰剪贴板
    let midCancel = ReadCancellationToken()
    var postCopyCalled2 = 0
    let midRes = SelectionReader.copySelectionUsingPasteboard(
        pb,
        cancellation: midCancel,
        waitModifiers: {
            midCancel.cancel()
            return true
        },
        postCopy: { postCopyCalled2 += 1 }
    )
    check(
        "修饰键等待结束瞬间已取消：绝不调用 clearContents/postCopy",
        midRes == nil && postCopyCalled2 == 0 && pb.string(forType: .string) == "用户原始剪贴板"
    )

    // 分步写入剪贴板（先 clearContents 改变 changeCount，随后跨过紧凑探测窗口 100ms、在 180ms 后才落文本）：
    // 一旦看到 changeCount 变化，必须继续等到 totalTimeout（450ms），成功读出并完整还原原剪贴板。
    pb.clearContents()
    pb.setString("原剪贴板内容-分步测", forType: .string)
    let stagedResult = SelectionReader.copySelectionUsingPasteboard(
        pb,
        cancellation: ReadCancellationToken(),
        waitModifiers: { true },
        postCopy: {
            pb.clearContents()
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.16) {
                pb.setString("分步写入的选中文字", forType: .string)
            }
        },
        changeCountTimeout: 0.10,
        totalTimeout: 0.45
    )
    check("分步写剪贴板（changeCount 先变、160ms 后落文本）：跨过探测窗持续等到 totalTimeout 读出并完整还原",
          stagedResult == "分步写入的选中文字" && pb.string(forType: .string) == "原剪贴板内容-分步测",
          "got=\(String(describing: stagedResult)) pb=\(String(describing: pb.string(forType: .string)))")

    // 慢应用延迟 250ms 才改 changeCount 并写入选区（模拟 Electron / WebView / 微信）：
    // 使用默认 0.50s 探测窗口与 0.60s 总 deadline，必须成功读出选区且最终原剪贴板完整还原。
    pb.clearContents()
    pb.setString("慢应用原始剪贴板", forType: .string)
    let slowAppResult = SelectionReader.copySelectionUsingPasteboard(
        pb,
        cancellation: ReadCancellationToken(),
        waitModifiers: { true },
        postCopy: {
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.25) {
                pb.clearContents()
                pb.setString("慢应用 250ms 后的选区", forType: .string)
            }
        }
    )
    check("慢应用延迟 250ms 改 changeCount 并写选区：默认窗口（0.50s/0.60s）成功读出且原剪贴板完好",
          slowAppResult == "慢应用 250ms 后的选区" && pb.string(forType: .string) == "慢应用原始剪贴板",
          "got=\(String(describing: slowAppResult)) pb=\(String(describing: pb.string(forType: .string)))")

    // 无选区探测：验证自定义较短 changeCountTimeout 能提前退出并还原剪贴板
    pb.clearContents()
    pb.setString("紧凑探测原始剪贴板", forType: .string)
    let probeStart = Date()
    let probeNone = SelectionReader.copySelectionUsingPasteboard(
        pb,
        cancellation: ReadCancellationToken(),
        waitModifiers: { true },
        postCopy: { /* 模拟无选区，changeCount 不变 */ },
        changeCountTimeout: 0.12,
        totalTimeout: 0.50
    )
    let probeElapsed = Date().timeIntervalSince(probeStart)
    check("自定义探测窗口（无选区 changeCount 不变）：按 changeCountTimeout 退出并还原剪贴板",
          probeNone == nil && probeElapsed < 0.32 && pb.string(forType: .string) == "紧凑探测原始剪贴板",
          String(format: "elapsed=%.3fs pb=%@", probeElapsed, String(describing: pb.string(forType: .string))))

    // 并发取消隔离：旧读取在轮询中被取消，同时新读取启动——必须串行隔离，新读取拿到正确选区，最终原剪贴板完好。
    pb.clearContents()
    pb.setString("并发前的原始剪贴板", forType: .string)
    let oldToken = ReadCancellationToken()
    let newToken = ReadCancellationToken()
    let oldStarted = DispatchSemaphore(value: 0)
    let group = DispatchGroup()
    var oldResult: String? = "UNSET"
    var newResult: String?

    group.enter()
    DispatchQueue.global(qos: .userInitiated).async {
        oldResult = SelectionReader.copySelectionUsingPasteboard(
            pb,
            cancellation: oldToken,
            waitModifiers: { true },
            postCopy: {
                // 慢应用无响应，触发等待；通知主线程发起取消与新读取
                oldStarted.signal()
            },
            totalTimeout: 0.4
        )
        group.leave()
    }
    _ = oldStarted.wait(timeout: .now() + 1.0)
    oldToken.cancel()

    group.enter()
    DispatchQueue.global(qos: .userInitiated).async {
        newResult = SelectionReader.copySelectionUsingPasteboard(
            pb,
            cancellation: newToken,
            waitModifiers: { true },
            postCopy: {
                pb.clearContents()
                pb.setString("新热键选中文字", forType: .string)
            },
            totalTimeout: 0.4
        )
        group.leave()
    }
    _ = group.wait(timeout: .now() + 2.0)
    check(
        "超时取消并发剪贴板：旧读取返回 nil，新读取拿到正确文字，最终原剪贴板未污染",
        oldResult == nil && newResult == "新热键选中文字" && pb.string(forType: .string) == "并发前的原始剪贴板",
        "old=\(String(describing: oldResult)) new=\(String(describing: newResult)) pb=\(String(describing: pb.string(forType: .string)))"
    )
}

print("")

// =========================================================================
// [4] ScreenGeometry 多屏 / 刘海屏面板位置裁剪与热键错误文案
// =========================================================================
print("[4] 多屏 / 刘海屏面板位置与热键错误诊断")

do {
    // 1728×1117 刘海屏：visibleFrame 顶部为 1079（低于 1117，避开刘海/菜单栏）
    let notchVisible = CGRect(x: 0, y: 0, width: 1728, height: 1079)
    let panelSize = CGSize(width: 480, height: 320)

    let nearTopRight = ScreenGeometry.panelOrigin(
        near: CGPoint(x: 1700, y: 1100),
        panelSize: panelSize,
        visibleFrame: notchVisible
    )
    check(
        "刘海屏右上角触发：面板完全落在 visibleFrame 内（不压刘海不越右界）",
        nearTopRight.x >= notchVisible.minX + 8
            && nearTopRight.x + panelSize.width <= notchVisible.maxX - 8
            && nearTopRight.y >= notchVisible.minY + 8
            && nearTopRight.y + panelSize.height <= notchVisible.maxY - 8,
        "origin=\(nearTopRight)"
    )

    // 左侧副屏（负 X 坐标）
    let leftVisible = CGRect(x: -1920, y: 0, width: 1920, height: 1055)
    let leftOrigin = ScreenGeometry.panelOrigin(
        near: CGPoint(x: -1910, y: 20),
        panelSize: panelSize,
        visibleFrame: leftVisible
    )
    check(
        "左侧副屏左下角触发：面板完全落在副屏 visibleFrame 内",
        leftOrigin.x >= leftVisible.minX + 8
            && leftOrigin.x + panelSize.width <= leftVisible.maxX - 8
            && leftOrigin.y >= leftVisible.minY + 8
            && leftOrigin.y + panelSize.height <= leftVisible.maxY - 8,
        "origin=\(leftOrigin)"
    )

    // 极小屏幕（比面板小）不倒置
    let tinyVisible = CGRect(x: 100, y: 100, width: 300, height: 200)
    let tinyOrigin = ScreenGeometry.panelOrigin(
        near: CGPoint(x: 200, y: 150),
        panelSize: panelSize,
        visibleFrame: tinyVisible
    )
    check(
        "极小屏：origin.x 不小于 visible.minX 且顶部不超出 visible.maxY",
        tinyOrigin.x == tinyVisible.minX && tinyOrigin.y + panelSize.height == tinyVisible.maxY,
        "origin=\(tinyOrigin)"
    )

    // 副屏右/上边界点归属判定
    let frames = [CGRect(x: 0, y: 0, width: 1440, height: 900), CGRect(x: -1920, y: 0, width: 1920, height: 1080)]
    check(
        "副屏顶边边界点 (-100, 1080) 归属副屏（不误回主屏）",
        ScreenGeometry.screenIndexContaining(point: CGPoint(x: -100, y: 1080), screenFrames: frames) == 1
    )
    check(
        "主屏右边边界点 (1440, 450) 归属主屏",
        ScreenGeometry.screenIndexContaining(point: CGPoint(x: 1440, y: 450), screenFrames: frames) == 0
    )

    // 3.2.1：动态 refit 按面板矩形取所在屏、底部贴边时保持底边向上展开
    check(
        "按面板矩形找屏：左屏面板归属副屏，屏外矩形返回 nil（不误选主屏）",
        ScreenGeometry.screenIndexContaining(rect: CGRect(x: -300, y: 100, width: 400, height: 300), screenFrames: frames) == 1
            && ScreenGeometry.screenIndexContaining(rect: CGRect(x: 1500, y: 100, width: 200, height: 200), screenFrames: frames) == nil
    )
    let bottomFrame = CGRect(x: 100, y: notchVisible.minY + 8, width: 460, height: 320)
    let bottomRefit = ScreenGeometry.panelRefitOrigin(
        currentFrame: bottomFrame,
        newSize: CGSize(width: 460, height: 390),
        visibleFrame: notchVisible
    )
    check(
        "动态展开：靠底部时保持底边（向上长）且不越出 visibleFrame 8pt 安全区",
        abs(bottomRefit.y - (notchVisible.minY + 8)) < 0.5
            && bottomRefit.y + 390 <= notchVisible.maxY - 8 + 0.5,
        "origin=\(bottomRefit)"
    )
    let topFrame = CGRect(x: 100, y: 400, width: 460, height: 320)
    let topRefit = ScreenGeometry.panelRefitOrigin(
        currentFrame: topFrame,
        newSize: CGSize(width: 460, height: 390),
        visibleFrame: notchVisible
    )
    check(
        "动态展开：顶部有空间时保持顶边（向下长）",
        abs(topRefit.y - (topFrame.maxY - 390)) < 0.5,
        "origin=\(topRefit)"
    )
}

do {
    let conflict = HotKeyRegistrationResult.conflict(OSStatus(eventHotKeyExistsErr))
    check("热键冲突错误文案明确指出被占用与 status",
          !conflict.isRegistered && conflict.reasonText(display: "⌥⌘O").contains("占用"))
    let handlerFail = HotKeyRegistrationResult.handlerInstallFailed(-50)
    check("热键事件处理器失败文案明确指出处理器与 status",
          !handlerFail.isRegistered && handlerFail.reasonText(display: "⌥⌘O").contains("-50"))
}

print("")

// =========================================================================
// [5] A2Orca 2.2.0：HistoryStore / BotCatalog 配置写回 / LaunchAgentManager
//     / Settings+ComposePanel / blocked hard reset / DashboardWindowController 离屏测试
// =========================================================================
print("[5] 控制台主窗口 / 历史台账 / 原子写配置 / 开机自启 / 设置联动 / blocked 重置")

let fm = FileManager.default
let v22TmpDir = fm.temporaryDirectory.appendingPathComponent("a2orca-v22-test-\(UUID().uuidString)")
try? fm.createDirectory(at: v22TmpDir, withIntermediateDirectories: true)

func cleanupV22Tmp() {
    try? fm.removeItem(at: v22TmpDir)
}

// 5.1 HistoryStore：空目录、混合状态倒序、坏 JSON 容错、摘要/来源提取、统计数
do {
    let missingDir = v22TmpDir.appendingPathComponent("no-such-outbox")
    let missingStore = HistoryStore(directory: missingDir)
    let missingResult = missingStore.load()
    check("HistoryStore 不存在的目录返回空数组且不崩溃", missingResult.entries.isEmpty && missingResult.stats.total == 0)

    let emptyDir = v22TmpDir.appendingPathComponent("empty-outbox")
    try? fm.createDirectory(at: emptyDir, withIntermediateDirectories: true)
    let emptyResult = HistoryStore(directory: emptyDir).load()
    check("HistoryStore 空目录返回空数组", emptyResult.entries.isEmpty && emptyResult.stats.total == 0)

    let missingBotFile = v22TmpDir.appendingPathComponent("missing-bot-entry.json")
    try? #"{"id":"no-bot","status":"sent","createdAt":"2026-12-14T08:00:00.000Z","updatedAt":"2026-12-14T08:00:01.000Z","attempts":1,"subject":"缺 bot 字段","body":"来源：Safari\n\n指令：测试","chatMode":"new"}"#.write(to: missingBotFile, atomically: true, encoding: .utf8)
    check(
        "HistoryStore 缺 bot 字段时不硬编码「主」",
        HistoryStore.parseFile(at: missingBotFile).map { $0.bot != "主" && !$0.bot.isEmpty } == true,
        HistoryStore.parseFile(at: missingBotFile)?.bot ?? "nil"
    )

    let outboxDir = v22TmpDir.appendingPathComponent("mixed-outbox")
    try? fm.createDirectory(at: outboxDir, withIntermediateDirectories: true)

    let entry1JSON = """
    {
      "id": "20261214T080000000Z-aaa111",
      "status": "sent",
      "createdAt": "2026-12-14T08:00:00.000Z",
      "updatedAt": "2026-12-14T08:00:02.000Z",
      "attempts": 1,
      "bot": "主",
      "subject": "总结这篇财报",
      "body": "来源：Safari\\n\\n选中内容：\\n> Q3 营收同比增长 35%\\n\\n指令：总结这篇财报",
      "chatMode": "new",
      "chatId": "chat-new-001",
      "messageId": "msg-001"
    }
    """
    let entry2JSON = """
    {
      "id": "20261214T090000000Z-bbb222",
      "status": "failed",
      "createdAt": "2026-12-14T09:00:00.000Z",
      "updatedAt": "2026-12-14T09:00:05.000Z",
      "attempts": 2,
      "bot": "开发",
      "subject": "[入口] 修复崩溃日志",
      "body": "来源：Terminal\\n\\n选中内容：\\n> EXC_BAD_ACCESS\\n\\n指令：定位根因",
      "chatMode": "entry",
      "chatId": "chat-entry-dev",
      "lastError": "orca runtime unreachable"
    }
    """
    let entry3JSON = """
    {
      "id": "20261214T083000000Z-ccc333",
      "status": "pending",
      "createdAt": "2026-12-14T08:30:00.000Z",
      "updatedAt": "2026-12-14T08:30:00.000Z",
      "attempts": 0,
      "bot": "主",
      "subject": "",
      "body": "来源：Notes\\n\\n指令：整理会议待办",
      "chatMode": "new"
    }
    """
    try? entry1JSON.write(to: outboxDir.appendingPathComponent("20261214T080000000Z-aaa111.json"), atomically: true, encoding: .utf8)
    try? entry2JSON.write(to: outboxDir.appendingPathComponent("20261214T090000000Z-bbb222.json"), atomically: true, encoding: .utf8)
    try? entry3JSON.write(to: outboxDir.appendingPathComponent("20261214T083000000Z-ccc333.json"), atomically: true, encoding: .utf8)
    try? "{ broken json !!!".write(to: outboxDir.appendingPathComponent("broken.json"), atomically: true, encoding: .utf8)
    try? "not json".write(to: outboxDir.appendingPathComponent("readme.txt"), atomically: true, encoding: .utf8)

    let store = HistoryStore(directory: outboxDir)
    let loaded = store.load(limit: 100)
    check("HistoryStore 跳过坏 JSON 与非 JSON 文件，准确加载 3 条记录", loaded.entries.count == 3, "count=\(loaded.entries.count)")
    check(
        "HistoryStore 按 createdAt 倒序排列",
        loaded.entries.map(\.id) == [
            "20261214T090000000Z-bbb222",
            "20261214T083000000Z-ccc333",
            "20261214T080000000Z-aaa111",
        ],
        "ids=\(loaded.entries.map(\.id))"
    )
    check(
        "HistoryStore 统计数正确（total=3, sent=1, failed=1, pending=1）",
        loaded.stats.total == 3 && loaded.stats.sent == 1 && loaded.stats.failed == 1 && loaded.stats.pending == 1
    )
    if loaded.entries.count == 3 {
        let first = loaded.entries[0]
        let second = loaded.entries[1]
        let third = loaded.entries[2]
        check("HistoryStore 解析 failed 的 lastError / chatMode / source",
              first.status == .failed && first.error == "orca runtime unreachable" && first.chatMode == "entry" && first.source == "Terminal")
        check("HistoryStore 空 subject 回退到 body 指令摘要与来源",
              second.status == .pending && second.source == "Notes" && second.summary.contains("整理会议待办"),
              "summary=\(second.summary)")
        check("HistoryStore 解析 sent 的 messageId / chatId / chatMode=new / source",
              third.status == .sent && third.messageId == "msg-001" && third.chatId == "chat-new-001" && third.chatMode == "new" && third.source == "Safari")
    }
    let limited = store.load(limit: 2)
    check("HistoryStore 支持 limit 截断取最新 N 条", limited.entries.count == 2 && limited.entries[0].id == "20261214T090000000Z-bbb222")

    // 文件名先截断：造 15 个合法文件，loadRecent(limit: 4) 只解析最新 4 个，不扫描老文件
    let manyDir = v22TmpDir.appendingPathComponent("many-outbox")
    try? fm.createDirectory(at: manyDir, withIntermediateDirectories: true)
    for i in 1...15 {
        let sec = String(format: "%02d", i)
        let id = "20261214T1000\(sec)000Z-f\(sec)"
        let json = """
        {"id":"\(id)","status":"sent","createdAt":"2026-12-14T10:00:\(sec).000Z","updatedAt":"2026-12-14T10:00:\(sec).000Z","attempts":1,"bot":"主","subject":"条目 \(i)","body":"来源：Safari\\n\\n指令：测试 \(i)","chatMode":"new"}
        """
        try? json.write(to: manyDir.appendingPathComponent("\(id).json"), atomically: true, encoding: .utf8)
    }
    let recent4 = HistoryStore(directory: manyDir).loadRecent(limit: 4)
    check(
        "HistoryStore.loadRecent 按文件名先截断：15 个文件取前 4 条仅检查 4 个文件",
        recent4.entries.count == 4
            && recent4.inspectedFiles == 4
            && recent4.entries.first?.subject == "条目 15",
        "count=\(recent4.entries.count) inspected=\(recent4.inspectedFiles) first=\(recent4.entries.first?.subject ?? "nil")"
    )
}

// 5.2 BotCatalog 原子写回 config.json（保留已有 entryChats / 坏 JSON 绝不覆盖 / 与 bridge 共用锁文件协议）
do {
    let cfgURL = v22TmpDir.appendingPathComponent("config/config.json")
    let initialObj: [String: Any] = [
        "targetBot": "主",
        "entryChats": ["主": "chat-main-fixed", "开发": "chat-dev-fixed"],
        "defaultInstruction": "请简洁回答。",
        "customPreserve": "keep-me",
    ]
    try? fm.createDirectory(at: cfgURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    if let data = try? JSONSerialization.data(withJSONObject: initialObj, options: [.prettyPrinted]) {
        try? data.write(to: cfgURL)
    }

    var saveOK = false
    do {
        try BotCatalog.saveConfiguredTargetBot("开发", configURL: cfgURL)
        saveOK = true
    } catch {
        saveOK = false
    }
    check("BotCatalog.saveConfiguredTargetBot 原子写回成功", saveOK)
    check("BotCatalog.configuredTargetBot 读出新 targetBot=开发", BotCatalog.configuredTargetBot(configURL: cfgURL) == "开发")
    check("BotCatalog.saveConfiguredTargetBot 写完后锁目录已释放",
          !fm.fileExists(atPath: cfgURL.path + ".lock"))

    if let data = try? Data(contentsOf: cfgURL),
       let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
        let entryChats = parsed["entryChats"] as? [String: String]
        check(
            "BotCatalog.saveConfiguredTargetBot 保留 entryChats / defaultInstruction / 自定义字段",
            parsed["targetBot"] as? String == "开发"
                && entryChats?["主"] == "chat-main-fixed"
                && entryChats?["开发"] == "chat-dev-fixed"
                && parsed["defaultInstruction"] as? String == "请简洁回答。"
                && parsed["customPreserve"] as? String == "keep-me"
        )
    } else {
        check("BotCatalog.saveConfiguredTargetBot 写回后 JSON 可解析", false)
    }
    let leftoverTmps = (try? fm.contentsOfDirectory(atPath: cfgURL.deletingLastPathComponent().path))?.filter { $0.hasSuffix(".tmp") } ?? []
    check("BotCatalog.saveConfiguredTargetBot 不残留 .tmp 临时文件", leftoverTmps.isEmpty, "tmps=\(leftoverTmps)")

    // 坏 JSON 保护：存在但损坏的 config.json 绝不覆盖丢 entryChats，必须抛错且原字节一字不变
    let brokenCfgURL = v22TmpDir.appendingPathComponent("broken-cfg/config.json")
    try? fm.createDirectory(at: brokenCfgURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    let brokenBytes = Data("{\"targetBot\":\"主\",\"entryChats\":{\"主\":\"keep-this\"},\"broken\":".utf8)
    try? brokenBytes.write(to: brokenCfgURL)
    var threwOnBroken = false
    do {
        try BotCatalog.saveConfiguredTargetBot("开发", configURL: brokenCfgURL)
    } catch {
        threwOnBroken = true
    }
    let afterBrokenBytes = try? Data(contentsOf: brokenCfgURL)
    check(
        "BotCatalog.saveConfiguredTargetBot 遇到损坏 JSON 直接抛错且原文件字节一字未动",
        threwOnBroken && afterBrokenBytes == brokenBytes,
        "threw=\(threwOnBroken) unchanged=\(afterBrokenBytes == brokenBytes)"
    )

    // 顶层非字典 JSON（如数组 []）同样拒绝覆盖
    let arrayCfgURL = v22TmpDir.appendingPathComponent("array-cfg/config.json")
    try? fm.createDirectory(at: arrayCfgURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    let arrayBytes = Data("[1,2,3]".utf8)
    try? arrayBytes.write(to: arrayCfgURL)
    var threwOnArray = false
    do {
        try BotCatalog.saveConfiguredTargetBot("开发", configURL: arrayCfgURL)
    } catch {
        threwOnArray = true
    }
    check(
        "BotCatalog.saveConfiguredTargetBot 遇到非字典顶层 JSON 拒绝覆盖且保留原文件",
        threwOnArray && (try? Data(contentsOf: arrayCfgURL)) == arrayBytes
    )

    // Bridge.targetArguments 参数拼装
    check("Bridge.targetArguments 拼装 target <bot>", Bridge.targetArguments(bot: "开发") == ["target", "开发"])

    // 不存在时自动创建
    let freshCfgURL = v22TmpDir.appendingPathComponent("fresh-cfg/config.json")
    let freshOK = (try? BotCatalog.saveConfiguredTargetBot("主", configURL: freshCfgURL)) != nil
    check("BotCatalog.saveConfiguredTargetBot 在目录/文件不存在时可新建 config.json",
          freshOK && BotCatalog.configuredTargetBot(configURL: freshCfgURL) == "主")
}

// 5.3 LaunchAgentManager（临时目录写入 / 读取 / 卸载 plist，绝不触碰真实 ~/Library/LaunchAgents）
do {
    let agentsDir = v22TmpDir.appendingPathComponent("LaunchAgents")
    let manager = LaunchAgentManager(agentsDirectory: agentsDir)
    check("LaunchAgentManager 初始未启用", !manager.isEnabled)

    let enableOK = (try? manager.setEnabled(true)) != nil
    check("LaunchAgentManager setEnabled(true) 成功且 isEnabled == true", enableOK && manager.isEnabled)
    if let data = try? Data(contentsOf: manager.plistURL),
       let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] {
        let args = plist["ProgramArguments"] as? [String]
        check(
            "LaunchAgent plist 包含 Label / --background / RunAtLoad=true / KeepAlive=false",
            plist["Label"] as? String == "com.onorca.entry"
                && args == ["/Applications/A2Orca.app/Contents/MacOS/A2Orca", "--background"]
                && (plist["RunAtLoad"] as? Bool) == true
                && (plist["KeepAlive"] as? Bool) == false,
            "plist=\(plist)"
        )
    } else {
        check("LaunchAgent plist 文件合法可读", false)
    }

    let disableOK = (try? manager.setEnabled(false)) != nil
    check("LaunchAgentManager setEnabled(false) 删除 plist 且 isEnabled == false",
          disableOK && !manager.isEnabled && !fm.fileExists(atPath: manager.plistURL.path))
}

// 5.4 Settings + ComposePanel：3.0.0 showInDock 默认 false（且保留已设偏好）；defaultNewChat 切换反转 Enter / ⌘Enter 映射与提示文案
do {
    testDefaults.removeObject(forKey: "showInDock")
    testDefaults.removeObject(forKey: "defaultNewChat")
    check("Settings.showInDock 3.0.0 默认 false", Settings.showInDock == false)
    Settings.showInDock = true
    check("Settings.showInDock 已设偏好 true 持久化保留", Settings.showInDock == true)
    testDefaults.removeObject(forKey: "showInDock")
    check("Settings.defaultNewChat 默认 true", Settings.defaultNewChat == true)

    Settings.defaultNewChat = false
    check("Settings.defaultNewChat 切为 false 后持久化可读", Settings.defaultNewChat == false)

    var enterReq: SendRequest?
    let (cEnter, _) = makeController(text: "复用默认测试") { req, completion in
        enterReq = req
        completion(SendOutcome(code: 0, stderr: "", stdout: "", timedOut: false))
    }
    check(
        "defaultNewChat=false 时面板快捷键提示反转为 Enter 入口（固定入口）· ⌘Enter 新建（自动路由）且整行可容纳",
        cEnter.testShortcutHintText.contains("Enter 入口（固定入口）")
            && cEnter.testShortcutHintText.contains("⌘Enter 新建（自动路由）")
            && cEnter.testShortcutHintFits,
        "text=\(cEnter.testShortcutHintText) labelW=\(cEnter.testShortcutHintLabelWidth) requiredW=\(cEnter.testShortcutHintRequiredWidth)"
    )
    _ = cEnter.textView(cEnter.testInstructionTextView, doCommandBy: #selector(NSResponder.insertNewline(_:)))
    check("defaultNewChat=false 时按 Enter 发送 newChat == false", enterReq?.newChat == false)

    var cmdEnterReq: SendRequest?
    let (cCmd, _) = makeController(text: "Cmd+Enter 反转测试") { req, completion in
        cmdEnterReq = req
        completion(SendOutcome(code: 0, stderr: "", stdout: "", timedOut: false))
    }
    let cmdEnterEv = makeKeyEvent(
        windowNumber: cCmd.testPanel.windowNumber,
        characters: "\r",
        keyCode: UInt16(kVK_Return),
        modifiers: [.command]
    )
    let cmdHandled = cCmd.testPanel.performKeyEquivalent(with: cmdEnterEv)
    check("defaultNewChat=false 时按 ⌘Enter 发送 newChat == true", cmdHandled && cmdEnterReq?.newChat == true)

    var btnReq: SendRequest?
    let (cBtn, _) = makeController(text: "按钮反转测试") { req, completion in
        btnReq = req
        completion(SendOutcome(code: 0, stderr: "", stdout: "", timedOut: false))
    }
    cBtn.testSendButton.performClick(nil)
    check("defaultNewChat=false 时点击主发送按钮 newChat == false", btnReq?.newChat == false)

    // 还原默认值
    Settings.defaultNewChat = true
}

// 5.5 DoubleTapOptionDetector.resetForBlocked(optionStillDown:) 场景
do {
    // 场景 A：按住 Option 进入 blocked → 松开事件被吞（resetForBlocked(optionStillDown: false)）→ 解除 blocked 后正常双击两下即触发
    var dA = DoubleTapOptionDetector()
    _ = dA.handleFlagsChanged(keyCode: 58, modifierFlags: [.option], timestamp: 100.00)
    dA.resetForBlocked(optionStillDown: false)
    let a1 = dA.handleFlagsChanged(keyCode: 58, modifierFlags: [.option], timestamp: 101.00)
    let a2 = dA.handleFlagsChanged(keyCode: 58, modifierFlags: [], timestamp: 101.08)
    let a3 = dA.handleFlagsChanged(keyCode: 58, modifierFlags: [.option], timestamp: 101.18)
    let a4 = dA.handleFlagsChanged(keyCode: 58, modifierFlags: [], timestamp: 101.26)
    check("resetForBlocked(optionStillDown: false)：解除阻塞后正常双击两下即触发（不需三下）",
          !a1 && !a2 && !a3 && a4)

    // 场景 B：按住 Option 进入 blocked 且仍按着（optionStillDown: true）→ 解除后先松开不会误触发，随后正常双击两下触发
    var dB = DoubleTapOptionDetector()
    _ = dB.handleFlagsChanged(keyCode: 58, modifierFlags: [.option], timestamp: 200.00)
    dB.resetForBlocked(optionStillDown: true)
    let bRel = dB.handleFlagsChanged(keyCode: 58, modifierFlags: [], timestamp: 200.10)
    let b1 = dB.handleFlagsChanged(keyCode: 58, modifierFlags: [.option], timestamp: 200.20)
    let b2 = dB.handleFlagsChanged(keyCode: 58, modifierFlags: [], timestamp: 200.28)
    let b3 = dB.handleFlagsChanged(keyCode: 58, modifierFlags: [.option], timestamp: 200.38)
    let b4 = dB.handleFlagsChanged(keyCode: 58, modifierFlags: [], timestamp: 200.46)
    check("resetForBlocked(optionStillDown: true)：残余松开不误触，随后双击两下正常触发",
          !bRel && !b1 && !b2 && !b3 && b4)
}

// 5.6 DashboardWindowController 离屏构造与全交互验证（零 orderFront、零 activate）
do {
    let dashDir = v22TmpDir.appendingPathComponent("dashboard")
    let dashOutbox = dashDir.appendingPathComponent("outbox")
    let dashAgents = dashDir.appendingPathComponent("LaunchAgents")
    let dashCfg = dashDir.appendingPathComponent("config.json")
    try? fm.createDirectory(at: dashOutbox, withIntermediateDirectories: true)

    let initCfg = #"{"targetBot":"主","entryChats":{"主":"chat-1"},"defaultInstruction":"默认提示"}"#
    try? initCfg.write(to: dashCfg, atomically: true, encoding: .utf8)

    let sentRec = """
    {"id":"20261214T100000000Z-s1","status":"sent","createdAt":"2026-12-14T10:00:00.000Z","updatedAt":"2026-12-14T10:00:01.000Z","attempts":1,"bot":"主","subject":"已送达任务","body":"来源：Safari\\n\\n指令：分析一下","chatMode":"new","chatId":"chat-s1","messageId":"msg-s1"}
    """
    let failedRec = """
    {"id":"20261214T100500000Z-f1","status":"failed","createdAt":"2026-12-14T10:05:00.000Z","updatedAt":"2026-12-14T10:05:03.000Z","attempts":2,"bot":"开发","subject":"失败任务","body":"来源：Cursor\\n\\n指令：查日志","chatMode":"entry","chatId":"chat-e1","error":"timeout"}
    """
    try? sentRec.write(to: dashOutbox.appendingPathComponent("20261214T100000000Z-s1.json"), atomically: true, encoding: .utf8)
    try? failedRec.write(to: dashOutbox.appendingPathComponent("20261214T100500000Z-f1.json"), atomically: true, encoding: .utf8)

    var dockCallbacks: [Bool] = []
    var retriedIds: [String?] = []
    var savedTargetBots: [String] = []
    var failNextTargetSave = false
    var nextRetryOutcome = SendOutcome(code: 0, stderr: "", stdout: "ok", timedOut: false)
    let fakeBots = [
        BotInfo(name: "主", directory: dashDir.appendingPathComponent("b1")),
        BotInfo(name: "开发", directory: dashDir.appendingPathComponent("b2")),
    ]
    let dashboard = DashboardWindowController(
        historyStore: HistoryStore(directory: dashOutbox),
        launchAgentManager: LaunchAgentManager(agentsDirectory: dashAgents),
        configURL: dashCfg,
        botsProvider: { fakeBots },
        accessibilityProvider: { true },
        screenCaptureProvider: { true },
        saveTargetBotHandler: { bot, completion in
            if failNextTargetSave {
                completion(.failure(NSError(domain: "test", code: 2, userInfo: [NSLocalizedDescriptionKey: "模拟 bridge 失败"])))
                return
            }
            do {
                try BotCatalog.saveConfiguredTargetBot(bot, configURL: dashCfg)
                savedTargetBots.append(bot)
                completion(.success(()))
            } catch {
                completion(.failure(error))
            }
        },
        retryHandler: { entryId, completion in
            retriedIds.append(entryId)
            completion(nextRetryOutcome)
        },
        sweepHandler: { completion in
            completion(SendOutcome(code: 0, stderr: "", stdout: "", timedOut: false))
        },
        historyLoadQueue: nil
    )
    dashboard.onDockVisibilityChanged = { visible in dockCallbacks.append(visible) }
    dashboard.prepareOffscreenForTesting()

    check("Dashboard 离屏构造未上屏（window.isVisible == false）", dashboard.window?.isVisible == false)
    check("Dashboard 窗口支持缩放且最小尺寸为 600×460",
          dashboard.window?.styleMask.contains(.resizable) == true
            && dashboard.window?.minSize == NSSize(width: 600, height: 460))
    check("Dashboard 顶部状态条在辅助功能已授时显示运行中与双击 ⌥ 激活",
          dashboard.testStatusBannerText.contains("运行中") && dashboard.testStatusBannerText.contains("双击 ⌥"))
    check(
        "Dashboard 默认 Enter 投递分段标签不含写死的（默认）",
        dashboard.testEnterModeLabels == ["新建独立会话", "复用固定入口会话"],
        "labels=\(dashboard.testEnterModeLabels)"
    )

    // 切到历史记录标签页并校验列表与详情
    dashboard.selectTab(1)
    check("Dashboard 切换到历史记录标签页（index == 1）", dashboard.selectedTabIndex == 1)
    check("Dashboard 加载 2 条模拟历史记录", dashboard.testHistoryRowCount == 2)
    check("Dashboard 统计栏显示总计 2 / 已送达 1 / 失败 1",
          dashboard.testHistoryStatsText.contains("2") && dashboard.testHistoryStatsText.contains("1"))
    check("Dashboard 首行（最新失败记录）详情包含错误原因与正文",
          dashboard.testHistoryDetailText.contains("timeout") && dashboard.testHistoryDetailText.contains("查日志"))

    // 触发单条重发与全部重发（成功路径）
    dashboard.testRetrySelectedButton.performClick(nil)
    dashboard.testRetryAllButton.performClick(nil)
    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
    check("Dashboard 单条重发传中对应 id，全部重发传 nil",
          retriedIds.count == 2 && retriedIds[0] == "20261214T100500000Z-f1" && retriedIds[1] == nil,
          "retried=\(retriedIds)")

    // 重发失败可见反馈（绝不静默吞错）
    nextRetryOutcome = SendOutcome(code: 2, stderr: "orca 未运行", stdout: "", timedOut: false)
    dashboard.testRetryAllButton.performClick(nil)
    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
    check("Dashboard 重发失败时在历史页给出可见错误反馈（不静默吞错）",
          dashboard.testHistoryFeedbackText.contains("失败") && dashboard.testHistoryFeedbackText.contains("orca 未运行"),
          "feedback=\(dashboard.testHistoryFeedbackText)")

    // 切回状态与设置标签页，测试全部设置控件联动
    dashboard.selectTab(0)
    check("Dashboard 切回状态与设置标签页（index == 0）", dashboard.selectedTabIndex == 0)

    dashboard.testSelectBot(named: "开发")
    check("Dashboard 切换默认 Bot 走写回回调并同步 config.json",
          savedTargetBots == ["开发"] && BotCatalog.configuredTargetBot(configURL: dashCfg) == "开发")

    // 写回失败时回滚下拉选中并给出红字错误提示
    failNextTargetSave = true
    dashboard.testSelectBot(named: "主")
    check("Dashboard 切换默认 Bot 失败时回滚下拉到原选中「开发」并提示错误",
          dashboard.testSelectedBotTitle == "开发" && dashboard.testSettingsFeedbackText.contains("失败"),
          "selected=\(dashboard.testSelectedBotTitle) feedback=\(dashboard.testSettingsFeedbackText)")
    failNextTargetSave = false

    dashboard.testSetDefaultNewChat(false)
    check("Dashboard 切换默认 Enter 模式写入 Settings.defaultNewChat == false", Settings.defaultNewChat == false)
    dashboard.testSetDefaultNewChat(true)
    check("Dashboard 切回默认 Enter 模式写入 Settings.defaultNewChat == true", Settings.defaultNewChat == true)

    dashboard.testSetShowInDock(false)
    check("Dashboard 关闭 Dock 图标写入 Settings.showInDock == false 并触发回调",
          Settings.showInDock == false && dockCallbacks.last == false)
    dashboard.testSetShowInDock(true)
    check("Dashboard 开启 Dock 图标写入 Settings.showInDock == true 并触发回调",
          Settings.showInDock == true && dockCallbacks.last == true)

    dashboard.testSetLaunchAtLogin(true)
    check("Dashboard 开启开机自启写入临时 LaunchAgent plist",
          LaunchAgentManager(agentsDirectory: dashAgents).isEnabled)
    dashboard.testSetLaunchAtLogin(false)
    check("Dashboard 关闭开机自启清理临时 LaunchAgent plist",
          !LaunchAgentManager(agentsDirectory: dashAgents).isEnabled)

    // 异步后台队列刷新历史验证（生产默认走后台队列 + generation 防过期覆盖）
    let asyncDashboard = DashboardWindowController(
        historyStore: HistoryStore(directory: dashOutbox),
        launchAgentManager: LaunchAgentManager(agentsDirectory: dashAgents),
        configURL: dashCfg,
        botsProvider: { fakeBots },
        accessibilityProvider: { true },
        screenCaptureProvider: { true },
        sweepHandler: { completion in
            completion(SendOutcome(code: 0, stderr: "", stdout: "", timedOut: false))
        }
    )
    asyncDashboard.prepareOffscreenForTesting()
    let asyncDeadline = Date().addingTimeInterval(1.0)
    while asyncDashboard.testHistoryRowCount == 0 && Date() < asyncDeadline {
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
    }
    check("Dashboard 默认后台队列异步加载历史成功回主线程更新列表（2 条）",
          asyncDashboard.testHistoryRowCount == 2 && asyncDashboard.window?.isVisible == false)

    check("Dashboard 全程离屏未上屏（window.isVisible == false）", dashboard.window?.isVisible == false)
}

// 5.8 陈旧 pending：Dashboard 打开/刷新历史异步 sweep 后重载，且 stale pending 本身可重试

do {
    func isoAgo(_ seconds: TimeInterval) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: Date().addingTimeInterval(-seconds))
    }

    let staleDir = v22TmpDir.appendingPathComponent("dash-stale-sweep")
    let staleOutbox = staleDir.appendingPathComponent("outbox")
    try? fm.createDirectory(at: staleOutbox, withIntermediateDirectories: true)
    let staleId = "20261214T070000000Z-stale1"
    let staleJSON = """
    {"id":"\(staleId)","status":"pending","createdAt":"\(isoAgo(330))","updatedAt":"\(isoAgo(300))","attempts":0,"bot":"主","subject":"陈旧待发任务","body":"来源：Safari\\n\\n指令：陈旧内容","chatMode":"entry"}
    """
    let staleFile = staleOutbox.appendingPathComponent("\(staleId).json")
    try? staleJSON.write(to: staleFile, atomically: true, encoding: .utf8)

    var sweepCalls = 0
    var pendingSweepCompletion: ((SendOutcome) -> Void)?
    var staleRetriedIds: [String?] = []
    let staleDash = DashboardWindowController(
        historyStore: HistoryStore(directory: staleOutbox),
        launchAgentManager: LaunchAgentManager(agentsDirectory: staleDir.appendingPathComponent("LaunchAgents")),
        configURL: staleDir.appendingPathComponent("config.json"),
        botsProvider: { [BotInfo(name: "主", directory: staleDir)] },
        accessibilityProvider: { true },
        screenCaptureProvider: { true },
        retryHandler: { entryId, completion in
            staleRetriedIds.append(entryId)
            completion(SendOutcome(code: 0, stderr: "", stdout: "", timedOut: false))
        },
        sweepHandler: { completion in
            sweepCalls += 1
            pendingSweepCompletion = completion
        },
        historyLoadQueue: nil
    )
    staleDash.prepareOffscreenForTesting()
    check("Dashboard 打开/刷新历史触发一次异步 sweep，且不阻塞当前历史加载",
          sweepCalls == 1 && staleDash.testHistoryRowCount == 1,
          "sweepCalls=\(sweepCalls) rows=\(staleDash.testHistoryRowCount)")
    check("陈旧 pending（>3 分钟）在 App 历史页即可重试（重发全部与单条按钮启用）",
          staleDash.testRetryAllButton.isEnabled
            && !staleDash.testRetrySelectedButton.isHidden
            && staleDash.testRetrySelectedButton.isEnabled)
    staleDash.testRetrySelectedButton.performClick(nil)
    check("陈旧 pending 单条重试传对应 entry id",
          staleRetriedIds == [staleId],
          "retried=\(staleRetriedIds)")

    let staleEntryBeforeSweep = HistoryStore(directory: staleOutbox).load().entries.first
    let failedJSON = staleJSON.replacingOccurrences(of: "\"status\":\"pending\"", with: "\"status\":\"failed\"")
    try? failedJSON.write(to: staleFile, atomically: true, encoding: .utf8)
    pendingSweepCompletion?(SendOutcome(code: 0, stderr: "", stdout: "", timedOut: false))
    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
    check("sweep 完成后 Dashboard 回主线程重载 outbox 并显示 failed 可重发",
          sweepCalls == 1
            && staleDash.testHistoryDetailText.contains("失败")
            && staleDash.testHistoryStatsText.contains("失败 1")
            && staleDash.testRetryAllButton.isEnabled,
          "detail=\(staleDash.testHistoryDetailText.prefix(60)) stats=\(staleDash.testHistoryStatsText)")

    let freshOutbox = v22TmpDir.appendingPathComponent("dash-fresh-pending/outbox")
    try? fm.createDirectory(at: freshOutbox, withIntermediateDirectories: true)
    let freshId = "20261214T071000000Z-fresh1"
    let freshJSON = """
    {"id":"\(freshId)","status":"pending","createdAt":"\(isoAgo(10))","updatedAt":"\(isoAgo(5))","attempts":0,"bot":"主","subject":"新待发任务","body":"来源：Safari\\n\\n指令：在途内容","chatMode":"entry"}
    """
    try? freshJSON.write(to: freshOutbox.appendingPathComponent("\(freshId).json"), atomically: true, encoding: .utf8)
    let freshEntry = HistoryStore(directory: freshOutbox).load().entries.first
    check("HistoryEntry：>3 分钟 pending 判陈旧可重试，3 分钟内新 pending 不可重试",
          staleEntryBeforeSweep?.isStalePending() == true
            && staleEntryBeforeSweep?.isRetryable() == true
            && freshEntry?.isStalePending() == false
            && freshEntry?.isRetryable() == false)
    let freshDash = DashboardWindowController(
        historyStore: HistoryStore(directory: freshOutbox),
        launchAgentManager: LaunchAgentManager(agentsDirectory: staleDir.appendingPathComponent("LaunchAgents2")),
        configURL: staleDir.appendingPathComponent("config2.json"),
        botsProvider: { [BotInfo(name: "主", directory: staleDir)] },
        accessibilityProvider: { true },
        screenCaptureProvider: { true },
        sweepHandler: { completion in
            completion(SendOutcome(code: 0, stderr: "", stdout: "", timedOut: false))
        },
        historyLoadQueue: nil
    )
    freshDash.prepareOffscreenForTesting()
    check("3 分钟内新 pending：App 历史页重发全部禁用、单条重发隐藏",
          !freshDash.testRetryAllButton.isEnabled && freshDash.testRetrySelectedButton.isHidden)

    // 真实 bridge/a2orca sweep 集成：App 打开刷新历史 -> 异步执行 sweep -> 陈旧 pending 变 failed 并可重发
    let e2eDir = v22TmpDir.appendingPathComponent("dash-sweep-e2e")
    let e2eHome = e2eDir.appendingPathComponent("home")
    let e2eOutbox = e2eHome.appendingPathComponent("outbox")
    try? fm.createDirectory(at: e2eOutbox, withIntermediateDirectories: true)
    let stubBin = e2eDir.appendingPathComponent("bin")
    try? fm.createDirectory(at: stubBin, withIntermediateDirectories: true)
    let stubOsa = stubBin.appendingPathComponent("osascript")
    let notifyLog = e2eDir.appendingPathComponent("notify.log")
    let osaScript = "#!/bin/sh\nprintf '%s\\n' \"$*\" >> \"$A2ORCA_NOTIFY_LOG\"\n"
    try? osaScript.write(to: stubOsa, atomically: true, encoding: .utf8)
    try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stubOsa.path)
    let repoRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
    let bridgePath = repoRoot.appendingPathComponent("bridge/a2orca").path
    var sweepEnv = ProcessInfo.processInfo.environment
    sweepEnv["A2ORCA_BIN"] = bridgePath
    sweepEnv["A2ORCA_HOME"] = e2eHome.path
    sweepEnv["A2ORCA_NOTIFY_LOG"] = notifyLog.path
    sweepEnv["PATH"] = stubBin.path + ":" + (sweepEnv["PATH"] ?? "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin")
    let e2eId = "20261214T060000000Z-stale-e2e"
    let e2eJSON = """
    {"id":"\(e2eId)","status":"pending","createdAt":"\(isoAgo(330))","updatedAt":"\(isoAgo(300))","attempts":0,"bot":"主","subject":"真实 sweep 任务","body":"来源：Safari\\n\\n指令：真实清扫","chatMode":"entry"}
    """
    let e2eFile = e2eOutbox.appendingPathComponent("\(e2eId).json")
    try? e2eJSON.write(to: e2eFile, atomically: true, encoding: .utf8)
    let e2eDash = DashboardWindowController(
        historyStore: HistoryStore(directory: e2eOutbox),
        launchAgentManager: LaunchAgentManager(agentsDirectory: e2eDir.appendingPathComponent("LaunchAgents")),
        configURL: e2eDir.appendingPathComponent("config.json"),
        botsProvider: { [BotInfo(name: "主", directory: e2eDir)] },
        accessibilityProvider: { true },
        screenCaptureProvider: { true },
        sweepHandler: { completion in
            DispatchQueue.global(qos: .utility).async {
                let outcome = Bridge.sweep(timeout: 10, env: sweepEnv)
                DispatchQueue.main.async { completion(outcome) }
            }
        },
        historyLoadQueue: nil
    )
    e2eDash.prepareOffscreenForTesting()
    let e2eDeadline = Date().addingTimeInterval(10)
    var e2eRaw = ""
    while Date() < e2eDeadline {
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))
        if let data = try? Data(contentsOf: e2eFile), let text = String(data: data, encoding: .utf8) {
            e2eRaw = text
            if text.contains("\"failed\"") && e2eDash.testHistoryDetailText.contains("失败") && e2eDash.testRetryAllButton.isEnabled {
                break
            }
        }
    }
    let notifyText = (try? String(contentsOf: notifyLog, encoding: .utf8)) ?? ""
    check("真实 bridge sweep：App 打开刷新历史后陈旧 pending 被清扫为 failed 并可重发",
          fm.isExecutableFile(atPath: bridgePath)
            && e2eRaw.contains("\"failed\"")
            && e2eDash.testHistoryDetailText.contains("失败")
            && e2eDash.testRetryAllButton.isEnabled,
          "raw=\(e2eRaw.prefix(120)) detail=\(e2eDash.testHistoryDetailText.prefix(60))")
    check("真实 bridge sweep：陈旧 pending 只发一次失败通知（stub osascript，无真实弹窗）",
          notifyText.contains("Orca 没送出去") && notifyText.split(separator: "\n").count == 1,
          "notify=\(notifyText)")
}

// 5.7 弹浮动面板前隐藏可见控制台 + ExternalAppTracker 外部前台应用记录/还原 + 单实例策略
do {
    var orderOutCalls = 0
    let hidWhenVisible = TransientOverlayPolicy.hideDashboardIfVisible(isVisible: true) { orderOutCalls += 1 }
    let hidWhenHidden = TransientOverlayPolicy.hideDashboardIfVisible(isVisible: false) { orderOutCalls += 1 }
    check("弹面板/遮罩前：控制台可见时先 orderOut 隐藏，不可见时不误调",
          hidWhenVisible && !hidWhenHidden && orderOutCalls == 1)

    var tracker = ExternalAppTracker<String>(isSelf: { $0 == "A2Orca" })
    tracker.recordActivated("Safari")
    tracker.recordActivated("A2Orca")
    check("ExternalAppTracker 忽略本 App 自身，保留最近外部 App（Safari）",
          tracker.lastExternalApp == "Safari")
    check("ExternalAppTracker 前台为本 App 时回退还原 Safari",
          tracker.resolveTargetApp(frontmost: "A2Orca") == "Safari")
    check("ExternalAppTracker 前台为其他外部 App（Cursor）时直接返回 Cursor",
          tracker.resolveTargetApp(frontmost: "Cursor") == "Cursor")

    check("单实例策略：无其他实例正常继续启动",
          SingleInstancePolicy.decide(hasOtherRunningInstance: false, launchInBackground: false) == .continueLaunch
            && SingleInstancePolicy.decide(hasOtherRunningInstance: false, launchInBackground: true) == .continueLaunch)
    check("单实例策略：已有实例且 --background 时静默退出",
          SingleInstancePolicy.decide(hasOtherRunningInstance: true, launchInBackground: true) == .exitSilently)
    check("单实例策略：已有实例且非 --background 时通知已有实例并退出",
          SingleInstancePolicy.decide(hasOtherRunningInstance: true, launchInBackground: false) == .notifyExistingAndExit)
}

print("")

// =========================================================================
// [6] A2Orca 2.3.0：WindowTargetSelector / AppShot 并行路由 / ComposePanel 截图+强调选字 / autoAppShot 设置
// =========================================================================
print("[6] 2.3.0 AppShot 窗口选择 / 并行分流 / 面板强调布局 / 快捷按钮 / 退出 App 过滤")

// 6.1 WindowTargetSelector 纯单测
do {
    let windows: [WindowSnapshotInfo] = [
        // 排在最前的其他 PID 窗口：应跳过
        WindowSnapshotInfo(windowID: 10, ownerPID: 999, layer: 0, alpha: 1.0, bounds: CGRect(x: 0, y: 0, width: 1200, height: 800), title: "Other App", ownerName: "Other"),
        // 目标 PID 的菜单栏/浮层（layer != 0）：应跳过
        WindowSnapshotInfo(windowID: 11, ownerPID: 500, layer: 25, alpha: 1.0, bounds: CGRect(x: 0, y: 0, width: 400, height: 300), title: "StatusBar", ownerName: "Safari"),
        // 目标 PID 的全透明窗口（alpha == 0）：应跳过
        WindowSnapshotInfo(windowID: 12, ownerPID: 500, layer: 0, alpha: 0.0, bounds: CGRect(x: 0, y: 0, width: 900, height: 600), title: "Invisible", ownerName: "Safari"),
        // 目标 PID 的极小工具窗（< 80x80）：应跳过
        WindowSnapshotInfo(windowID: 13, ownerPID: 500, layer: 0, alpha: 1.0, bounds: CGRect(x: 0, y: 0, width: 40, height: 40), title: "Tiny", ownerName: "Safari"),
        // 目标 PID 最顶层正常可见窗口：必须选中！
        WindowSnapshotInfo(windowID: 14, ownerPID: 500, layer: 0, alpha: 1.0, bounds: CGRect(x: 100, y: 100, width: 1280, height: 800), title: "  Q3 财报.pdf  ", ownerName: "Preview"),
        // 同 PID 的后排窗口：不应覆盖前排
        WindowSnapshotInfo(windowID: 15, ownerPID: 500, layer: 0, alpha: 1.0, bounds: CGRect(x: 50, y: 50, width: 1000, height: 700), title: "Back Window", ownerName: "Preview"),
    ]
    let picked = WindowTargetSelector.pickFrontmostWindow(forPID: 500, from: windows)
    check(
        "WindowTargetSelector 按 z-order 选目标 PID 最顶层 layer-0 非透明非极小窗口",
        picked?.windowID == 14 && picked?.title == "Q3 财报.pdf",
        "picked=\(String(describing: picked))"
    )
    check(
        "WindowTargetSelector 无符合条件窗口时返回 nil（触发屏幕回退）",
        WindowTargetSelector.pickFrontmostWindow(forPID: 777, from: windows) == nil
    )

    // 共享 3.0s 总预算：窗口截图耗时 1.5s 失败后，回退只拿到剩余 1.5s（绝不再给完整 3.0s）
    var virtualNow = Date(timeIntervalSince1970: 1_000_000)
    var seenWindowBudget: TimeInterval?
    var seenFallbackBudget: TimeInterval?
    let fallbackShot = AppShotResult(url: v22TmpDir.appendingPathComponent("fb.png"), kind: .screenFallback, windowTitle: "")
    let budgetRes = AppShotCapturer.captureWithSharedBudget(
        totalTimeout: 3.0,
        maxWindowTimeout: 2.0,
        minFallbackTimeout: 0.25,
        now: { virtualNow },
        captureWindow: { budget in
            seenWindowBudget = budget
            virtualNow = virtualNow.addingTimeInterval(1.5)
            return nil
        },
        captureFallback: { budget in
            seenFallbackBudget = budget
            return fallbackShot
        }
    )
    check(
        "AppShot 共享总预算：窗口最多 2.0s，耗时 1.5s 失败后回退仅获剩余 1.5s",
        budgetRes == fallbackShot
            && abs((seenWindowBudget ?? 0) - 2.0) < 0.001
            && abs((seenFallbackBudget ?? 0) - 1.5) < 0.001,
        "win=\(String(describing: seenWindowBudget)) fb=\(String(describing: seenFallbackBudget))"
    )

    // 剩余预算 <= 0.25s 时跳过回退，避免超总预算
    var virtualNow2 = Date(timeIntervalSince1970: 2_000_000)
    var fallbackCalledWhenExhausted = false
    let exhaustedRes = AppShotCapturer.captureWithSharedBudget(
        totalTimeout: 3.0,
        maxWindowTimeout: 2.85,
        minFallbackTimeout: 0.25,
        now: { virtualNow2 },
        captureWindow: { _ in
            virtualNow2 = virtualNow2.addingTimeInterval(2.85)
            return nil
        },
        captureFallback: { _ in
            fallbackCalledWhenExhausted = true
            return fallbackShot
        }
    )
    check(
        "AppShot 共享总预算：剩余时间 <= 0.25s 时跳过回退不超总预算",
        exhaustedRes == nil && !fallbackCalledWhenExhausted
    )

    // 看门狗默认超时严格大于 AppShot 3.0s 总预算
    check(
        "TriggerController 默认看门狗超时（4.0s）严格大于 AppShot 3.0s 总预算",
        TextTriggerCoordinator.defaultReadTimeout == 4.0
            && TextTriggerCoordinator.defaultReadTimeout > AppShotCapturer.defaultTotalTimeout
    )

    // 后台线程 .prohibited 离屏护栏：非主线程也返回 true，绝不调真实 screencapture
    let bgSem = DispatchSemaphore(value: 0)
    var bgProhibited = false
    var bgShotNil = false
    DispatchQueue.global(qos: .userInitiated).async {
        bgProhibited = AppProcessGuard.isProhibited
        let shot = AppShotCapturer.capture(frontmostPID: 500, mouseLocation: .zero)
        bgShotNil = (shot == nil)
        bgSem.signal()
    }
    _ = bgSem.wait(timeout: .now() + 1.0)
    check("后台线程 .prohibited 离屏护栏生效且绝不调用真实 screencapture", bgProhibited && bgShotNil)
}

// 6.2 TriggerController 2.3.0 路由与并行抓取单测
do {
    let fakeShotURL = v22TmpDir.appendingPathComponent("fake-appshot.png")
    let sampleShot = AppShotResult(url: fakeShotURL, kind: .window(title: "产品需求"), windowTitle: "产品需求")

    // autoAppShot=true 全部 4 种组合
    let bothAction = TextTriggerPolicy.decideAfterCapture(
        source: .doubleTapOption, text: "重点句子", appShot: sampleShot, autoAppShot: true, screenCaptureGranted: true
    )
    check("autoAppShot=true 有图+有字：面板同时带图和强调文字",
          bothAction == .openPanel(text: "重点句子", screenshot: sampleShot, notice: nil))

    let shotOnlyAction = TextTriggerPolicy.decideAfterCapture(
        source: .doubleTapOption, text: "   ", appShot: sampleShot, autoAppShot: true, screenCaptureGranted: true
    )
    check("autoAppShot=true 有图+无字：直接开面板带图（不再跳框选遮罩）",
          shotOnlyAction == .openPanel(text: "", screenshot: sampleShot, notice: nil))

    let textOnlyNoPerm = TextTriggerPolicy.decideAfterCapture(
        source: .doubleTapOption, text: "仅选字", appShot: nil, autoAppShot: true, screenCaptureGranted: false
    )
    if case .openPanel(let t, let s, let n) = textOnlyNoPerm {
        check("autoAppShot=true 无图（无录屏）+有字：开面板带文字并给柔和录屏提示",
              t == "仅选字" && s == nil && (n?.contains("屏幕录制") == true))
    } else {
        check("autoAppShot=true 无图（无录屏）+有字：开面板带文字并给柔和录屏提示", false, "\(textOnlyNoPerm)")
    }

    let neitherAction = TextTriggerPolicy.decideAfterCapture(
        source: .doubleTapOption, text: nil, appShot: nil, autoAppShot: true, screenCaptureGranted: false
    )
    if case .notifyOnly = neitherAction {
        check("autoAppShot=true 无图+无字：仅轻量通知，绝不弹空面板", true)
    } else {
        check("autoAppShot=true 无图+无字：仅轻量通知，绝不弹空面板", false, "\(neitherAction)")
    }

    // autoAppShot=false 保持旧分流
    let legacyNoText = TextTriggerPolicy.decideAfterCapture(
        source: .doubleTapOption, text: "", appShot: nil, autoAppShot: false, screenCaptureGranted: true
    )
    check("autoAppShot=false 无选字+有录屏：保持切入手动框选截图", legacyNoText == .startScreenshot(notice: nil))

    // 端到端并行抓取验证（3.5.2 流式）：截图先到即开面板，选字并行完成后回填，不重开面板
    var openedText: String?
    var openedShot: AppShotResult?
    var updatedText: String?
    var openedCount = 0
    var onScreenshotCB: ((AppShotResult) -> Void)?
    var onFinishedCB: (() -> Void)?
    let parallelSelectionGate = DispatchSemaphore(value: 0)
    let parallelCoordinator = TextTriggerCoordinator(
        isBlocked: { false },
        isAccessibilityTrusted: { true },
        isScreenCaptureGranted: { true },
        isAutoAppShotEnabled: { true },
        promptAccessibility: { },
        readSelection: { _, _, _ in
            _ = parallelSelectionGate.wait(timeout: .now() + 2.0)
            return "并行的选中强调文本"
        },
        captureAppShotProgress: { _, _, _, screenshotCB, _, finishedCB in
            onScreenshotCB = screenshotCB
            onFinishedCB = finishedCB
        },
        openPanel: { text, shot, _, _ in
            openedCount += 1
            openedText = text
            openedShot = shot
        },
        onContextUpdate: { text, _, _ in updatedText = text },
        startScreenshot: { _ in },
        notify: { _, _ in },
        readQueue: DispatchQueue(label: "com.onorca.a2orca.test.parallel", attributes: .concurrent),
        mainQueue: .main
    )
    parallelCoordinator.trigger(source: .doubleTapOption, isFrontmostSelf: false, sourcePID: 500)
    let callbacksReady = waitUntil(timeout: 0.5) { onScreenshotCB != nil && onFinishedCB != nil }
    onScreenshotCB?(sampleShot)
    let openedEarly = waitUntil(timeout: 0.5) { openedCount == 1 }
    check("并行协调器（autoAppShot=true）：截图先到即开面板，不等选字完成",
          callbacksReady && openedEarly && openedText == "" && openedShot == sampleShot && !parallelCoordinator.isReading)
    parallelSelectionGate.signal()
    let backfilled = waitUntil(timeout: 0.5) { updatedText == "并行的选中强调文本" }
    check("并行协调器：并行选字完成后回填更新，不重复开面板",
          backfilled && openedCount == 1)
    onFinishedCB?()
    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
    parallelCoordinator.cancelActiveContext()
}

// 6.3 ComposePanel 2.3.0 离屏测试（AppShot + 强调选字、纯 AppShot 隐藏选字框、「×」移除、「框选」保草稿、发送传 --image + --text）
do {
    // 写入一份合法 1x1 PNG 到临时目录供 NSImage 加载
    let pngBase64 = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg=="
    let pngURL = v22TmpDir.appendingPathComponent("tiny-appshot.png")
    if let pngData = Data(base64Encoded: pngBase64) {
        try? pngData.write(to: pngURL)
    }

    let bots = [
        BotInfo(name: "主", directory: v22TmpDir.appendingPathComponent("b1")),
        BotInfo(name: "开发", directory: v22TmpDir.appendingPathComponent("b2")),
    ]

    // 场景 A：同时有 AppShot + 选中文字
    var capturedReq: SendRequest?
    var capturedDraft: ComposeDraftSnapshot?
    let ctxBoth = ComposeContext(
        sourceAppName: "Preview",
        sourceAppIcon: nil,
        text: "净利润同比增长 42%",
        screenshot: pngURL,
        screenshotKind: .window(title: "财报 PDF"),
        windowTitle: "财报 PDF",
        initialInstruction: "核对这项指标",
        bots: bots,
        initialBot: "开发",
        notice: nil,
        restoreApp: nil
    )
    let panelBoth = ComposePanelController(context: ctxBoth) { req, completion in
        capturedReq = req
        completion(SendOutcome(code: 0, stderr: "", stdout: "", timedOut: false))
    }
    panelBoth.onRequestRegionCapture = { draft in capturedDraft = draft }
    panelBoth.prepareOffscreenForTesting()

    check("ComposePanel 同时有图+有字：截图区与选字区同时可见",
          panelBoth.testScreenshotSectionVisible && panelBoth.testContentSectionVisible)
    check("ComposePanel 同时有图+有字：标注「窗口截图 · 财报 PDF」与「选中内容 · 重点强调」",
          panelBoth.testScreenshotBadgeText == "窗口截图 · 财报 PDF"
            && panelBoth.testContentCaptionText == "选中内容 · 重点强调",
          "badge=\(panelBoth.testScreenshotBadgeText) caption=\(panelBoth.testContentCaptionText)")

    // 点击「框选」按钮：回调保留指令草稿、选中文字与固定主路由 Bot
    panelBoth.testInstructionTextView.string = "保留这份草稿"
    panelBoth.testRegionCaptureButton.performClick(nil)
    check(
        "ComposePanel 点击「框选」按钮回调保留指令草稿、选中文字、固定主路由 Bot 与原截图信息",
        capturedDraft?.text == "净利润同比增长 42%"
            && capturedDraft?.instruction == "保留这份草稿"
            && capturedDraft?.selectedBot == "主"
            && capturedDraft?.oldScreenshot == pngURL
    )

    // 发送时同时传 --image、--title 与选中文字
    panelBoth.testSendButton.performClick(nil)
    let argvBoth = capturedReq.map { Bridge.arguments(for: $0) } ?? []
    check(
        "ComposePanel 发送同时传 images/title/text，argv 含 --image、--title 与 --text-file -",
        capturedReq?.images == [pngURL.path]
            && capturedReq?.title == "财报 PDF"
            && capturedReq?.text == "净利润同比增长 42%"
            && argvBoth.contains("--image")
            && argvBoth.contains(pngURL.path)
            && argvBoth.contains("--title")
            && argvBoth.contains("财报 PDF"),
        "argv=\(argvBoth)"
    )

    // 场景 B：仅有 AppShot 无选字 → 隐藏空选字框；点「×」移除截图后恢复可手输文本区
    let pngURL2 = v22TmpDir.appendingPathComponent("tiny-appshot-2.png")
    if let pngData = Data(base64Encoded: pngBase64) {
        try? pngData.write(to: pngURL2)
    }
    let ctxShotOnly = ComposeContext(
        sourceAppName: "Safari",
        sourceAppIcon: nil,
        text: "",
        screenshot: pngURL2,
        screenshotKind: .window(title: ""),
        windowTitle: "",
        bots: bots,
        initialBot: "主",
        notice: nil,
        restoreApp: nil
    )
    var instrOnlyReq: SendRequest?
    let panelShotOnly = ComposePanelController(context: ctxShotOnly) { req, completion in
        instrOnlyReq = req
        completion(SendOutcome(code: 0, stderr: "", stdout: "", timedOut: false))
    }
    panelShotOnly.prepareOffscreenForTesting()
    check("ComposePanel 仅有 AppShot 无选字：截图区可见且隐藏空选字框保持紧凑",
          panelShotOnly.testScreenshotSectionVisible && panelShotOnly.testScreenshotPreviewVisible && !panelShotOnly.testContentSectionVisible)
    check("ComposePanel 无窗口标题时截图徽标回退到 App 名（窗口截图 · Safari）",
          panelShotOnly.testScreenshotBadgeText == "窗口截图 · Safari",
          panelShotOnly.testScreenshotBadgeText)

    panelShotOnly.testRemoveScreenshotButton.performClick(nil)
    check("ComposePanel 点击「×」移除截图且无选字：隐藏缩略图/×/空选字卡片、标题改「未附截图」、保留「框选」按钮可见可点",
          !panelShotOnly.testScreenshotPreviewVisible
            && !panelShotOnly.testRemoveScreenshotButtonVisible
            && panelShotOnly.testScreenshotBadgeText == "未附截图"
            && panelShotOnly.testRegionCaptureButtonVisible
            && panelShotOnly.testCurrentScreenshotURL == nil
            && !panelShotOnly.testContentSectionVisible
            && panelShotOnly.testContentCaptionText == "选中文字",
          "preview=\(panelShotOnly.testScreenshotPreviewVisible) removeVis=\(panelShotOnly.testRemoveScreenshotButtonVisible) regionVis=\(panelShotOnly.testRegionCaptureButtonVisible) badge=\(panelShotOnly.testScreenshotBadgeText) contentVis=\(panelShotOnly.testContentSectionVisible)")

    // 移除截图后仅填写指令即可直接发送（与 bridge 一致）
    panelShotOnly.testInstructionTextView.string = "只发这条指令给机器人"
    panelShotOnly.testSendButton.performClick(nil)
    check("ComposePanel 移除截图后仅填非空指令可直接发送",
          instrOnlyReq?.instruction == "只发这条指令给机器人"
            && instrOnlyReq?.images.isEmpty == true
            && instrOnlyReq?.text == "",
          "req=\(String(describing: instrOnlyReq))")
}

// 6.4 Settings.autoAppShot 默认 true + Dashboard 开关 + ExternalAppTracker 过滤 isTerminated
do {
    testDefaults.removeObject(forKey: "autoAppShot")
    check("Settings.autoAppShot 默认 true", Settings.autoAppShot == true)

    let dashDir2 = v22TmpDir.appendingPathComponent("dash-230")
    let dash230 = DashboardWindowController(
        historyStore: HistoryStore(directory: dashDir2.appendingPathComponent("outbox")),
        launchAgentManager: LaunchAgentManager(agentsDirectory: dashDir2.appendingPathComponent("LaunchAgents")),
        configURL: dashDir2.appendingPathComponent("config.json"),
        botsProvider: { [BotInfo(name: "主", directory: dashDir2)] },
        accessibilityProvider: { true },
        screenCaptureProvider: { true },
        sweepHandler: { completion in
            completion(SendOutcome(code: 0, stderr: "", stdout: "", timedOut: false))
        },
        historyLoadQueue: nil
    )
    dash230.prepareOffscreenForTesting()
    check("Dashboard 默认开启 autoAppShot 时顶部状态文案提及窗口截图",
          dash230.testStatusBannerText.contains("窗口截图"),
          dash230.testStatusBannerText)
    dash230.testSetAutoAppShot(false)
    check("Dashboard 关闭默认窗口截图写入 Settings.autoAppShot == false", Settings.autoAppShot == false)
    dash230.testSetAutoAppShot(true)
    check("Dashboard 开启默认窗口截图写入 Settings.autoAppShot == true", Settings.autoAppShot == true)

    struct FakeApp: Equatable {
        let name: String
        var terminated: Bool
    }
    var terminatedSet: Set<String> = []
    var termTracker = ExternalAppTracker<FakeApp>(
        isSelf: { $0.name == "A2Orca" },
        isTerminated: { $0.terminated || terminatedSet.contains($0.name) }
    )
    termTracker.recordActivated(FakeApp(name: "OldApp", terminated: false))
    terminatedSet.insert("OldApp")
    check("ExternalAppTracker 过滤已退出（isTerminated）的外部应用，不归还给失效句柄",
          termTracker.resolveTargetApp(frontmost: FakeApp(name: "A2Orca", terminated: false)) == nil)
}

// 6.5 A2Orca 3.1.0：AppShot 窗口 AX 文本树（纯格式化/截断/匹配/状态/上下文透传/面板提示）
do {
    // 6.5.1 格式化：缩进、字段清洗、单行截断、引号转义
    let tree = AXNode(role: "AXWindow", title: "  财报\n摘要  ", value: "", description: "", children: [
        AXNode(role: "AXHeading", title: "Q3 业绩", value: "1"),
        AXNode(role: "AXLink", title: "详情", description: "打开  详情\n页面", url: "https://example.test/detail"),
        AXNode(role: "AXStaticText", value: "营收\t同比   增长  \"42%\"", description: "营收 同比 增长 \"42%\""),
    ])
    let formatted = AXWindowTextFormatter.format(root: tree)
    check(
        "AX 新可读格式：容器不出行，扁平文本流保留正文/链接 URL，title 与 desc 重复去重",
        formatted.text == [
            "Q3 业绩",
            "打开 详情 页面（https://example.test/detail）",
            "营收 同比 增长 \"42%\"",
        ].joined(separator: "\n"),
        formatted.text
    )
    let longFieldNode = AXNode(role: "AXStaticText", value: String(repeating: "长", count: 260))
    let longFieldLine = AXWindowTextFormatter.formatLine(for: longFieldNode)
    let longFieldValue = AXWindowTextFormatter.normalizeField(String(repeating: "长", count: 260))
    check(
        "AX 段落/文本区不再按 200 字截断（默认保留到 4000 字）",
        longFieldValue.count == 260 && longFieldLine.count == 260 && !longFieldLine.contains("…"),
        "len=\(longFieldValue.count)"
    )

    // 6.5.2 无固定深度截断 / 内容节点上限 / 字符截断与省略标记
    var deep = AXNode(role: "AXStaticText", value: "DEEP")
    for level in 0..<24 {
        deep = AXNode(role: "AXGroup", title: "L\(level)", children: [deep])
    }
    let deepRes = AXWindowTextFormatter.format(root: deep)
    check(
        "AX 无固定深度截断：Chromium 式 24 层 AXGroup 包装后的正文仍能读出，且空容器不出行",
        deepRes.text == "DEEP" && deepRes.contentNodeCount == 1 && !deepRes.text.contains("AXGroup"),
        deepRes.text
    )

    let manyNodes = AXNode(role: "AXWindow", title: "T", children: (0..<605).map { AXNode(role: "AXStaticText", value: "行\($0)") })
    let nodeRes = AXWindowTextFormatter.format(root: manyNodes)
    check(
        "AX 内容节点上限 600（容器不占预算）：只渲染 600 个文本节点并追加截断标记",
        nodeRes.renderedNodeCount == 600
            && nodeRes.contentNodeCount == 600
            && nodeRes.text.contains("窗口文字超过 600 个文本节点，已截断")
            && !nodeRes.text.contains("行600"),
        "nodes=\(nodeRes.renderedNodeCount)"
    )
    let containerBudget = AXNode(role: "AXWindow", children: (0..<50).map { idx in
        AXNode(role: "AXGroup", children: [
            AXNode(role: "AXScrollArea", children: [
                AXNode(role: "AXList", children: [
                    AXNode(role: "AXRow", children: [AXNode(role: "AXStaticText", value: "容器深层 \(idx)")]),
                ]),
            ]),
        ])
    })
    let containerBudgetRes = AXWindowTextFormatter.format(root: containerBudget)
    check(
        "AX 容器包装层不占内容节点预算：50 条多层包装正文全部输出",
        containerBudgetRes.contentNodeCount == 50 && containerBudgetRes.text.contains("容器深层 49"),
        "nodes=\(containerBudgetRes.contentNodeCount)"
    )

    let longAX = AXNode(role: "AXWindow", title: "T", children: (0..<80).map { _ in AXNode(role: "AXStaticText", value: "中文字符😀") })
    let charRes = AXWindowTextFormatter.format(root: longAX, maxChars: 120)
    let charResUtf8Valid = String(data: Data(charRes.text.utf8), encoding: .utf8) == charRes.text
    check(
        "3.1.0 AX 字符上限（含中文/emoji 多字节）：最终 <= 上限、带原文/保留字数标记、UTF-8 完整无替换符",
        charRes.truncated
            && charRes.text.count <= 120
            && charRes.text.contains("窗口文字过长已截断：原")
            && charRes.text.contains("保留前")
            && charResUtf8Valid
            && !charRes.text.contains("\u{FFFD}")
            && charRes.originalCharCount > 120,
        "chars=\(charRes.text.count) original=\(charRes.originalCharCount)"
    )

    // 6.5.3 纯窗口匹配：标题/多窗口/bounds 容差/focused 标题兜底
    let windowsForMatch: [AXWindowCandidateInfo] = [
        AXWindowCandidateInfo(title: "Back", bounds: CGRect(x: 0, y: 0, width: 1000, height: 700)),
        AXWindowCandidateInfo(title: "目标窗口", bounds: CGRect(x: 100, y: 100, width: 800, height: 600)),
        AXWindowCandidateInfo(title: "Dup", bounds: CGRect(x: 0, y: 0, width: 800, height: 600)),
        AXWindowCandidateInfo(title: "Dup", bounds: CGRect(x: 500, y: 300, width: 800, height: 600)),
    ]
    check(
        "3.1.0 AX 窗口匹配：按标题选中多窗口中的目标窗口",
        AXWindowMatcher.matchIndex(targetTitle: " 目标窗口 ", targetBounds: .zero, candidates: windowsForMatch) == 1
    )
    check(
        "3.1.0 AX 窗口匹配：同名多窗口按 bounds 最近选择",
        AXWindowMatcher.matchIndex(
            targetTitle: "Dup",
            targetBounds: CGRect(x: 505, y: 300, width: 800, height: 600),
            candidates: windowsForMatch
        ) == 3
    )
    check(
        "3.1.0 AX 窗口匹配：标题不匹配时按 bounds 容差匹配（含 24pt 内偏移）",
        AXWindowMatcher.matchIndex(
            targetTitle: "CG 标题",
            targetBounds: CGRect(x: 112, y: 108, width: 796, height: 604),
            candidates: windowsForMatch
        ) == 1
            && AXWindowMatcher.matchIndex(
                targetTitle: "完全不匹配",
                targetBounds: CGRect(x: 999, y: 999, width: 100, height: 100),
                candidates: windowsForMatch
            ) == nil
    )
    check(
        "3.1.0 AX focusedWindow 兜底：仅标题匹配时采用（空目标/不同标题拒绝）",
        AXWindowMatcher.focusedFallbackMatches(targetTitle: "目标窗口", focusedTitle: " 目标窗口 ")
            && !AXWindowMatcher.focusedFallbackMatches(targetTitle: "目标窗口", focusedTitle: "别的窗口")
            && !AXWindowMatcher.focusedFallbackMatches(targetTitle: "", focusedTitle: "")
    )

    // 6.5.4 采集器降级状态 + 注入后端匹配/兜底 + 取消
    let sampleTarget = AXCaptureTarget(
        pid: 4242,
        windowTitle: "目标窗口",
        windowBounds: CGRect(x: 100, y: 100, width: 800, height: 600),
        appName: "Demo",
        bundleId: "com.example.Demo"
    )
    let sampleRoot = AXNode(role: "AXWindow", title: "目标窗口", children: [AXNode(role: "AXStaticText", value: "窗口正文")])
    let sampleSnapshot = AXWindowSnapshot(title: "目标窗口", bounds: sampleTarget.windowBounds, root: sampleRoot)

    let notGrantedBackend = OffscreenAXBackend()
    notGrantedBackend.trusted = false
    let noGrantRes = AXWindowTextCollector.collect(target: sampleTarget, backend: notGrantedBackend)
    check(
        "3.1.0 AX 无辅助功能权限：直接 ax_not_granted，不读取 AX 树",
        noGrantRes.status == .notGranted && noGrantRes.text.isEmpty && notGrantedBackend.fetchCount == 0,
        noGrantRes.status.rawValue
    )

    let timeoutBackend = OffscreenAXBackend()
    timeoutBackend.result = .timeout
    let timeoutRes = AXWindowTextCollector.collect(target: sampleTarget, backend: timeoutBackend)
    check(
        "3.1.0 AX 超时：返回 ax_timeout 降级（纯截图继续发）",
        timeoutRes.status == .timeout && timeoutRes.text.isEmpty,
        timeoutRes.status.rawValue
    )

    let unavailableBackend = OffscreenAXBackend()
    unavailableBackend.result = .unavailable
    let unavailableRes = AXWindowTextCollector.collect(target: sampleTarget, backend: unavailableBackend)
    check(
        "3.1.0 AX 不匹配/失败：返回 ax_unavailable",
        unavailableRes.status == .unavailable && unavailableRes.text.isEmpty,
        unavailableRes.status.rawValue
    )

    let emptyBackend = OffscreenAXBackend()
    emptyBackend.result = .success(
        windows: [AXWindowSnapshot(title: "目标窗口", bounds: sampleTarget.windowBounds, root: AXNode(role: "AXUnknown"))],
        focused: nil
    )
    let emptyRes = AXWindowTextCollector.collect(target: sampleTarget, backend: emptyBackend)
    check(
        "3.1.0 AX 空树：返回 ax_empty",
        emptyRes.status == .empty && emptyRes.text.isEmpty,
        emptyRes.status.rawValue
    )

    let noWindowRes = AXWindowTextCollector.collect(target: nil, backend: notGrantedBackend)
    check(
        "3.1.0 AX 无窗口目标（screenFallback）：返回 ax_no_window",
        noWindowRes.status == .noWindow && noWindowRes.text.isEmpty,
        noWindowRes.status.rawValue
    )

    let cancelledToken = ReadCancellationToken()
    cancelledToken.cancel()
    let cancelledBackend = OffscreenAXBackend()
    cancelledBackend.result = .success(windows: [sampleSnapshot], focused: nil)
    let cancelledRes = AXWindowTextCollector.collect(target: sampleTarget, backend: cancelledBackend, cancellation: cancelledToken)
    check(
        "3.1.0 AX 遵守 ReadCancellationToken：已取消直接 ax_timeout 且不读取 AX",
        cancelledRes.status == .timeout && cancelledBackend.fetchCount == 0,
        cancelledRes.status.rawValue
    )

    let multiWindowBackend = OffscreenAXBackend()
    multiWindowBackend.result = .success(
        windows: [
            AXWindowSnapshot(title: "Back", bounds: CGRect(x: 0, y: 0, width: 1000, height: 700), root: AXNode(role: "AXWindow", title: "Back", children: [AXNode(role: "AXStaticText", value: "后台窗口")])),
            sampleSnapshot,
        ],
        focused: nil
    )
    let okRes = AXWindowTextCollector.collect(target: sampleTarget, backend: multiWindowBackend)
    check(
        "3.1.0 AX 采集成功：多窗口按标题选中并输出缩进文本树",
        okRes.status == .ok
            && okRes.text.contains("窗口正文")
            && !okRes.text.contains("AXWindow")
            && !okRes.text.contains("AXStaticText")
            && !okRes.text.contains("后台窗口"),
        okRes.text
    )

    let boundsOnlyBackend = OffscreenAXBackend()
    boundsOnlyBackend.result = .success(
        windows: [
            AXWindowSnapshot(
                title: "AX 自己的标题",
                bounds: CGRect(x: sampleTarget.windowBounds.minX + 8, y: sampleTarget.windowBounds.minY - 6, width: sampleTarget.windowBounds.width, height: sampleTarget.windowBounds.height),
                root: AXNode(role: "AXWindow", title: "AX 自己的标题", children: [AXNode(role: "AXStaticText", value: "bounds 命中")])
            ),
        ],
        focused: nil
    )
    let boundsOnlyRes = AXWindowTextCollector.collect(target: sampleTarget, backend: boundsOnlyBackend)
    check(
        "3.1.0 AX 采集成功：标题不同但 bounds 在容差内也命中",
        boundsOnlyRes.status == .ok && boundsOnlyRes.text.contains("bounds 命中"),
        boundsOnlyRes.status.rawValue
    )

    let focusedBackend = OffscreenAXBackend()
    focusedBackend.result = .success(windows: [], focused: AXWindowSnapshot(title: " 目标窗口 ", bounds: .zero, root: sampleRoot))
    let focusedRes = AXWindowTextCollector.collect(target: sampleTarget, backend: focusedBackend)
    let focusedMismatchBackend = OffscreenAXBackend()
    focusedMismatchBackend.result = .success(windows: [], focused: AXWindowSnapshot(title: "别的窗口", bounds: .zero, root: sampleRoot))
    let focusedMismatchRes = AXWindowTextCollector.collect(target: sampleTarget, backend: focusedMismatchBackend)
    check(
        "3.1.0 AX 窗口列表匹配不到时：focusedWindow 标题匹配可用，不匹配返回 ax_unavailable",
        focusedRes.status == .ok && focusedRes.text.contains("窗口正文")
            && focusedMismatchRes.status == .unavailable,
        "focused=\(focusedRes.status.rawValue) mismatch=\(focusedMismatchRes.status.rawValue)"
    )

    // .prohibited 离屏护栏：真实 AX 后端绝不发起 AX / screencapture
    let prohibitedStart = Date()
    let prohibitedAX = AXWindowTextCollector.collect(target: sampleTarget)
    let prohibitedElapsed = Date().timeIntervalSince(prohibitedStart)
    check(
        "3.1.0 .prohibited 离屏护栏：默认真实 AX 后端直接 ax_unavailable，不触碰真实 AX",
        prohibitedAX.status == .unavailable && prohibitedAX.text.isEmpty && prohibitedElapsed < 0.5,
        "status=\(prohibitedAX.status.rawValue) elapsed=\(String(format: "%.3f", prohibitedElapsed))"
    )

    // 6.5.5 AppShotResult 字段 / sidecar JSON / screenFallback
    let resultWindow = AppShotCapturer.makeWindowResult(
        url: v22TmpDir.appendingPathComponent("ax-window.png"),
        target: WindowCaptureTarget(windowID: 7, title: "目标窗口", ownerName: "Demo", bounds: sampleTarget.windowBounds),
        identity: AppShotAppIdentity(appName: "Demo", bundleId: "com.example.Demo"),
        ax: okRes
    )
    let resultFallback = AppShotCapturer.makeFallbackResult(
        url: v22TmpDir.appendingPathComponent("ax-fallback.png"),
        identity: AppShotAppIdentity(appName: "Demo", bundleId: "com.example.Demo")
    )
    let legacyResult = AppShotResult(url: URL(fileURLWithPath: "/tmp/legacy.png"), kind: .window(title: "Legacy"), windowTitle: "Legacy")
    check(
        "3.1.0 AppShotResult 带 appName/bundleId/windowTitle/axStatus/axText；旧三参初始化兼容",
        resultWindow.appName == "Demo"
            && resultWindow.bundleId == "com.example.Demo"
            && resultWindow.windowTitle == "目标窗口"
            && resultWindow.axStatus == .ok
            && resultWindow.axText.contains("窗口正文")
            && resultWindow.appshotContext.bundleId == "com.example.Demo"
            && legacyResult.appName == "" && legacyResult.bundleId == "" && legacyResult.axStatus == .unavailable
    )
    check(
        "3.1.0 screenFallback 带 frontmost app bundleId/appName、空窗口标题与 ax_no_window",
        resultFallback.kind == .screenFallback
            && resultFallback.appName == "Demo"
            && resultFallback.bundleId == "com.example.Demo"
            && resultFallback.windowTitle == ""
            && resultFallback.axStatus == .noWindow
            && resultFallback.axText == ""
    )
    let sidecarDirectory = v22TmpDir.appendingPathComponent("ax-sidecar")
    let sidecarURL = resultWindow.appshotContext.writeTemporarySidecar(directory: sidecarDirectory)
    let sidecarJSON = sidecarURL.flatMap { try? Data(contentsOf: $0) }.flatMap {
        (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any]
    }
    let sidecarPerms = sidecarURL
        .flatMap { try? FileManager.default.attributesOfItem(atPath: $0.path) }?[.posixPermissions] as? NSNumber
    check(
        "3.1.0 AppShotContext sidecar JSON 含 appName/bundleId/windowTitle/axStatus/axText 且权限 0600",
        sidecarJSON?["appName"] as? String == "Demo"
            && sidecarJSON?["bundleId"] as? String == "com.example.Demo"
            && sidecarJSON?["windowTitle"] as? String == "目标窗口"
            && sidecarJSON?["axStatus"] as? String == "ok"
            && (sidecarJSON?["axText"] as? String)?.contains("窗口正文") == true
            && (sidecarPerms?.intValue ?? 0) & 0o777 == 0o600,
        "perms=\(String(sidecarPerms?.intValue ?? 0, radix: 8))"
    )

    // 启动清理：appshot-context-*.json 无条件删除，截图仍按一天前清理
    let sweepDir = v22TmpDir.appendingPathComponent("sweep-test")
    try? FileManager.default.createDirectory(at: sweepDir, withIntermediateDirectories: true)
    let freshSidecar = sweepDir.appendingPathComponent("appshot-context-fresh.json")
    let oldShot = sweepDir.appendingPathComponent("appshot-old.png")
    let freshShot = sweepDir.appendingPathComponent("appshot-fresh.png")
    try? Data("{}".utf8).write(to: freshSidecar)
    try? Data("old".utf8).write(to: oldShot)
    try? Data("new".utf8).write(to: freshShot)
    let oldDate = Date().addingTimeInterval(-2 * 86400)
    try? FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: oldShot.path)
    Screenshot.sweepStale(directory: sweepDir)
    check(
        "3.1.0 启动清理：appshot-context-*.json 无条件清掉，一天前截图清理、新截图保留",
        !FileManager.default.fileExists(atPath: freshSidecar.path)
            && !FileManager.default.fileExists(atPath: oldShot.path)
            && FileManager.default.fileExists(atPath: freshShot.path)
    )

    // 6.5.6 ComposePanel 上下文透传、badge 提示、sidecar 发送与清理、移除/框选清空
    let pngBase64 = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg=="
    let ctxPngURL = v22TmpDir.appendingPathComponent("ax-panel.png")
    if let data = Data(base64Encoded: pngBase64) { try? data.write(to: ctxPngURL) }
    let ctxBots = [BotInfo(name: "主", directory: v22TmpDir.appendingPathComponent("axb1"))]
    let axAppshot = AppShotContext(
        appName: "Google Chrome",
        bundleId: "com.google.Chrome",
        windowTitle: "财报页面",
        axStatus: .ok,
        axText: "财报页面\n营收 42%"
    )
    var capturedAXReq: SendRequest?
    var capturedSidecarJSON: [String: Any]?
    var sidecarPathForCheck = ""
    let panelAX = ComposePanelController(context: ComposeContext(
        sourceAppName: "Google Chrome",
        sourceAppIcon: nil,
        text: "",
        screenshot: ctxPngURL,
        screenshotKind: .window(title: "财报页面"),
        windowTitle: "财报页面",
        bots: ctxBots,
        initialBot: "主",
        notice: nil,
        restoreApp: nil,
        appshot: axAppshot
    )) { req, completion in
        capturedAXReq = req
        sidecarPathForCheck = req.appshotContextPath
        if let data = FileManager.default.contents(atPath: req.appshotContextPath),
           let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            capturedSidecarJSON = obj
        }
        completion(SendOutcome(code: 0, stderr: "", stdout: "", timedOut: false))
    }
    panelAX.prepareOffscreenForTesting()
    check(
        "3.1.0 ComposePanel AX 有文本：截图 badge 追加「含窗口文字」",
        panelAX.testScreenshotBadgeText == "窗口截图 · 财报页面 · 含窗口文字",
        panelAX.testScreenshotBadgeText
    )
    check(
        "ComposePanel 能预览本次将附带的窗口文字（caption 标明来源与字数）",
        panelAX.testWindowTextSectionVisible
            && panelAX.testWindowTextPreviewText.contains("营收 42%")
            && panelAX.testWindowTextCaptionText.contains("窗口文字 · AX")
            && panelAX.testWindowTextCaptionText.contains("字"),
        "caption=\(panelAX.testWindowTextCaptionText)"
    )
    panelAX.testSendButton.performClick(nil)
    let axArgv = capturedAXReq.map { Bridge.arguments(for: $0) } ?? []
    check(
        "3.1.0 ComposePanel 发送：sidecar 含窗口上下文，argv 传 --appshot-context，发送完成后清理临时文件",
        capturedSidecarJSON?["appName"] as? String == "Google Chrome"
            && capturedSidecarJSON?["bundleId"] as? String == "com.google.Chrome"
            && capturedSidecarJSON?["windowTitle"] as? String == "财报页面"
            && capturedSidecarJSON?["axStatus"] as? String == "ok"
            && (capturedSidecarJSON?["axText"] as? String)?.contains("营收 42%") == true
            && !sidecarPathForCheck.isEmpty
            && axArgv.contains("--appshot-context")
            && axArgv.contains(sidecarPathForCheck)
            && !FileManager.default.fileExists(atPath: sidecarPathForCheck),
        "argv=\(axArgv)"
    )

    var degradedReq: SendRequest?
    let degradedPanel = ComposePanelController(context: ComposeContext(
        sourceAppName: "Google Chrome",
        sourceAppIcon: nil,
        text: "",
        screenshot: ctxPngURL,
        screenshotKind: .window(title: "财报页面"),
        windowTitle: "财报页面",
        bots: ctxBots,
        initialBot: "主",
        notice: nil,
        restoreApp: nil,
        appshot: AppShotContext(
            appName: "Google Chrome",
            bundleId: "com.google.Chrome",
            windowTitle: "财报页面",
            axStatus: .notGranted,
            axText: ""
        )
    )) { req, completion in
        degradedReq = req
        completion(SendOutcome(code: 0, stderr: "", stdout: "", timedOut: false))
    }
    degradedPanel.prepareOffscreenForTesting()
    check(
        "3.1.0 ComposePanel AX 降级：badge 显示短标且不显示「含窗口文字」",
        degradedPanel.testScreenshotBadgeText.contains("无窗口文字")
            && degradedPanel.testScreenshotBadgeText.contains("未授权")
            && !degradedPanel.testScreenshotBadgeText.contains("含窗口文字"),
        degradedPanel.testScreenshotBadgeText
    )
    degradedPanel.testSendButton.performClick(nil)
    let degradedArgv = degradedReq.map { Bridge.arguments(for: $0) } ?? []
    check(
        "3.1.0 ComposePanel AX 降级仍发送纯截图并带 ax_not_granted sidecar",
        degradedReq?.images == [ctxPngURL.path]
            && degradedArgv.contains("--appshot-context")
            && degradedArgv.contains("--image")
    )

    // 框选替换（regionSelection）即使传入 appshot 也必须清掉，不得冒充选区上下文
    var regionReq: SendRequest?
    let regionPanel = ComposePanelController(context: ComposeContext(
        sourceAppName: "Google Chrome",
        sourceAppIcon: nil,
        text: "选区文字",
        screenshot: ctxPngURL,
        screenshotKind: .regionSelection,
        windowTitle: "财报页面",
        bots: ctxBots,
        initialBot: "主",
        notice: nil,
        restoreApp: nil,
        appshot: axAppshot
    )) { req, completion in
        regionReq = req
        completion(SendOutcome(code: 0, stderr: "", stdout: "", timedOut: false))
    }
    regionPanel.prepareOffscreenForTesting()
    regionPanel.testSendButton.performClick(nil)
    check(
        "3.1.0 ComposePanel regionSelection 不带原窗口 AX 上下文（badge 与请求均清空）",
        !regionPanel.testScreenshotBadgeText.contains("含窗口文字")
            && regionReq?.appshotContextPath == ""
            && !(regionReq.map { Bridge.arguments(for: $0) } ?? []).contains("--appshot-context"),
        "badge=\(regionPanel.testScreenshotBadgeText) path=\(regionReq?.appshotContextPath ?? "nil")"
    )

    // 一键移除窗口文字（只发截图）：预览隐藏、badge 同步、payload 不带 sidecar 且仍带截图
    var removeTextReq: SendRequest?
    let removeTextPanel = ComposePanelController(context: ComposeContext(
        sourceAppName: "Google Chrome",
        sourceAppIcon: nil,
        text: "",
        screenshot: ctxPngURL,
        screenshotKind: .window(title: "财报页面"),
        windowTitle: "财报页面",
        bots: ctxBots,
        initialBot: "主",
        notice: nil,
        restoreApp: nil,
        appshot: axAppshot
    )) { req, completion in
        removeTextReq = req
        completion(SendOutcome(code: 0, stderr: "", stdout: "", timedOut: false))
    }
    removeTextPanel.prepareOffscreenForTesting()
    check(
        "移除窗口文字按钮初始可见，预览显示将附带的窗口文字",
        removeTextPanel.testWindowTextPreviewText.contains("营收 42%")
            && !removeTextPanel.testRemoveWindowTextButton.isHidden
    )
    removeTextPanel.testRemoveWindowTextButton.performClick(nil)
    check(
        "点击移除窗口文字：预览隐藏、badge 不再标含窗口文字、截图仍保留",
        !removeTextPanel.testWindowTextSectionVisible
            && removeTextPanel.testCurrentScreenshotURL == ctxPngURL
            && !removeTextPanel.testScreenshotBadgeText.contains("含窗口文字"),
        "badge=\(removeTextPanel.testScreenshotBadgeText)"
    )
    removeTextPanel.testInstructionTextView.string = "只看图"
    removeTextPanel.testSendButton.performClick(nil)
    check(
        "移除窗口文字后发送：只带截图、不带 --appshot-context，与面板状态一致",
        removeTextReq?.images == [ctxPngURL.path]
            && removeTextReq?.appshotContextPath == ""
            && !(removeTextReq.map { Bridge.arguments(for: $0) } ?? []).contains("--appshot-context"),
        "argv=\(removeTextReq.map { Bridge.arguments(for: $0) } ?? [])"
    )

    // 可选视觉模型补充：后台回调后更新预览与 source，来源标注为 AX + 视觉模型
    var visionCapturedReq: SendRequest?
    var visionSidecar: [String: Any]?
    let visionPanel = ComposePanelController(context: ComposeContext(
        sourceAppName: "Google Chrome",
        sourceAppIcon: nil,
        text: "",
        screenshot: ctxPngURL,
        screenshotKind: .window(title: "财报页面"),
        windowTitle: "财报页面",
        bots: ctxBots,
        initialBot: "主",
        notice: nil,
        restoreApp: nil,
        appshot: axAppshot,
        visionEnricher: { _, _, completion in
            completion(WindowVisionResult(
                text: "营收 42%\n视觉模型新增行",
                model: "test-vision",
                elapsedMs: 1,
                error: "",
                timedOut: false,
                promptTokens: 10,
                completionTokens: 5,
                costUSD: 0
            ))
        }
    )) { req, completion in
        visionCapturedReq = req
        if let data = FileManager.default.contents(atPath: req.appshotContextPath),
           let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            visionSidecar = obj
        }
        completion(SendOutcome(code: 0, stderr: "", stdout: "", timedOut: false))
    }
    visionPanel.prepareOffscreenForTesting()
    waitUntil {
        visionPanel.testWindowTextPreviewText.contains("视觉模型新增行")
            && visionPanel.testWindowTextCaptionText.contains("AX + 视觉模型")
            && visionPanel.testScreenshotBadgeText.contains("含窗口文字（AX + 视觉模型）")
    }
    check(
        "可选视觉模型后台补充：预览与来源更新为 AX + 视觉模型，新增行合并去重",
        visionPanel.testWindowTextPreviewText.contains("视觉模型新增行")
            && visionPanel.testWindowTextCaptionText.contains("AX + 视觉模型")
            && visionPanel.testScreenshotBadgeText.contains("含窗口文字（AX + 视觉模型）"),
        "caption=\(visionPanel.testWindowTextCaptionText) badge=\(visionPanel.testScreenshotBadgeText)"
    )
    visionPanel.testSendButton.performClick(nil)
    check(
        "视觉模型补充进入 sidecar windowTextSource=ax+vision",
        visionSidecar?["windowTextSource"] as? String == "ax+vision"
            && (visionSidecar?["axText"] as? String)?.contains("视觉模型新增行") == true,
        "source=\(String(describing: visionSidecar?["windowTextSource"]))"
    )

    // 视觉模型慢/超时不阻塞发送：callback 未返回也能立刻发送原始 AX 文本
    var slowVisionReq: SendRequest?
    let slowVisionPanel = ComposePanelController(context: ComposeContext(
        sourceAppName: "Google Chrome",
        sourceAppIcon: nil,
        text: "",
        screenshot: ctxPngURL,
        screenshotKind: .window(title: "财报页面"),
        windowTitle: "财报页面",
        bots: ctxBots,
        initialBot: "主",
        notice: nil,
        restoreApp: nil,
        appshot: axAppshot,
        visionEnricher: { _, _, _ in
            // 故意不回调：模拟网关慢/超时
        }
    )) { req, completion in
        slowVisionReq = req
        completion(SendOutcome(code: 0, stderr: "", stdout: "", timedOut: false))
    }
    slowVisionPanel.prepareOffscreenForTesting()
    slowVisionPanel.testInstructionTextView.string = "立即发送"
    slowVisionPanel.testSendButton.performClick(nil)
    check(
        "视觉模型未返回时不阻塞发送：payload 仍带 AX 文本",
        slowVisionReq?.appshotContextPath.isEmpty == false
            && !(slowVisionReq.map { Bridge.arguments(for: $0) } ?? []).isEmpty,
        "path=\(slowVisionReq?.appshotContextPath ?? "nil")"
    )

    // 移除截图后既无 AX 上下文也不再显示「含窗口文字」；框选草稿保留原 appshot 供 Esc 取消恢复
    var removedReq: SendRequest?
    var draftWithAX: ComposeDraftSnapshot?
    let removePanel = ComposePanelController(context: ComposeContext(
        sourceAppName: "Google Chrome",
        sourceAppIcon: nil,
        text: "",
        screenshot: ctxPngURL,
        screenshotKind: .window(title: "财报页面"),
        windowTitle: "财报页面",
        bots: ctxBots,
        initialBot: "主",
        notice: nil,
        restoreApp: nil,
        appshot: axAppshot
    )) { req, completion in
        removedReq = req
        completion(SendOutcome(code: 0, stderr: "", stdout: "", timedOut: false))
    }
    removePanel.onRequestRegionCapture = { draft in draftWithAX = draft }
    removePanel.prepareOffscreenForTesting()
    removePanel.testRegionCaptureButton.performClick(nil)
    check(
        "3.1.0 ComposePanel 点击框选：草稿快照保留原 AppShot 上下文供 Esc 取消恢复",
        draftWithAX?.oldAppshot == axAppshot && draftWithAX?.oldScreenshot == ctxPngURL
    )
    check(
        "移除截图前窗口文字预览可见，移除后预览一并隐藏",
        removePanel.testWindowTextSectionVisible
    )
    removePanel.testRemoveScreenshotButton.performClick(nil)
    check("移除截图后窗口文字预览隐藏", !removePanel.testWindowTextSectionVisible)
    removePanel.testInstructionTextView.string = "只发指令"
    removePanel.testSendButton.performClick(nil)
    check(
        "3.1.0 ComposePanel 移除截图：清掉 AX 上下文，badge 为未附截图，发送不带 --appshot-context",
        removePanel.testScreenshotBadgeText == "未附截图"
            && removedReq?.images.isEmpty == true
            && removedReq?.appshotContextPath == ""
            && !(removedReq.map { Bridge.arguments(for: $0) } ?? []).contains("--appshot-context")
    )

    // screenFallback：badge 不加 AX 短标，但发送仍带 noWindow 上下文（App 名/bundleId）
    let fallbackPanel = ComposePanelController(context: ComposeContext(
        sourceAppName: "Finder",
        sourceAppIcon: nil,
        text: "",
        screenshot: ctxPngURL,
        screenshotKind: .screenFallback,
        windowTitle: "",
        bots: ctxBots,
        initialBot: "主",
        notice: nil,
        restoreApp: nil,
        appshot: AppShotContext(appName: "Finder", bundleId: "com.apple.finder", windowTitle: "", axStatus: .noWindow, axText: "")
    ))
    fallbackPanel.prepareOffscreenForTesting()
    check(
        "3.1.0 ComposePanel screenFallback：badge 保持全屏回退提示，不误标含窗口文字",
        fallbackPanel.testScreenshotBadgeText == "窗口截图 · Finder（全屏回退）",
        fallbackPanel.testScreenshotBadgeText
    )

    // Chromium/Electron AX 访问开关：两个属性都会尝试，单个失败静默忽略
    var attemptedAXAttributes: [String] = []
    let enableResults = AXAccessibilityEnabler.enable(element: "app-element") { _, attribute in
        attemptedAXAttributes.append(attribute)
        return attribute == "AXManualAccessibility"
    }
    check(
        "3.1.0 Chromium/Electron AX 访问：依次尝试 AXManualAccessibility 与 AXEnhancedUserInterface，失败忽略",
        AXAccessibilityEnabler.attributeNames == ["AXManualAccessibility", "AXEnhancedUserInterface"]
            && attemptedAXAttributes == ["AXManualAccessibility", "AXEnhancedUserInterface"]
            && enableResults["AXManualAccessibility"] == true
            && enableResults["AXEnhancedUserInterface"] == false
    )

    // 仅容器壳无文字 → ax_empty（不把空窗口标成 ok / 含窗口文字）
    let shellRoot = AXNode(
        role: "AXWindow",
        title: "空窗口",
        children: [
            AXNode(role: "AXGroup", children: [
                AXNode(role: "AXScrollArea", children: [
                    AXNode(role: "AXList", children: [
                        AXNode(role: "AXRow", children: [AXNode(role: "AXTable")]),
                    ]),
                ]),
            ]),
        ]
    )
    let shellFormat = AXWindowTextFormatter.format(root: shellRoot)
    let shellBackend = OffscreenAXBackend()
    shellBackend.result = .success(
        windows: [AXWindowSnapshot(title: "目标窗口", bounds: sampleTarget.windowBounds, root: shellRoot)],
        focused: nil
    )
    let shellRes = AXWindowTextCollector.collect(target: sampleTarget, backend: shellBackend)
    check(
        "3.1.0 仅容器无文字：格式化 contentNodeCount == 0，采集器返回 ax_empty 且文本清空",
        shellFormat.contentNodeCount == 0
            && shellRes.status == .empty
            && shellRes.text.isEmpty,
        "status=\(shellRes.status.rawValue) content=\(shellFormat.contentNodeCount)"
    )

    // AXSecureTextField：值不读/不输出（含真实 AppKit 密码框 role=AXTextField + subrole=AXSecureTextField）
    let secureRoot = AXNode(
        role: "AXWindow",
        title: "登录",
        children: [
            AXNode(role: "AXTextField", value: "visible-user"),
            AXNode(role: "AXSecureTextField", value: "hunter2"),
            AXNode(role: "AXTextField", subrole: "AXSecureTextField", value: "real-secret"),
        ]
    )
    let secureFormatted = AXWindowTextFormatter.format(root: secureRoot)
    check(
        "3.1.0 AXSecureTextField：安全字段值被清空，不进入文本树，普通输入框仍保留",
        !secureFormatted.text.contains("hunter2")
            && !secureFormatted.text.contains("real-secret")
            && secureFormatted.text.contains("visible-user")
            && secureFormatted.text.contains("（密码输入框，已脱敏）")
            && AXSecureFieldPolicy.shouldSkipValueRead(role: "AXSecureTextField")
            && AXSecureFieldPolicy.shouldSkipValueRead(role: "AXTextField", subrole: "AXSecureTextField")
            && !AXSecureFieldPolicy.shouldSkipValueRead(role: "AXTextField")
            && AXSecureFieldPolicy.sanitizedValue(role: "AXSecureTextField", value: "secret") == ""
            && AXSecureFieldPolicy.sanitizedValue(role: "AXTextField", subrole: "AXSecureTextField", value: "secret") == ""
            && AXSecureFieldPolicy.sanitizedValue(role: "AXTextField", value: "ok") == "ok"
    )

    // AX + OCR 合并去重、来源标注、预算耗尽尾注
    let mergedOCR = WindowTextMerger.merge(
        axText: "项目\n营收 42%",
        ocrText: "项目\n营收 42%\n截图新增 99%\nNOISE-XYZ"
    )
    check(
        "AX+OCR 合并：重复行只保留一份，OCR 补充附 [OCR 补充] 并标注来源 ax+ocr",
        mergedOCR.source == "ax+ocr"
            && mergedOCR.addedLineCount == 2
            && mergedOCR.text.contains("[OCR 补充]")
            && mergedOCR.text.contains("截图新增 99%")
            && mergedOCR.text.components(separatedBy: "项目").count - 1 == 1,
        "source=\(mergedOCR.source) added=\(mergedOCR.addedLineCount)"
    )
    let mergedVision = WindowTextMerger.merge(axText: "正文", ocrText: "正文\nOCR补充", visionText: "正文\n视觉补充")
    check(
        "AX+OCR+视觉模型合并：来源 ax+ocr+vision，两路补充均保留",
        mergedVision.source == "ax+ocr+vision"
            && mergedVision.text.contains("[OCR 补充]")
            && mergedVision.text.contains("[视觉模型补充]")
            && mergedVision.text.contains("视觉补充")
    )
    let ocrFallback = AppShotCapturer.resolveWindowText(
        ax: AXCaptureResult(status: .notGranted, text: ""),
        ocr: WindowOCRResult(text: "OCR 兜底正文", elapsedMs: 12, timedOut: false, error: "")
    )
    check(
        "AX 不可用时显式降级为 OCR 文本并保留来源 ocr（不静默丢）",
        ocrFallback.source == "ocr"
            && ocrFallback.result.text == "OCR 兜底正文"
            && ocrFallback.result.status == .notGranted
    )
    let noteRes = AXWindowTextFormatter.format(
        root: AXNode(role: "AXWindow", children: [AXNode(role: "AXStaticText", value: "部分正文")]),
        trailingNote: "…（AX 遍历达到时间预算，还有 3 个分支未读取）"
    )
    check(
        "AX 预算耗尽尾注带剩余分支数，且不设固定深度截断",
        noteRes.text.contains("部分正文")
            && noteRes.text.contains("还有 3 个分支未读取")
            && noteRes.truncated
    )

    // 真实本机 Vision OCR：离线识别合成文字图（无新权限）
    let ocrImage = NSImage(size: NSSize(width: 520, height: 120))
    ocrImage.lockFocus()
    NSColor.white.setFill()
    NSRect(x: 0, y: 0, width: 520, height: 120).fill()
    let ocrAttrs: [NSAttributedString.Key: Any] = [
        .font: NSFont.systemFont(ofSize: 32, weight: .medium),
        .foregroundColor: NSColor.black,
    ]
    ("A2ORCA 2026 WINDOW" as NSString).draw(at: NSPoint(x: 24, y: 40), withAttributes: ocrAttrs)
    ocrImage.unlockFocus()
    let ocrPngURL = v22TmpDir.appendingPathComponent("ocr-synthetic.png")
    if let tiff = ocrImage.tiffRepresentation,
       let rep = NSBitmapImageRep(data: tiff),
       let png = rep.representation(using: .png, properties: [:]) {
        try? png.write(to: ocrPngURL)
    }
    let ocrReal = WindowOCR.recognize(imageURL: ocrPngURL)
    check(
        "本机 Vision OCR 离线识别合成文字图（A2ORCA / 2026）",
        ocrReal.text.uppercased().contains("2026")
            && ocrReal.text.uppercased().replacingOccurrences(of: " ", with: "").contains("A2ORCA")
            && !ocrReal.timedOut,
        "text=\(ocrReal.text.prefix(80))"
    )
}

print("")

// =========================================================================
// [7] A2Orca 2.3.1：强制激活策略 / 五场景自动聚焦指令框 / 移除截图→框选取消保留按钮
// =========================================================================
print("[7] 2.3.1 强制跨应用激活 / 五场景自动聚焦指令框 / 移图框选取消边缘修复")

do {
    check("AppActivation 采用强制跨应用激活策略（.ignoringOtherApps，避免 macOS 14+ 协作式激活被忽略）",
          AppActivation.mode == .ignoringOtherApps)

    let pngBase64 = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg=="
    let focusPngURL = v22TmpDir.appendingPathComponent("focus-test.png")
    if let pngData = Data(base64Encoded: pngBase64) {
        try? pngData.write(to: focusPngURL)
    }
    let bots = [
        BotInfo(name: "主", directory: v22TmpDir.appendingPathComponent("fb1")),
        BotInfo(name: "开发", directory: v22TmpDir.appendingPathComponent("fb2")),
    ]

    let scenarios: [(label: String, text: String, shot: URL?, instruction: String, keepHeader: Bool, hasContentField: Bool)] = [
        ("仅 AppShot", "", focusPngURL, "", false, false),
        ("AppShot + 选中文字", "被强调的一段文字", focusPngURL, "", false, true),
        ("仅选中文字", "纯选字内容", nil, "", false, true),
        ("手动打开（无图无字）", "", nil, "", false, false),
        ("框选返回（带指令草稿）", "保留的选字", focusPngURL, "已有指令草稿", false, true),
    ]

    for s in scenarios {
        let ctx = ComposeContext(
            sourceAppName: "Cursor",
            sourceAppIcon: nil,
            text: s.text,
            screenshot: s.shot,
            screenshotKind: s.shot == nil ? .regionSelection : .window(title: "Editor"),
            windowTitle: s.shot == nil ? "" : "Editor",
            initialInstruction: s.instruction,
            keepScreenshotHeaderWhenEmpty: s.keepHeader,
            bots: bots,
            initialBot: "主",
            notice: nil,
            restoreApp: nil
        )
        let ctrl = ComposePanelController(context: ctx)
        ctrl.prepareOffscreenForTesting()
        let panel = ctrl.testPanel
        let instr = ctrl.testInstructionTextView

        check("[\(s.label)] becomesKeyOnlyIfNeeded == false 且 initialFirstResponder 为指令输入框",
              !panel.becomesKeyOnlyIfNeeded && panel.initialFirstResponder === instr)

        // 模拟激活前焦点意外落在非指令控件（例如发送按钮），触发首次 windowDidBecomeKey 必须拉回指令输入框且光标在末尾
        _ = panel.makeFirstResponder(ctrl.testSendButton)
        ctrl.windowDidBecomeKey(Notification(name: NSWindow.didBecomeKeyNotification, object: panel))
        let expectedEnd = (s.instruction as NSString).length
        check("[\(s.label)] 首次 windowDidBecomeKey 后自动聚焦指令框且光标在末尾",
              panel.firstResponder === instr
                && instr.selectedRange().location == expectedEnd
                && instr.selectedRange().length == 0,
              "fr=\(String(describing: panel.firstResponder)) range=\(instr.selectedRange()) expected=\(expectedEnd)")

        // 若内容框可见，用户主动切到内容框编辑后，再次 windowDidBecomeKey 绝不强行抢回焦点
        if s.hasContentField {
            _ = panel.makeFirstResponder(ctrl.testContentTextView)
            ctrl.windowDidBecomeKey(Notification(name: NSWindow.didBecomeKeyNotification, object: panel))
            check("[\(s.label)] 用户主动点进选中文字框后，再次 windowDidBecomeKey 不抢回焦点",
                  panel.firstResponder === ctrl.testContentTextView)
        }
    }

    // 边缘修复：点「×」移除截图 → 点「框选」→ 在遮罩中按 Esc 取消返回面板，仍保留「未附截图」与「框选」按钮且聚焦指令框
    let edgePngURL = v22TmpDir.appendingPathComponent("edge-remove.png")
    if let pngData = Data(base64Encoded: pngBase64) {
        try? pngData.write(to: edgePngURL)
    }
    var capturedDraft: ComposeDraftSnapshot?
    let edgePanel1 = ComposePanelController(context: ComposeContext(
        sourceAppName: "Safari",
        sourceAppIcon: nil,
        text: "保留文字",
        screenshot: edgePngURL,
        screenshotKind: .window(title: "Doc"),
        windowTitle: "Doc",
        initialInstruction: "保留指令",
        bots: bots,
        initialBot: "主",
        notice: nil,
        restoreApp: nil
    ))
    edgePanel1.onRequestRegionCapture = { draft in capturedDraft = draft }
    edgePanel1.prepareOffscreenForTesting()
    _ = edgePanel1.testPanel.makeFirstResponder(edgePanel1.testContentTextView)
    edgePanel1.testRemoveScreenshotButton.performClick(nil)
    check("点「×」移除截图后光标顺手回到指令输入框",
          edgePanel1.testPanel.firstResponder === edgePanel1.testInstructionTextView)

    edgePanel1.testRegionCaptureButton.performClick(nil)
    check("移除截图后再点「框选」：draft 记下 oldScreenshot == nil 且 keepScreenshotHeaderWhenEmpty == true",
          capturedDraft?.oldScreenshot == nil && capturedDraft?.keepScreenshotHeaderWhenEmpty == true)

    // 模拟遮罩 Esc 取消后重建面板
    let edgePanel2 = ComposePanelController(context: ComposeContext(
        sourceAppName: "Safari",
        sourceAppIcon: nil,
        text: capturedDraft?.text ?? "",
        screenshot: capturedDraft?.oldScreenshot,
        screenshotKind: capturedDraft?.oldScreenshotKind ?? .regionSelection,
        windowTitle: capturedDraft?.oldWindowTitle ?? "",
        initialInstruction: capturedDraft?.instruction ?? "",
        keepScreenshotHeaderWhenEmpty: capturedDraft?.keepScreenshotHeaderWhenEmpty ?? false,
        bots: bots,
        initialBot: capturedDraft?.selectedBot ?? "主",
        notice: nil,
        restoreApp: nil
    ))
    edgePanel2.prepareOffscreenForTesting()
    check("移除截图→点框选→Esc 取消返回后：仍显示「未附截图」与「框选」按钮，隐藏缩略图与×按钮，且保留指令并聚焦指令框",
          edgePanel2.testScreenshotSectionVisible
            && !edgePanel2.testScreenshotPreviewVisible
            && !edgePanel2.testRemoveScreenshotButtonVisible
            && edgePanel2.testScreenshotBadgeText == "未附截图"
            && edgePanel2.testRegionCaptureButtonVisible
            && edgePanel2.testInstructionTextView.string == "保留指令"
            && edgePanel2.testPanel.initialFirstResponder === edgePanel2.testInstructionTextView)
    check("ComposePanel 有图时「框选」按钮 toolTip 说明替换，无图（移除后及移图框选取消返回）时为「框选局部区域截图」",
          edgePanel1.testRegionCaptureButton.toolTip == "框选局部区域截图"
            && edgePanel2.testRegionCaptureButton.toolTip == "框选局部区域截图",
          "p1=\(edgePanel1.testRegionCaptureButton.toolTip ?? "nil") p2=\(edgePanel2.testRegionCaptureButton.toolTip ?? "nil")")

    // 2.3.2：控制台主窗口彻底移除「菜单栏图标被挤到屏幕外了」红色横幅
    func collectAllLabels(in view: NSView?) -> [String] {
        guard let view else { return [] }
        var out: [String] = []
        if let tf = view as? NSTextField { out.append(tf.stringValue) }
        for child in view.subviews { out.append(contentsOf: collectAllLabels(in: child)) }
        return out
    }
    let cleanDash = DashboardWindowController(
        historyStore: HistoryStore(directory: v22TmpDir.appendingPathComponent("dash-232/outbox")),
        launchAgentManager: LaunchAgentManager(agentsDirectory: v22TmpDir.appendingPathComponent("dash-232/LaunchAgents")),
        configURL: v22TmpDir.appendingPathComponent("dash-232/config.json"),
        botsProvider: { bots },
        accessibilityProvider: { true },
        screenCaptureProvider: { true },
        sweepHandler: { completion in
            completion(SendOutcome(code: 0, stderr: "", stdout: "", timedOut: false))
        },
        historyLoadQueue: nil
    )
    cleanDash.prepareOffscreenForTesting()
    let allDashLabels = collectAllLabels(in: cleanDash.window?.contentView)
    check("2.3.2 控制台主窗口不包含「菜单栏图标被挤到屏幕外了」红色横幅",
          !allDashLabels.contains(where: { $0.contains("被挤到屏幕外") || $0.contains("菜单栏图标被挤") }),
          "matched=\(allDashLabels.filter { $0.contains("被挤") })")
}

print("")

// =========================================================================
// [7] A2Orca 3.0.0：HelperStatusStore / 纯 CLI 协议（严禁 CLI 自调 TCC）/ 分布式通知热更新
// =========================================================================
print("[7] 3.0.0 HelperStatusStore、Helper CLI 协议与分布式通知热更新")

do {
    let cliTmpDir = v22TmpDir.appendingPathComponent("cli-300")
    let cliAgentsDir = cliTmpDir.appendingPathComponent("LaunchAgents")
    let cliConfigURL = cliTmpDir.appendingPathComponent("config.json")
    let cliStatusURL = cliTmpDir.appendingPathComponent("helper-status.json")
    try? fm.createDirectory(at: cliTmpDir, withIntermediateDirectories: true)
    try? #"{"targetBot":"开发","entryChats":{"开发":"chat-dev"}}"#.write(to: cliConfigURL, atomically: true, encoding: .utf8)

    let cliSuite = "com.onorca.entry.test.cli300.\(ProcessInfo.processInfo.processIdentifier).\(UUID().uuidString)"
    let cliDefaults = UserDefaults(suiteName: cliSuite)!
    cliDefaults.removePersistentDomain(forName: cliSuite)
    defer { cliDefaults.removePersistentDomain(forName: cliSuite) }

    // 7.1 解析命令行参数与环境变量注入（含 --status-file / A2ORCA_HELPER_STATUS_PATH）
    let parsedStatus = HelperCLI.parse(
        arguments: [
            "A2Orca", "--status-json",
            "--defaults-suite", cliSuite,
            "--config-path", cliConfigURL.path,
            "--launch-agent-dir", cliAgentsDir.path,
            "--status-file", cliStatusURL.path,
        ]
    )
    check(
        "HelperCLI.parse 正确解析 --status-json 与隔离路径参数（含 --status-file）",
        parsedStatus?.command == .statusJSON
            && parsedStatus?.options.defaultsSuite == cliSuite
            && parsedStatus?.options.configPath == cliConfigURL.path
            && parsedStatus?.options.launchAgentDir == cliAgentsDir.path
            && parsedStatus?.options.statusFilePath == cliStatusURL.path
    )
    let parsedSet = HelperCLI.parse(
        arguments: ["A2Orca", "--set-pref", "autoAppShot", "false"],
        env: [
            "A2ORCA_DEFAULTS_SUITE": cliSuite,
            "A2ORCA_LAUNCH_AGENT_DIR": cliAgentsDir.path,
            "A2ORCA_HELPER_STATUS_PATH": cliStatusURL.path,
        ]
    )
    check(
        "HelperCLI.parse 支持环境变量注入 A2ORCA_DEFAULTS_SUITE / A2ORCA_LAUNCH_AGENT_DIR / A2ORCA_HELPER_STATUS_PATH",
        parsedSet?.command == .setPref(keyRaw: "autoAppShot", valueRaw: "false")
            && parsedSet?.options.defaultsSuite == cliSuite
            && parsedSet?.options.launchAgentDir == cliAgentsDir.path
            && parsedSet?.options.statusFilePath == cliStatusURL.path
    )
    check(
        "HelperCLI.parse 普通启动参数返回 nil（不拦截 GUI 启动）",
        HelperCLI.parse(arguments: ["A2Orca", "--background"]) == nil
    )

    // 7.2 HelperStatusStore 原子落盘、读取、removeIfOwned（仅删自身 PID）与 --status-json 真实权限边界
    var notifications: [(name: String, object: String?)] = []
    var privacyOpened: [Bool] = []
    var runningPids: [Int32] = [1001, 2002]
    var virtualNow = Date(timeIntervalSince1970: 1_797_300_000)
    let deps = HelperCLIDependencies(
        versionProvider: { "3.0.0" },
        bundleIdentifierProvider: { "com.onorca.entry" },
        runningPidsProvider: { _ in runningPids },
        nowProvider: { virtualNow },
        postDistributedNotification: { name, obj in notifications.append((name, obj)) },
        openPrivacyPane: { privacyOpened.append($0) }
    )
    let isoOptions = HelperCLIOptions(
        defaultsSuite: cliSuite,
        configPath: cliConfigURL.path,
        launchAgentDir: cliAgentsDir.path,
        statusFilePath: cliStatusURL.path
    )

    // 7.2a 状态文件缺失：即便 Helper 在跑，权限字段必须是 null（绝不自调 TCC）
    let stMissing = HelperCLI.execute(command: .statusJSON, options: isoOptions, dependencies: deps)
    let missingObj = (try? JSONSerialization.jsonObject(with: Data(stMissing.stdout.utf8))) as? [String: Any]
    check(
        "--status-json 状态文件缺失时输出 accessibilityTrusted=null 与 screenCaptureGranted=null",
        stMissing.exitCode == 0
            && (missingObj?["helperRunning"] as? Bool) == true
            && (missingObj?["accessibilityTrusted"] is NSNull)
            && (missingObj?["screenCaptureGranted"] is NSNull),
        stMissing.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    )

    // 7.2b Helper 本体落盘（PID 匹配 + 未过期）：如实输出真实布尔值
    try? HelperStatusStore.writeLiveSnapshot(
        pid: 1001,
        version: "3.0.0",
        bundleIdentifier: "com.onorca.entry",
        accessibilityTrusted: true,
        screenCaptureGranted: false,
        now: virtualNow,
        to: cliStatusURL
    )
    let stRes = HelperCLI.execute(command: .statusJSON, options: isoOptions, dependencies: deps)
    let stLine = stRes.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    let stObj = (try? JSONSerialization.jsonObject(with: Data(stLine.utf8))) as? [String: Any]
    let stSet = stObj?["settings"] as? [String: Any]
    check(
        "--status-json 在存活 PID 匹配状态文件时输出真实布尔权限及完整字段",
        stRes.exitCode == 0
            && !stLine.contains("\n")
            && (stObj?["version"] as? String) == "3.0.0"
            && (stObj?["bundleIdentifier"] as? String) == "com.onorca.entry"
            && (stObj?["helperRunning"] as? Bool) == true
            && ((stObj?["helperPids"] as? [Int]) == [1001, 2002])
            && (stObj?["accessibilityTrusted"] as? Bool) == true
            && (stObj?["screenCaptureGranted"] as? Bool) == false
            && (stSet?["defaultNewChat"] as? Bool) == true
            && (stSet?["autoAppShot"] as? Bool) == true
            && (stSet?["showInDock"] as? Bool) == false
            && (stSet?["launchAtLogin"] as? Bool) == false
            && (stSet?["targetBot"] as? String) == "开发",
        stLine
    )

    // 7.2c 状态文件 PID 不在存活 helperPids 中 -> 返回 null
    runningPids = [3003]
    let stMismatch = HelperCLI.execute(command: .statusJSON, options: isoOptions, dependencies: deps)
    let mismatchObj = (try? JSONSerialization.jsonObject(with: Data(stMismatch.stdout.utf8))) as? [String: Any]
    check(
        "--status-json 状态文件 PID 不匹配存活进程时返回 null",
        stMismatch.exitCode == 0
            && (mismatchObj?["accessibilityTrusted"] is NSNull)
            && (mismatchObj?["screenCaptureGranted"] is NSNull)
    )

    // 7.2d Helper 未运行（helperPids=[]）-> 返回 null
    runningPids = []
    let stStopped = HelperCLI.execute(command: .statusJSON, options: isoOptions, dependencies: deps)
    let stoppedObj = (try? JSONSerialization.jsonObject(with: Data(stStopped.stdout.utf8))) as? [String: Any]
    check(
        "--status-json Helper 未运行时 helperRunning=false 且权限返回 null",
        stStopped.exitCode == 0
            && (stoppedObj?["helperRunning"] as? Bool) == false
            && (stoppedObj?["accessibilityTrusted"] is NSNull)
            && (stoppedObj?["screenCaptureGranted"] is NSNull)
    )

    // 7.2e 状态文件过期（>120s）-> 返回 null
    runningPids = [1001]
    virtualNow = virtualNow.addingTimeInterval(180)
    let stStale = HelperCLI.execute(command: .statusJSON, options: isoOptions, dependencies: deps)
    let staleObj = (try? JSONSerialization.jsonObject(with: Data(stStale.stdout.utf8))) as? [String: Any]
    check(
        "--status-json 状态文件过期（>120s）时返回 null",
        stStale.exitCode == 0
            && (staleObj?["accessibilityTrusted"] is NSNull)
            && (staleObj?["screenCaptureGranted"] is NSNull)
    )

    // 7.2f removeIfOwned：PID 不匹配不误删，PID 匹配准确删除
    HelperStatusStore.removeIfOwned(pid: 9999, at: cliStatusURL)
    let keptForOtherPid = fm.fileExists(atPath: cliStatusURL.path)
    HelperStatusStore.removeIfOwned(pid: 1001, at: cliStatusURL)
    let removedForOwnPid = !fm.fileExists(atPath: cliStatusURL.path)
    check(
        "HelperStatusStore.removeIfOwned 仅在 PID 匹配自身时清理状态文件",
        keptForOtherPid && removedForOwnPid
    )
    virtualNow = Date(timeIntervalSince1970: 1_797_300_000)
    runningPids = [1001, 2002]

    // 7.3 --set-pref 四项读写 + launchAtLogin 走 LaunchAgentManager + 隔离不惊动生产通知 + 非法参数拒绝
    let rNewChat = HelperCLI.execute(command: .setPref(keyRaw: "defaultNewChat", valueRaw: "false"), options: isoOptions, dependencies: deps)
    let rAppShot = HelperCLI.execute(command: .setPref(keyRaw: "autoAppShot", valueRaw: "false"), options: isoOptions, dependencies: deps)
    let rDock = HelperCLI.execute(command: .setPref(keyRaw: "showInDock", valueRaw: "true"), options: isoOptions, dependencies: deps)
    let rLaunchOn = HelperCLI.execute(command: .setPref(keyRaw: "launchAtLogin", valueRaw: "true"), options: isoOptions, dependencies: deps)
    check(
        "--set-pref 写入四项全部退出 0 且隔离模式下不广播生产 prefsChanged 通知",
        rNewChat.exitCode == 0 && rAppShot.exitCode == 0 && rDock.exitCode == 0 && rLaunchOn.exitCode == 0
            && notifications.isEmpty
    )

    let stAfter = HelperCLI.execute(command: .statusJSON, options: isoOptions, dependencies: deps)
    let afterObj = (try? JSONSerialization.jsonObject(with: Data(stAfter.stdout.utf8))) as? [String: Any]
    let afterSet = afterObj?["settings"] as? [String: Any]
    check(
        "--set-pref 持久化后 --status-json 即时反映全部 4 项新值（含 LaunchAgent plist）",
        (afterSet?["defaultNewChat"] as? Bool) == false
            && (afterSet?["autoAppShot"] as? Bool) == false
            && (afterSet?["showInDock"] as? Bool) == true
            && (afterSet?["launchAtLogin"] as? Bool) == true
            && LaunchAgentManager(agentsDirectory: cliAgentsDir).isEnabled
    )

    let rLaunchOff = HelperCLI.execute(command: .setPref(keyRaw: "launchAtLogin", valueRaw: "false"), options: isoOptions, dependencies: deps)
    check(
        "--set-pref launchAtLogin false 清理临时 LaunchAgent plist",
        rLaunchOff.exitCode == 0 && !LaunchAgentManager(agentsDirectory: cliAgentsDir).isEnabled
    )

    // 非隔离（生产默认）下广播 com.onorca.entry.prefsChanged 且携带 object: "showInDock=false"
    let prodNotifyOpts = HelperCLIOptions(
        defaultsSuite: cliSuite,
        launchAgentDir: cliAgentsDir.path,
        notifyNameOverride: A2OrcaNotification.prefsChanged
    )
    _ = HelperCLI.execute(command: .setPref(keyRaw: "showInDock", valueRaw: "false"), options: prodNotifyOpts, dependencies: deps)
    check(
        "--set-pref 持久化后发送 prefsChanged 分布式通知并携带 key=value 负载",
        notifications.count == 1
            && notifications[0].name == A2OrcaNotification.prefsChanged
            && notifications[0].object == "showInDock=false"
    )

    let badKeyRes = HelperCLI.execute(command: .setPref(keyRaw: "invalidPref", valueRaw: "true"), options: isoOptions, dependencies: deps)
    let badValRes = HelperCLI.execute(command: .setPref(keyRaw: "showInDock", valueRaw: "1"), options: isoOptions, dependencies: deps)
    let missingValRes = HelperCLI.execute(command: .setPref(keyRaw: "showInDock", valueRaw: nil), options: isoOptions, dependencies: deps)
    check(
        "--set-pref 非法 key / 非法布尔值 / 缺参数均返回非 0 退出码并写 stderr",
        badKeyRes.exitCode != 0 && !badKeyRes.stderr.isEmpty
            && badValRes.exitCode != 0 && !badValRes.stderr.isEmpty
            && missingValRes.exitCode != 0 && !missingValRes.stderr.isEmpty
    )

    // 7.4 --open-privacy 合法与非法参数（全程用 mock 闭包，绝不打开系统设置）
    let privAcc = HelperCLI.execute(command: .openPrivacy(kindRaw: "accessibility"), dependencies: deps)
    let privScr = HelperCLI.execute(command: .openPrivacy(kindRaw: "screen"), dependencies: deps)
    let privBad = HelperCLI.execute(command: .openPrivacy(kindRaw: "camera"), dependencies: deps)
    check(
        "--open-privacy accessibility/screen 调用对应面板，非法参数返回非 0",
        privAcc.exitCode == 0 && privScr.exitCode == 0 && privBad.exitCode != 0 && privacyOpened == [true, false]
    )

    // 7.5 --trigger compose/shot：运行中发对应通知，未运行报清晰错误非 0，非法参数非 0
    notifications.removeAll()
    let trigCompose = HelperCLI.execute(command: .trigger(kindRaw: "compose"), dependencies: deps)
    let trigShot = HelperCLI.execute(command: .trigger(kindRaw: "shot"), dependencies: deps)
    let trigBad = HelperCLI.execute(command: .trigger(kindRaw: "unknown"), dependencies: deps)
    runningPids = []
    let trigStopped = HelperCLI.execute(command: .trigger(kindRaw: "compose"), dependencies: deps)
    check(
        "--trigger compose/shot 运行中发通知，未运行清晰报错非 0，非法动作非 0",
        trigCompose.exitCode == 0
            && trigShot.exitCode == 0
            && notifications.map(\.name) == [A2OrcaNotification.triggerCompose, A2OrcaNotification.triggerShot]
            && trigBad.exitCode != 0
            && trigStopped.exitCode != 0
            && trigStopped.stderr.contains("未运行")
    )

    // 7.6 真实 DistributedNotificationCenter 热更新验证：通知携带 object: "showInDock=true" 时直接写入本进程 UserDefaults，消除缓存延迟
    let testNotifyName = "com.onorca.entry.test.hotreload.\(ProcessInfo.processInfo.processIdentifier).\(UUID().uuidString)"
    cliDefaults.set(false, forKey: "showInDock")
    cliDefaults.synchronize()
    var observedShowInDock: [Bool] = []
    let observer = HelperPrefsSyncObserver(
        notificationName: testNotifyName,
        defaultsProvider: { cliDefaults },
        onPrefsChanged: { showInDock in
            observedShowInDock.append(showInDock)
        }
    )
    // 不提前改 cliDefaults，直接通过分布式通知 object="showInDock=true" 驱动主线程同步写入并生效
    DistributedNotificationCenter.default().postNotificationName(
        Notification.Name(testNotifyName),
        object: "showInDock=true",
        userInfo: nil,
        deliverImmediately: true
    )
    let syncDeadline = Date().addingTimeInterval(1.0)
    while observedShowInDock.isEmpty && Date() < syncDeadline {
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
    }
    observer.stop()
    check(
        "HelperPrefsSyncObserver 收到携带 key=value 负载的分布式通知后立即写入并热刷新 showInDock == true（无跨进程缓存延迟）",
        observedShowInDock == [true] && cliDefaults.bool(forKey: "showInDock") == true,
        "observed=\(observedShowInDock) stored=\(cliDefaults.bool(forKey: "showInDock"))"
    )
}


// 5.2b BotCatalog 与 bridge/Orca 插件统一的 Bot 枚举：过滤 paused/group-bot/无名/同名，按名称码点排序
do {
    let enumRoot = v22TmpDir.appendingPathComponent("bot-enum")
    func writeEnumBot(_ dirName: String, _ payload: [String: Any]) {
        let dir = enumRoot.appendingPathComponent(dirName)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        if let data = try? JSONSerialization.data(withJSONObject: payload) {
            try? data.write(to: dir.appendingPathComponent("bot.json"))
        }
    }
    writeEnumBot("bot-000", ["name": "主", "agent": "pi", "paused": true])
    writeEnumBot("bot-001", ["name": "AAA元暂停", "agent": "pi", "meta": ["paused": true]])
    writeEnumBot("group-bot-001", ["name": "AAA群聊", "agent": "pi"])
    writeEnumBot("bot-00", ["name": "翻译", "agent": "pi"])
    writeEnumBot("bot-50", ["name": "翻译", "agent": "pi"])
    writeEnumBot("bot-99", ["name": "助理", "agent": "pi"])
    writeEnumBot("bot-03", ["name": "  ", "agent": "pi"])

    let loaded = BotCatalog.load(env: ["A2ORCA_BOTS_DIR": enumRoot.path])
    check(
        "BotCatalog 枚举：跳过 paused/meta.paused/group-bot/无名/同名，按名称码点排序（目录顺序相反）",
        loaded.map(\.name) == ["助理", "翻译"]
            && loaded.first?.directory.lastPathComponent == "bot-99"
            && loaded.last?.directory.lastPathComponent == "bot-00",
        "names=\(loaded.map(\.name)) dirs=\(loaded.map { $0.directory.lastPathComponent })"
    )
    check(
        "BotCatalog 枚举后默认 Bot 与 bridge/插件一致为「助理」，App 面板自动路由也发「助理」",
        BotCatalog.resolveDefaultBot(bots: loaded, configured: nil) == "助理"
            && ComposePanelController.autoRouteBot(bots: loaded, configured: nil) == "助理"
    )
}


// 5.2c BotCatalog 边界与 bridge/插件对齐：paused-only、ECMAScript trim、规范等价不同名、chflags hidden
do {
    func makeEnumDir(_ relativePath: String) -> URL {
        let dir = v22TmpDir.appendingPathComponent(relativePath)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
    func writeRawBot(_ dir: URL, json: String) {
        try? json.write(to: dir.appendingPathComponent("bot.json"), atomically: true, encoding: .utf8)
    }
    func loadNames(_ root: URL) -> [String] {
        BotCatalog.load(env: ["A2ORCA_BOTS_DIR": root.path]).map(\.name)
    }

    // paused-only：过滤后为空，不回退「主」或旧默认
    let pausedRoot = v22TmpDir.appendingPathComponent("bot-enum-paused-only")
    writeRawBot(makeEnumDir("bot-enum-paused-only/bot-000"), json: #"{"name":"主","paused":true}"#)
    writeRawBot(makeEnumDir("bot-enum-paused-only/group-bot-001"), json: #"{"name":"群聊"}"#)
    let pausedBots = BotCatalog.load(env: ["A2ORCA_BOTS_DIR": pausedRoot.path])
    check(
        "BotCatalog paused-only 目录返回空列表且默认 Bot 为空，不复活「主」",
        pausedBots.isEmpty && BotCatalog.resolveDefaultBot(bots: pausedBots, configured: nil) == "",
        "names=\(pausedBots.map(\.name))"
    )

    // ECMAScript trim：保留 U+200B / U+0085，只裁普通空白
    let trimRoot = v22TmpDir.appendingPathComponent("bot-enum-trim")
    writeRawBot(makeEnumDir("bot-enum-trim/bot-01"), json: #"{"name":"\u200B助理"}"#)
    writeRawBot(makeEnumDir("bot-enum-trim/bot-02"), json: #"{"name":" \t翻译\n"}"#)
    writeRawBot(makeEnumDir("bot-enum-trim/bot-03"), json: #"{"name":"\u0085助手"}"#)
    let trimNames = loadNames(trimRoot)
    check(
        "BotCatalog 名称 trim 匹配 ECMAScript trim：保留 U+200B/U+0085，普通空白裁剪",
        trimNames == ["\u{0085}助手", "\u{200B}助理", "翻译"]
            && BotCatalog.trimBotName("\u{200B}助理") == "\u{200B}助理"
            && BotCatalog.trimBotName(" \t翻译\n") == "翻译",
        "names=\(trimNames.map { $0.unicodeScalars.map { String(format: "%04X", $0.value) }.joined(separator: "-") })"
    )

    // Unicode 规范等价但标量序列不同的两个名字：必须同时保留且不 NFC 归一化
    let canonRoot = v22TmpDir.appendingPathComponent("bot-enum-canon")
    let decomposedName = "cafe\u{0301}"
    let precomposedName = "caf\u{00E9}"
    writeRawBot(makeEnumDir("bot-enum-canon/bot-a"), json: "{\"name\":\"\(decomposedName)\"}")
    writeRawBot(makeEnumDir("bot-enum-canon/bot-b"), json: "{\"name\":\"\(precomposedName)\"}")
    let canonBots = BotCatalog.load(env: ["A2ORCA_BOTS_DIR": canonRoot.path])
    check(
        "BotCatalog 同名去重按 unicodeScalars 精确比较：规范等价不同名保留为两个 Bot 且保持原始名字",
        canonBots.map(\.name) == [decomposedName, precomposedName]
            && BotCatalog.botNameScalarKey(decomposedName) != BotCatalog.botNameScalarKey(precomposedName),
        "names=\(canonBots.map(\.name))"
    )

    // 只跳过点前缀目录，不跳过 Finder chflags hidden 标记的普通目录
    let hiddenRoot = v22TmpDir.appendingPathComponent("bot-enum-hidden")
    let normalDir = makeEnumDir("bot-enum-hidden/normal-bot")
    writeRawBot(normalDir, json: #"{"name":"正常"}"#)
    let hiddenFlagDir = makeEnumDir("bot-enum-hidden/hidden-flag-bot")
    writeRawBot(hiddenFlagDir, json: #"{"name":"隐藏标记"}"#)
    writeRawBot(makeEnumDir("bot-enum-hidden/.git"), json: #"{"name":"点Git"}"#)
    writeRawBot(makeEnumDir("bot-enum-hidden/.hidden-dot"), json: #"{"name":"点隐藏"}"#)
    writeRawBot(makeEnumDir("bot-enum-hidden/group-bot-001"), json: #"{"name":"群聊"}"#)
    let chflags = Process()
    chflags.executableURL = URL(fileURLWithPath: "/usr/bin/chflags")
    chflags.arguments = ["hidden", hiddenFlagDir.path]
    try? chflags.run()
    chflags.waitUntilExit()
    let hiddenNames = loadNames(hiddenRoot)
    check(
        "BotCatalog 只跳过点前缀与 group-bot-*：chflags hidden 的普通目录仍收录",
        chflags.terminationStatus == 0 && hiddenNames == ["正常", "隐藏标记"],
        "status=\(chflags.terminationStatus) names=\(hiddenNames)"
    )
}


// 5.2d Bot 名精确匹配：NFC 配置不能命中 NFD Bot（Swift String 规范等价陷阱），Dashboard 选择不误选
do {
    let nfdName = "cafe\u{0301}"
    let nfcName = "caf\u{00E9}"
    let nfcRoot = v22TmpDir.appendingPathComponent("bot-enum-nfc")
    let nfcBotDir = nfcRoot.appendingPathComponent("bot-a")
    try? fm.createDirectory(at: nfcBotDir, withIntermediateDirectories: true)
    try? "{\"name\":\"\(nfdName)\",\"agent\":\"pi\"}".write(
        to: nfcBotDir.appendingPathComponent("bot.json"),
        atomically: true,
        encoding: .utf8
    )
    let nfcCfgDir = v22TmpDir.appendingPathComponent("bot-enum-nfc-cfg")
    try? fm.createDirectory(at: nfcCfgDir, withIntermediateDirectories: true)
    let nfcCfgURL = nfcCfgDir.appendingPathComponent("config.json")
    try? "{\"targetBot\":\"\(nfcName)\",\"entryChats\":{}}".write(
        to: nfcCfgURL,
        atomically: true,
        encoding: .utf8
    )
    let onlyNfdBots = BotCatalog.load(env: ["A2ORCA_BOTS_DIR": nfcRoot.path])
    check(
        "BotCatalog 精确匹配：唯一 Bot 为 NFD、config.targetBot 为 NFC 时解析到真实 NFD 名",
        onlyNfdBots.map(\.name) == [nfdName]
            && BotCatalog.configuredTargetBot(configURL: nfcCfgURL) == nfcName
            && BotCatalog.resolveDefaultBot(bots: onlyNfdBots, configured: nfcName) == nfdName
            && Settings.initialBot(bots: onlyNfdBots, configured: nfcName) == nfdName
            && ComposePanelController.autoRouteBot(bots: onlyNfdBots, configured: nfcName) == nfdName
            && BotCatalog.indexOfBot(named: nfcName, in: onlyNfdBots) == nil
            && BotCatalog.indexOfBot(named: nfdName, in: onlyNfdBots) == 0,
        "resolved=\(BotCatalog.resolveDefaultBot(bots: onlyNfdBots, configured: nfcName))"
    )

    // Dashboard：配置 NFC 但只有 NFD Bot 时选中真实 NFD；同时存在两个等价名时按精确码点选择，不误选另一个。
    let dashOutbox = v22TmpDir.appendingPathComponent("bot-enum-nfc-outbox")
    try? fm.createDirectory(at: dashOutbox, withIntermediateDirectories: true)
    var savedBots: [String] = []
    let dash = DashboardWindowController(
        historyStore: HistoryStore(directory: dashOutbox),
        launchAgentManager: LaunchAgentManager(agentsDirectory: v22TmpDir.appendingPathComponent("bot-enum-nfc-agents")),
        configURL: nfcCfgURL,
        botsProvider: { onlyNfdBots },
        accessibilityProvider: { true },
        screenCaptureProvider: { true },
        saveTargetBotHandler: { bot, completion in
            savedBots.append(bot)
            completion(.success(()))
        },
        retryHandler: { _, completion in
            completion(SendOutcome(code: 0, stderr: "", stdout: "", timedOut: false))
        },
        sweepHandler: { completion in
            completion(SendOutcome(code: 0, stderr: "", stdout: "", timedOut: false))
        },
        historyLoadQueue: nil
    )
    dash.prepareOffscreenForTesting()
    check(
        "Dashboard 配置 NFC 但唯一 Bot 是 NFD 时选中真实 NFD 名",
        BotCatalog.botNamesEqual(dash.testSelectedBotTitle, nfdName),
        "selected=\(dash.testSelectedBotTitle)"
    )
    dash.testSelectBot(named: nfdName)
    check(
        "Dashboard 按精确名字保存 NFD Bot（不会保存不存在的 NFC 名）",
        savedBots == [nfdName],
        "saved=\(savedBots)"
    )

    let bothRoot = v22TmpDir.appendingPathComponent("bot-enum-both")
    let nfdDir = bothRoot.appendingPathComponent("bot-a")
    let nfcDir = bothRoot.appendingPathComponent("bot-b")
    try? fm.createDirectory(at: nfdDir, withIntermediateDirectories: true)
    try? fm.createDirectory(at: nfcDir, withIntermediateDirectories: true)
    try? "{\"name\":\"\(nfdName)\",\"agent\":\"pi\"}".write(to: nfdDir.appendingPathComponent("bot.json"), atomically: true, encoding: .utf8)
    try? "{\"name\":\"\(nfcName)\",\"agent\":\"pi\"}".write(to: nfcDir.appendingPathComponent("bot.json"), atomically: true, encoding: .utf8)
    let bothBots = BotCatalog.load(env: ["A2ORCA_BOTS_DIR": bothRoot.path])
    var savedBoth: [String] = []
    let dashBoth = DashboardWindowController(
        historyStore: HistoryStore(directory: dashOutbox),
        launchAgentManager: LaunchAgentManager(agentsDirectory: v22TmpDir.appendingPathComponent("bot-enum-both-agents")),
        configURL: nfcCfgURL,
        botsProvider: { bothBots },
        accessibilityProvider: { true },
        screenCaptureProvider: { true },
        saveTargetBotHandler: { bot, completion in
            savedBoth.append(bot)
            completion(.success(()))
        },
        retryHandler: { _, completion in
            completion(SendOutcome(code: 0, stderr: "", stdout: "", timedOut: false))
        },
        sweepHandler: { completion in
            completion(SendOutcome(code: 0, stderr: "", stdout: "", timedOut: false))
        },
        historyLoadQueue: nil
    )
    dashBoth.prepareOffscreenForTesting()
    check(
        "Dashboard 同时存在 NFD/NFC 等价名时按精确码点选中 NFC 配置对应的那个 Bot",
        bothBots.map(\.name) == [nfdName, nfcName]
            && BotCatalog.botNamesEqual(dashBoth.testSelectedBotTitle, nfcName),
        "selected=\(dashBoth.testSelectedBotTitle) names=\(bothBots.map(\.name))"
    )
    dashBoth.testSelectBot(named: nfdName)
    dashBoth.testSelectBot(named: nfcName)
    check(
        "Dashboard 选择等价名时按 unicodeScalars 精确命中，不误选另一个",
        savedBoth.count == 2
            && BotCatalog.botNamesEqual(savedBoth[0], nfdName)
            && BotCatalog.botNamesEqual(savedBoth[1], nfcName)
            && BotCatalog.botNameScalarKey(savedBoth[0]) != BotCatalog.botNameScalarKey(savedBoth[1]),
        "count=\(savedBoth.count) keys=\(savedBoth.map { BotCatalog.botNameScalarKey($0) }) saved=\(savedBoth)"
    )
}


// =========================================================================
// [8] A2Orca 3.2.0：ComposePanel 重设计（无 Bot 选择器 / 路由提示 / 占位符 / 上下文卡片 / 即发即关）
// =========================================================================
print("[8] 3.2.0 ComposePanel 重设计：无 Bot 选择器 / 路由提示 / 占位符 / 即发即关")

do {
    let pngBase64 = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg=="
    let redesignPng = v22TmpDir.appendingPathComponent("redesign-320.png")
    if let pngData = Data(base64Encoded: pngBase64) { try? pngData.write(to: redesignPng) }
    let bots = [
        BotInfo(name: "主", directory: v22TmpDir.appendingPathComponent("r320-b1")),
        BotInfo(name: "开发", directory: v22TmpDir.appendingPathComponent("r320-b2")),
    ]
    var captured: SendRequest?
    let ctx = ComposeContext(
        sourceAppName: "Google Chrome",
        sourceAppIcon: nil,
        text: "第一段选中文字\n第二段选中文字",
        screenshot: redesignPng,
        screenshotKind: .window(title: "财报页面"),
        windowTitle: "财报页面",
        initialInstruction: "",
        bots: bots,
        initialBot: "开发",
        notice: nil,
        restoreApp: nil
    )
    let controller = ComposePanelController(context: ctx) { req, completion in
        captured = req
        completion(SendOutcome(code: 0, stderr: "", stdout: "", timedOut: false))
    }
    let closer = ClosingSendDelegate()
    controller.delegate = closer
    controller.prepareOffscreenForTesting()

    func collectPanelLabels(_ view: NSView?) -> [String] {
        guard let view else { return [] }
        var out: [String] = []
        if let tf = view as? NSTextField { out.append(tf.stringValue) }
        for child in view.subviews { out.append(contentsOf: collectPanelLabels(child)) }
        return out
    }
    let panelLabels = collectPanelLabels(controller.testPanel.contentView)
    check("3.2.0 面板不展示 Bot 选择器（无 NSPopUpButton、无「发给」标签、无固定「主」目标）",
          !controller.testHasBotPicker && !panelLabels.contains("发给") && !panelLabels.contains("主"),
          "hasPicker=\(controller.testHasBotPicker) labels=\(panelLabels)")
    check("3.2.1 面板展示自动路由提示（强调指令开头写 @Bot名 / @新会话）且整行宽度内完整可见",
          controller.testRoutingHintText == ComposePanelController.routingHintText
            && controller.testRoutingHintText.contains("自动路由")
            && controller.testRoutingHintText.contains("指令开头写")
            && controller.testRoutingHintText.contains("@Bot名 / @新会话")
            && controller.testRoutingHintFits
            && controller.testRoutingHintLabelWidth + 0.5 >= controller.testRoutingHintRequiredWidth,
          "text=\(controller.testRoutingHintText) labelW=\(controller.testRoutingHintLabelWidth) requiredW=\(controller.testRoutingHintRequiredWidth)")
    check("3.2.0 指令输入框占位符为「要它做什么…」且空态可见",
          controller.testInstructionPlaceholderText == "要它做什么…"
            && controller.testInstructionPlaceholderText == ComposePanelController.instructionPlaceholder
            && controller.testInstructionPlaceholderVisible,
          "placeholder=\(controller.testInstructionPlaceholderText)")
    check("3.2.0 顶部来源区显示 App 名与窗口标题",
          controller.testSourceNameText == "Google Chrome"
            && controller.testSourceTitleText.contains("财报页面"),
          "name=\(controller.testSourceNameText) title=\(controller.testSourceTitleText)")
    check("3.2.0 有截图 + 有选字时上下文卡片均可见且选字标为重点强调",
          controller.testScreenshotSectionVisible
            && controller.testScreenshotPreviewVisible
            && controller.testContentSectionVisible
            && controller.testContentCaptionText == "选中内容 · 重点强调")
    check("3.2.1 底部快捷键提示写明新建自动路由 / 入口固定入口（整行完整可见）",
          controller.testShortcutHintText.contains("Enter 新建（自动路由）")
            && controller.testShortcutHintText.contains("⌘Enter 入口（固定入口）")
            && controller.testShortcutHintText.contains("⇧Enter 换行")
            && controller.testShortcutHintText.contains("Esc 取消")
            && controller.testShortcutHintFits
            && controller.testShortcutHintLabelWidth + 0.5 >= controller.testShortcutHintRequiredWidth,
          "text=\(controller.testShortcutHintText) labelW=\(controller.testShortcutHintLabelWidth) requiredW=\(controller.testShortcutHintRequiredWidth)")

    let tv = controller.testInstructionTextView
    tv.string = "总结一下"
    check("3.2.0 输入内容后占位符不再显示", !controller.testInstructionPlaceholderVisible)
    controller.testSendButton.performClick(nil)
    let closeDeadline = Date().addingTimeInterval(0.5)
    while closer.sendCount == 0 && Date() < closeDeadline {
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
    }
    check("3.2.0 正常发送仍是即发即关：accepted 后立刻回调 delegate 并关闭面板",
          closer.sendCount == 1 && closer.closeCount == 1 && closer.lastBot == "主"
            && !controller.testPanel.isVisible,
          "send=\(closer.sendCount) close=\(closer.closeCount) visible=\(controller.testPanel.isVisible) lastBot=\(String(describing: closer.lastBot))")
    check("3.2.0 自动路由面板发送解析出的默认 Bot 主：不被隐藏 context.initialBot（开发）劫持",
          captured?.bot == "主" && captured?.instruction == "总结一下" && captured?.images == [redesignPng.path],
          "req=\(String(describing: captured))")

    // 无图无字手动打开：不显示空上下文卡片，尝试发送时仍命中原有无内容守卫
    var emptySendCount = 0
    let emptyController = ComposePanelController(context: ComposeContext(
        sourceAppName: "",
        sourceAppIcon: nil,
        text: "",
        screenshot: nil,
        bots: bots,
        initialBot: "主",
        notice: nil,
        restoreApp: nil
    )) { _, completion in
        emptySendCount += 1
        completion(SendOutcome(code: 0, stderr: "", stdout: "", timedOut: false))
    }
    emptyController.prepareOffscreenForTesting()
    check("3.2.0 无图无字手动面板：隐藏空上下文卡片、保留占位符与自动来源名",
          !emptyController.testScreenshotSectionVisible
            && !emptyController.testContentSectionVisible
            && emptyController.testSourceNameText == "未知来源 App"
            && emptyController.testInstructionPlaceholderVisible)
    emptyController.testSendButton.performClick(nil)
    check("3.2.0 无内容守卫保持：空白面板不发送且内联红字错误",
          emptySendCount == 0
            && emptyController.testStatusVisible
            && emptyController.testStatusText.contains("没有可发的内容"),
          "sent=\(emptySendCount) status=\(emptyController.testStatusText)")
}

// 非「主」用户回归：Bot 列表只有「助理」「翻译」时，提示/默认路由/配置解析都不假设存在「主」
do {
    let nonMainBots = [
        BotInfo(name: "助理", directory: v22TmpDir.appendingPathComponent("nm-b1")),
        BotInfo(name: "翻译", directory: v22TmpDir.appendingPathComponent("nm-b2")),
    ]
    let mainAndOverseerBots = [
        BotInfo(name: "助理", directory: URL(fileURLWithPath: "/tmp/nm-x")),
        BotInfo(name: "主", directory: URL(fileURLWithPath: "/tmp/nm-y")),
        BotInfo(name: "总管", directory: URL(fileURLWithPath: "/tmp/nm-z")),
    ]
    check(
        "默认 Bot 解析（非主用户）：配置有效优先、失效/空配置取第一个、空列表返回空、有「主」时才兼容「主」",
        BotCatalog.resolveDefaultBot(bots: nonMainBots, configured: "翻译") == "翻译"
            && BotCatalog.resolveDefaultBot(bots: nonMainBots, configured: "已删除") == "助理"
            && BotCatalog.resolveDefaultBot(bots: nonMainBots, configured: nil) == "助理"
            && BotCatalog.resolveDefaultBot(bots: mainAndOverseerBots, configured: nil) == "主"
            && BotCatalog.resolveDefaultBot(bots: [], configured: "主") == ""
            && Settings.initialBot(bots: nonMainBots, configured: "翻译") == "翻译"
            && Settings.initialBot(bots: nonMainBots, configured: "已删除") == "助理"
    )
    let overseerFirstBots = [
        BotInfo(name: "A2ORCA", directory: URL(fileURLWithPath: "/tmp/nm-a2orca")),
        BotInfo(name: "总管", directory: URL(fileURLWithPath: "/tmp/nm-overseer")),
    ]
    check(
        "默认 Bot 解析：无「主」时「总管」优先于码点第一个 A2ORCA，旧配置「主」/空配置/已删除都落到「总管」",
        BotCatalog.resolveDefaultBot(bots: overseerFirstBots, configured: nil) == "总管"
            && BotCatalog.resolveDefaultBot(bots: overseerFirstBots, configured: "主") == "总管"
            && BotCatalog.resolveDefaultBot(bots: overseerFirstBots, configured: "已删除") == "总管"
            && BotCatalog.resolveDefaultBot(bots: overseerFirstBots, configured: "A2ORCA") == "A2ORCA"
            && Settings.initialBot(bots: overseerFirstBots, configured: "主") == "总管"
            && ComposePanelController.autoRouteBot(bots: overseerFirstBots, configured: "主") == "总管"
    )

    var captured: SendRequest?
    let ctx = ComposeContext(
        sourceAppName: "Safari",
        sourceAppIcon: nil,
        text: "需要整理的文本",
        screenshot: nil,
        bots: nonMainBots,
        initialBot: "不存在",
        notice: nil,
        restoreApp: nil
    )
    let controller = ComposePanelController(context: ctx) { req, completion in
        captured = req
        completion(SendOutcome(code: 0, stderr: "", stdout: "", timedOut: false))
    }
    controller.prepareOffscreenForTesting()
    check(
        "非主用户面板：自动路由提示不含 @主，快捷键与 tooltip 不写「主入口」",
        !controller.testRoutingHintText.contains("@主")
            && controller.testRoutingHintText.contains("@Bot名 / @新会话")
            && !controller.testShortcutHintText.contains("固定主入口")
            && !ComposePanelController.sendButtonToolTip(defaultNewChat: true).contains("固定主入口")
    )
    controller.testInstructionTextView.string = "整理一下"
    controller.testSendButton.performClick(nil)
    check(
        "非主用户面板：自动路由发送解析出的默认 Bot「助理」",
        captured?.bot == "助理" && captured?.instruction == "整理一下",
        "req=\(String(describing: captured))"
    )

    var capturedConfigured: SendRequest?
    let configuredCtx = ComposeContext(
        sourceAppName: "Safari",
        sourceAppIcon: nil,
        text: "翻译这段",
        screenshot: nil,
        bots: nonMainBots,
        initialBot: "开发",
        notice: nil,
        restoreApp: nil,
        configuredTargetBot: "翻译"
    )
    let configuredController = ComposePanelController(context: configuredCtx) { req, completion in
        capturedConfigured = req
        completion(SendOutcome(code: 0, stderr: "", stdout: "", timedOut: false))
    }
    configuredController.prepareOffscreenForTesting()
    configuredController.testInstructionTextView.string = "翻译一下"
    configuredController.testSendButton.performClick(nil)
    check(
        "非主用户面板：配置 targetBot 有效时自动路由发送「翻译」",
        capturedConfigured?.bot == "翻译",
        "req=\(String(describing: capturedConfigured))"
    )
}


// 3.2.0 复审修复：占位符 IME/字符串赋值重绘、隐藏目标不劫持路由、来源名与快捷键布局
do {
    var captured: SendRequest?
    let (controller, _) = makeController(text: "占位符测试") { req, completion in
        captured = req
        completion(SendOutcome(code: 0, stderr: "", stdout: "", timedOut: false))
    }
    let placeholderView = controller.testInstructionTextView as! PlaceholderTextView
    placeholderView.string = ""
    placeholderView.needsDisplay = false
    placeholderView.setMarkedText(
        "zhong",
        selectedRange: NSRange(location: 5, length: 0),
        replacementRange: NSRange(location: NSNotFound, length: 0)
    )
    check("占位符重绘：IME setMarkedText 触发整视图重绘且组字中隐藏占位符",
          placeholderView.needsDisplay && placeholderView.hasMarkedText() && !controller.testInstructionPlaceholderVisible,
          "needs=\(placeholderView.needsDisplay) marked=\(placeholderView.hasMarkedText())")

    placeholderView.needsDisplay = false
    placeholderView.unmarkText()
    check("占位符重绘：IME unmarkText 触发整视图重绘并退出组字态",
          placeholderView.needsDisplay && !placeholderView.hasMarkedText(),
          "needs=\(placeholderView.needsDisplay) marked=\(placeholderView.hasMarkedText())")

    placeholderView.needsDisplay = false
    placeholderView.string = ""
    check("占位符重绘：直接赋空 string 触发重绘并恢复占位符可见",
          placeholderView.needsDisplay && placeholderView.string.isEmpty && controller.testInstructionPlaceholderVisible,
          "needs=\(placeholderView.needsDisplay) visible=\(controller.testInstructionPlaceholderVisible)")

    placeholderView.needsDisplay = false
    placeholderView.string = "abc"
    check("占位符重绘：直接赋非空 string 触发重绘并隐藏占位符",
          placeholderView.needsDisplay && !placeholderView.string.isEmpty && !controller.testInstructionPlaceholderVisible,
          "needs=\(placeholderView.needsDisplay) visible=\(controller.testInstructionPlaceholderVisible)")

    placeholderView.string = "@开发 总结一下"
    controller.testSendButton.performClick(nil)
    check("自动路由面板保留显式 @Bot 覆盖文本，同时请求 bot 仍为解析出的默认 Bot 主",
          captured?.bot == "主" && captured?.instruction == "@开发 总结一下",
          "req=\(String(describing: captured))")
}

// 3.2.1 复审修复：占位符绘于正文/光标之下；屏幕底部状态/错误多行展开不越出 visibleFrame
do {
    let (controller, _) = makeController(text: "占位符绘制顺序测试")
    let placeholderView = controller.testInstructionTextView as! PlaceholderTextView
    let tv = placeholderView
    tv.string = ""
    if let rep = tv.bitmapImageRepForCachingDisplay(in: tv.bounds) {
        tv.cacheDisplay(in: tv.bounds, to: rep)
    }
    check("占位符绘于 super.draw（正文与光标）之前，不遮挡空态聚焦光标",
          tv.testPlaceholderDrawnBeforeSuperDraw && tv.string.isEmpty && !tv.hasMarkedText())
    tv.string = "abc"
    if let rep = tv.bitmapImageRepForCachingDisplay(in: tv.bounds) {
        tv.cacheDisplay(in: tv.bounds, to: rep)
    }
    check("非空内容重绘时不再绘制占位符", !tv.testPlaceholderDrawnBeforeSuperDraw)
    tv.string = ""
    tv.needsDisplay = false
    tv.setMarkedText(
        "zhong",
        selectedRange: NSRange(location: 5, length: 0),
        replacementRange: NSRange(location: NSNotFound, length: 0)
    )
    if let rep = tv.bitmapImageRepForCachingDisplay(in: tv.bounds) {
        tv.cacheDisplay(in: tv.bounds, to: rep)
    }
    check("IME 组字态占位符隐藏且重绘标记保持", tv.hasMarkedText() && !tv.testPlaceholderDrawnBeforeSuperDraw && tv.needsDisplay)
    tv.unmarkText()
}

do {
    let visible = CGRect(x: 0, y: 0, width: 1440, height: 900)
    let margin: CGFloat = 8
    var pendingCompletion: ((SendOutcome) -> Void)?
    let (controller, _) = makeController(text: "近底部展开回归") { _, completion in
        pendingCompletion = completion
    }
    controller.testVisibleFrameOverride = visible
    let panel = controller.testPanel
    let initialSize = panel.frame.size
    panel.setFrameOrigin(CGPoint(x: 140, y: visible.minY + margin))
    let initialTop = panel.frame.maxY

    let tv = controller.testInstructionTextView
    tv.string = "触发多行错误"
    _ = controller.textView(tv, doCommandBy: #selector(NSResponder.insertNewline(_:)))
    let multiLineError = "第一行错误详情\n第二行错误详情很长很长很长很长很长很长很长很长很长很长\n第三行错误详情"
    pendingCompletion?(SendOutcome(code: 1, stderr: multiLineError, stdout: "", timedOut: false))
    let deadline = Date().addingTimeInterval(0.8)
    while controller.isSending && Date() < deadline {
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
    }
    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
    check("近底部展开：面板高度随多行错误状态增大",
          panel.frame.height > initialSize.height + 10,
          "initialH=\(initialSize.height) newH=\(panel.frame.height) status=\(controller.testStatusText)")
    check("近底部展开：面板完整落在当前屏 visibleFrame 安全区内（8pt margin）",
          panel.frame.minX >= visible.minX + margin - 0.5
            && panel.frame.maxX <= visible.maxX - margin + 0.5
            && panel.frame.minY >= visible.minY + margin - 0.5
            && panel.frame.maxY <= visible.maxY - margin + 0.5,
          "frame=\(panel.frame)")
    check("近底部展开：保持底边贴底、顶边向上扩展",
          abs(panel.frame.minY - (visible.minY + margin)) < 0.5
            && panel.frame.maxY > initialTop + 5,
          "minY=\(panel.frame.minY) initialTop=\(initialTop) maxY=\(panel.frame.maxY)")
    let statusScreen = controller.testStatusFrameInScreen
    let sendScreen = controller.testSendButtonFrameInScreen
    let cancelScreen = controller.testCancelButtonFrameInScreen
    check("近底部展开：状态行与取消/发送按钮仍完整落在面板与屏幕内",
          controller.testStatusVisible
            && statusScreen.width > 0 && statusScreen.height > 0
            && statusScreen.minY >= panel.frame.minY - 0.5 && statusScreen.maxY <= panel.frame.maxY + 0.5
            && statusScreen.minY >= visible.minY + margin - 0.5 && statusScreen.maxY <= visible.maxY - margin + 0.5
            && sendScreen.minY >= panel.frame.minY - 0.5 && sendScreen.maxY <= panel.frame.maxY + 0.5
            && cancelScreen.minY >= panel.frame.minY - 0.5 && cancelScreen.maxY <= panel.frame.maxY + 0.5
            && sendScreen.minY >= visible.minY + margin - 0.5 && cancelScreen.maxY <= visible.maxY - margin + 0.5,
          "panel=\(panel.frame) status=\(statusScreen) send=\(sendScreen) cancel=\(cancelScreen)")
}

do {
    let visible = CGRect(x: 0, y: 0, width: 1440, height: 900)
    let bots = [BotInfo(name: "主", directory: URL(fileURLWithPath: "/tmp/notice-main"))]
    let notice = "初始提示第一行\n初始提示第二行\n初始提示第三行"
    let withNotice = ComposePanelController(context: ComposeContext(
        sourceAppName: "Safari",
        sourceAppIcon: nil,
        text: "",
        screenshot: nil,
        bots: bots,
        initialBot: "主",
        notice: notice,
        restoreApp: nil
    ))
    let plain = ComposePanelController(context: ComposeContext(
        sourceAppName: "Safari",
        sourceAppIcon: nil,
        text: "",
        screenshot: nil,
        bots: bots,
        initialBot: "主",
        notice: nil,
        restoreApp: nil
    ))
    withNotice.prepareOffscreenForTesting()
    plain.prepareOffscreenForTesting()
    check("初始 notice 布局：创建时 fitting 尺寸已包含提示行高度",
          withNotice.testStatusVisible
            && withNotice.testStatusText == notice
            && withNotice.testPanel.frame.height > plain.testPanel.frame.height + 5,
          "noticeH=\(withNotice.testPanel.frame.height) plainH=\(plain.testPanel.frame.height)")
    let initialSize = withNotice.testPanel.frame.size
    let origin = ScreenGeometry.panelOrigin(near: CGPoint(x: 200, y: 12), panelSize: initialSize, visibleFrame: visible)
    withNotice.testVisibleFrameOverride = visible
    withNotice.testPanel.setFrameOrigin(origin)
    let statusScreen = withNotice.testStatusFrameInScreen
    check("初始 notice 靠底部打开：按完整高度夹进屏内且状态行完整可见",
          origin.y >= visible.minY + 8
            && origin.y + initialSize.height <= visible.maxY - 8
            && statusScreen.minY >= withNotice.testPanel.frame.minY - 0.5
            && statusScreen.maxY <= withNotice.testPanel.frame.maxY + 0.5
            && statusScreen.maxY <= visible.maxY - 8 + 0.5,
          "origin=\(origin) size=\(initialSize) status=\(statusScreen)")
}

do {
    let bots = [
        BotInfo(name: "主", directory: URL(fileURLWithPath: "/tmp/layout-main")),
        BotInfo(name: "投研｜周会", directory: URL(fileURLWithPath: "/tmp/layout-weekly")),
    ]
    let longTitle = String(repeating: "超长窗口标题片段", count: 12)
    let layoutController = ComposePanelController(context: ComposeContext(
        sourceAppName: "Google Chrome",
        sourceAppIcon: nil,
        text: "",
        screenshot: nil,
        windowTitle: longTitle,
        bots: bots,
        initialBot: "投研｜周会",
        notice: nil,
        restoreApp: nil
    ))
    layoutController.prepareOffscreenForTesting()
    check("布局：来源 App 名优先保留，超长窗口标题先截断",
          layoutController.testSourceNameFrameWidth + 0.5 >= layoutController.testSourceNameRequiredWidth
            && layoutController.testSourceTitleFrameWidth < layoutController.testSourceTitleRequiredWidth,
          "nameW=\(layoutController.testSourceNameFrameWidth)/\(layoutController.testSourceNameRequiredWidth) titleW=\(layoutController.testSourceTitleFrameWidth)/\(layoutController.testSourceTitleRequiredWidth)")
    check("布局：460pt 宽度下快捷键提示整行完整可见（不截断）",
          layoutController.testShortcutHintFits
            && layoutController.testShortcutHintLabelWidth + 0.5 >= layoutController.testShortcutHintRequiredWidth,
          "labelW=\(layoutController.testShortcutHintLabelWidth) requiredW=\(layoutController.testShortcutHintRequiredWidth) text=\(layoutController.testShortcutHintText)")
    check("布局：460pt 宽度下自动路由提示整行完整可见（不截断）",
          layoutController.testRoutingHintFits
            && layoutController.testRoutingHintLabelWidth + 0.5 >= layoutController.testRoutingHintRequiredWidth,
          "labelW=\(layoutController.testRoutingHintLabelWidth) requiredW=\(layoutController.testRoutingHintRequiredWidth) text=\(layoutController.testRoutingHintText)")
    check("布局：footerInfo 最大宽度与 statusLabel.preferredMaxLayoutWidth 对齐",
          abs(layoutController.testFooterInfoMaxWidth - layoutController.testStatusPreferredMaxLayoutWidth) < 0.5,
          "footer=\(layoutController.testFooterInfoMaxWidth) status=\(layoutController.testStatusPreferredMaxLayoutWidth)")
}


// =========================================================================
// [9] 3.5.0 唤起快捷键：修饰键泛化 / 解析格式化 / 设置回退 / 状态映射 / 即时切换 / 面板与 CLI
// =========================================================================
print("")
print("[9] 3.5.0 唤起快捷键配置（双击修饰键泛化 / 组合键 / 冲突回退 / 状态上报）")

// 9.1 双击修饰键泛化：⌥ / ⌘ / ⌃ / ⇧ 左右键都识别，非目标修饰键不误触
do {
    for modifier in DoubleTapModifier.allCases {
        var det = DoubleTapModifierDetector(modifier: modifier)
        let left = modifier.leftKeyCode
        let right = modifier.rightKeyCode
        let down = modifier.flag
        let leftOK = !det.handleFlagsChanged(keyCode: left, modifierFlags: down, timestamp: 1.00)
            && !det.handleFlagsChanged(keyCode: left, modifierFlags: [], timestamp: 1.10)
            && !det.handleFlagsChanged(keyCode: left, modifierFlags: down, timestamp: 1.20)
            && det.handleFlagsChanged(keyCode: left, modifierFlags: [], timestamp: 1.28)
        let rightOK = !det.handleFlagsChanged(keyCode: right, modifierFlags: down, timestamp: 2.00)
            && !det.handleFlagsChanged(keyCode: right, modifierFlags: [], timestamp: 2.08)
            && !det.handleFlagsChanged(keyCode: right, modifierFlags: down, timestamp: 2.16)
            && det.handleFlagsChanged(keyCode: right, modifierFlags: [], timestamp: 2.24)
        check("\(modifier.displayText) 左键/右键双击均触发（含冷却后右键）", leftOK && rightOK)
    }

    // 默认初始化仍为双击 ⌥
    var defaultDet = DoubleTapOptionDetector()
    let defaultOK = !defaultDet.handleFlagsChanged(keyCode: 58, modifierFlags: [.option], timestamp: 1.00)
        && !defaultDet.handleFlagsChanged(keyCode: 58, modifierFlags: [], timestamp: 1.08)
        && !defaultDet.handleFlagsChanged(keyCode: 58, modifierFlags: [.option], timestamp: 1.16)
        && defaultDet.handleFlagsChanged(keyCode: 58, modifierFlags: [], timestamp: 1.24)
    check("DoubleTapOptionDetector 默认仍是双击 ⌥（兼容旧入口）", defaultOK)

    // ⌘ 双击过程中按下 ⌥：重置不误触发
    var commandDet = DoubleTapModifierDetector(modifier: .command)
    let leftCmd: UInt16 = 55
    let leftOpt: UInt16 = 58
    let cmdResetOK = !commandDet.handleFlagsChanged(keyCode: leftCmd, modifierFlags: [.command], timestamp: 3.00)
        && !commandDet.handleFlagsChanged(keyCode: leftOpt, modifierFlags: [.command, .option], timestamp: 3.05)
        && !commandDet.handleFlagsChanged(keyCode: leftOpt, modifierFlags: [.command], timestamp: 3.10)
        && !commandDet.handleFlagsChanged(keyCode: leftCmd, modifierFlags: [], timestamp: 3.15)
        && !commandDet.handleFlagsChanged(keyCode: leftCmd, modifierFlags: [.command], timestamp: 3.25)
        && !commandDet.handleFlagsChanged(keyCode: leftCmd, modifierFlags: [], timestamp: 3.32)
    check("双击 ⌘ 过程中夹杂 ⌥（⌥⌘ 组合键）：重置状态机绝不误触发", cmdResetOK)

    // ⌃ 双击过程中普通 keyDown / 鼠标按下重置
    var controlDet = DoubleTapModifierDetector(modifier: .control)
    let leftCtrl: UInt16 = 59
    _ = controlDet.handleFlagsChanged(keyCode: leftCtrl, modifierFlags: [.control], timestamp: 4.00)
    controlDet.handleKeyDown()
    _ = controlDet.handleFlagsChanged(keyCode: leftCtrl, modifierFlags: [], timestamp: 4.08)
    _ = controlDet.handleFlagsChanged(keyCode: leftCtrl, modifierFlags: [.control], timestamp: 4.16)
    let ctrlKeyOK = !controlDet.handleFlagsChanged(keyCode: leftCtrl, modifierFlags: [], timestamp: 4.24)
    var shiftDet = DoubleTapModifierDetector(modifier: .shift)
    let leftShift: UInt16 = 56
    _ = shiftDet.handleFlagsChanged(keyCode: leftShift, modifierFlags: [.shift], timestamp: 5.00)
    shiftDet.handleMouseDown()
    _ = shiftDet.handleFlagsChanged(keyCode: leftShift, modifierFlags: [], timestamp: 5.08)
    _ = shiftDet.handleFlagsChanged(keyCode: leftShift, modifierFlags: [.shift], timestamp: 5.16)
    let shiftMouseOK = !shiftDet.handleFlagsChanged(keyCode: leftShift, modifierFlags: [], timestamp: 5.24)
    check("双击 ⌃ / ⇧ 夹杂 keyDown 或鼠标按下均重置不误触", ctrlKeyOK && shiftMouseOK)
}

// 9.2 TriggerShortcut 解析 / 规范写法 / 非法值回退 / 系统占用拦截 / Settings 兼容旧偏好
do {
    check("TriggerShortcut.parse 支持四类双击修饰键", TriggerShortcut.parse("double-option") == .doubleModifier(.option)
        && TriggerShortcut.parse("double-command") == .doubleModifier(.command)
        && TriggerShortcut.parse("double-control") == .doubleModifier(.control)
        && TriggerShortcut.parse("double-shift") == .doubleModifier(.shift))
    let jA = TriggerShortcut.parse("⌥⌘J")
    let jB = TriggerShortcut.parse("option+command+j")
    check("组合键长写法与规范写法同值且规范写法无多余空格",
          jA != nil && jA == jB && jA?.storageValue == "⌥⌘J" && jA?.displayText == "⌥⌘J",
          jA?.storageValue ?? "nil")
    check("F6 组合键规范写法为 F6", TriggerShortcut.parse("F6")?.storageValue == "F6")
    check("HotKeySpec.parse(\"⌥⌘J\").display == \"⌥⌘J\"", HotKeySpec.parse("⌥⌘J")?.display == "⌥⌘J")
    check("Tab / Return / Esc 规范名与大小写解析往返一致（与 protocol.ts 对齐）",
          TriggerShortcut.parse("control+command+tab")?.storageValue == "⌃⌘Tab"
            && TriggerShortcut.parse("⌃⌘TAB")?.storageValue == "⌃⌘Tab"
            && TriggerShortcut.parse("control+command+return")?.storageValue == "⌃⌘Return"
            && TriggerShortcut.parse("⌃⌘return")?.storageValue == "⌃⌘Return"
            && TriggerShortcut.parse("control+command+esc")?.storageValue == "⌃⌘Esc"
            && TriggerShortcut.parse("⌃⌘ESC")?.storageValue == "⌃⌘Esc"
            && HotKeySpec.format(HotKeySpec.parse("⌃⌘Tab")!) == "⌃⌘Tab"
            && HotKeySpec.format(HotKeySpec.parse("⌃⌘Return")!) == "⌃⌘Return"
            && HotKeySpec.format(HotKeySpec.parse("⌃⌘Esc")!) == "⌃⌘Esc")
    check("拒绝裸字母、裸空格、未知修饰键与仅修饰键",
          TriggerShortcut.parse("A") == nil
            && TriggerShortcut.parse("Space") == nil
            && TriggerShortcut.parse("hyper+O") == nil
            && TriggerShortcut.parse("⌘") == nil)
    check("拦截 macOS 系统占用组合（⌥⌘Space / ⌘Space / ⌘Tab / ⌥⌘Esc）并给出清晰原因",
          TriggerShortcut.parse("⌥⌘Space") == nil
            && TriggerShortcut.parse("option+command+space") == nil
            && TriggerShortcut.parse("⌘Space") == nil
            && TriggerShortcut.parse("⌘Tab") == nil
            && TriggerShortcut.parse("⌥⌘Esc") == nil
            && TriggerShortcut.validationError(for: "⌥⌘Space")?.contains("系统占用") == true
            && TriggerShortcut.validationError(for: "⌥⌘Space")?.contains("Finder") == true
            && TriggerShortcut.validationError(for: "option+command+j") == nil
            && TriggerShortcut.systemReservedReason(for: HotKeySpec.parse("⌥⌘Space")!)?.contains("Finder") == true)
    check("组合键预设全部可用且已移除系统占用预设 ⌥⌘Space",
          !TriggerShortcut.comboPresets.contains("⌥⌘Space")
            && TriggerShortcut.comboPresets.contains("⌥⌘J")
            && TriggerShortcut.comboPresets.allSatisfy { TriggerShortcut.parse($0) != nil })
    check("非法值 resolve 回退默认双击 ⌥", TriggerShortcut.resolve("hyper+O") == .defaultShortcut
        && TriggerShortcut.resolve(nil) == .defaultShortcut
        && TriggerShortcut.resolve("⌥⌘Space") == .defaultShortcut)
    check("双击修饰键需要辅助功能权限，组合键不需要",
          TriggerShortcut.doubleModifier(.option).requiresAccessibility == true
            && TriggerShortcut.hotKey(HotKeySpec.parse("⌥⌘J")!).requiresAccessibility == false)

    testDefaults.removeObject(forKey: "triggerShortcut")
    check("Settings.triggerShortcut 缺省（旧偏好无该键）为 double-option", Settings.triggerShortcut == "double-option"
        && Settings.triggerShortcutResolved == .defaultShortcut)
    Settings.triggerShortcut = "double-control"
    check("Settings.triggerShortcut 持久化双击修饰键", Settings.triggerShortcut == "double-control")
    testDefaults.set("hyper+O", forKey: "triggerShortcut")
    check("Settings.triggerShortcut 遇到非法存储值回退 double-option",
          Settings.triggerShortcut == "double-option" && Settings.triggerShortcutDisplay == "双击 ⌥")
    testDefaults.set("⌥⌘Space", forKey: "triggerShortcut")
    check("Settings.triggerShortcut 遇到系统占用旧存储值回退 double-option",
          Settings.triggerShortcut == "double-option" && Settings.triggerShortcutDisplay == "双击 ⌥")
    Settings.triggerShortcut = "option+command+j"
    check("Settings.triggerShortcut 存储组合键规范写法", Settings.triggerShortcut == "⌥⌘J"
        && Settings.triggerShortcutDisplay == "⌥⌘J")
    Settings.triggerShortcut = "⌥⌘Space"
    check("Settings.triggerShortcut 拒绝系统占用组合且不覆盖已有的 ⌥⌘J", Settings.triggerShortcut == "⌥⌘J")
    Settings.triggerShortcut = "hyper+O"
    check("Settings.triggerShortcut 拒绝非法值且不覆盖已有的 ⌥⌘J", Settings.triggerShortcut == "⌥⌘J")
    testDefaults.removeObject(forKey: "triggerShortcut")
}

// 9.3 冲突/失败状态映射、录制映射与录制浮窗、真实 Carbon 注册、监听器即时切换与回退
do {
    let spec = HotKeySpec.parse("⌥⌘J")!
    let registered = TriggerShortcutStatus.fromHotKeyRegistration(spec: spec, result: .registered)
    let conflict = TriggerShortcutStatus.fromHotKeyRegistration(spec: spec, result: .conflict(OSStatus(eventHotKeyExistsErr)))
    let handlerFail = TriggerShortcutStatus.fromHotKeyRegistration(spec: spec, result: .handlerInstallFailed(-50))
    let failed = TriggerShortcutStatus.fromHotKeyRegistration(spec: spec, result: .failed(-1))
    check("热键注册成功映射 active 中文提示", registered.state == .active && registered.message.contains("已生效"))
    check("热键冲突映射 conflict 中文提示（含被占用、系统快捷键与 status）",
          conflict.state == .conflict && conflict.message.contains("占用") && conflict.message.contains("-9878")
            && conflict.message.contains("系统快捷键") && conflict.message.contains("保留上一个可用快捷键"))
    check("热键处理器失败/注册失败映射 error 中文提示",
          handlerFail.state == .error && handlerFail.message.contains("处理器")
            && failed.state == .error && failed.message.contains("注册失败"))
    let doubleUntrusted = TriggerShortcutStatus.forDoubleModifier(.option, accessibilityTrusted: false)
    check("双击修饰键未授辅助功能映射 error 中文提示",
          doubleUntrusted.state == .error && doubleUntrusted.message.contains("辅助功能"))
    let optionPSpec = HotKeySpec.parse("⌥P")!
    let dualTrusted = TriggerShortcutStatus.forHotKeyWithDoubleOption(spec: optionPSpec, result: .registered, accessibilityTrusted: true)
    let dualUntrusted = TriggerShortcutStatus.forHotKeyWithDoubleOption(spec: optionPSpec, result: .registered, accessibilityTrusted: false)
    let dualConflict = TriggerShortcutStatus.forHotKeyWithDoubleOption(
        spec: optionPSpec,
        result: .conflict(OSStatus(eventHotKeyExistsErr)),
        accessibilityTrusted: true
    )
    check("组合键状态同时标注双击 ⌥ 备用触发与辅助功能状态（未授权仍让组合键 active）",
          dualTrusted.state == .active && dualTrusted.message.contains("⌥P") && dualTrusted.message.contains("已生效")
            && dualTrusted.message.contains("双击 ⌥") && dualTrusted.message.contains("已授辅助功能")
            && dualUntrusted.state == .active && dualUntrusted.message.contains("双击 ⌥")
            && dualUntrusted.message.contains("未授权")
            && dualConflict.state == .conflict && dualConflict.message.contains("占用"))

    let recordedJ = ShortcutRecorderMapping.hotKeySpec(keyCode: UInt16(kVK_ANSI_J), modifierFlags: [.option, .command])
    let recordedF6 = ShortcutRecorderMapping.hotKeySpec(keyCode: UInt16(kVK_F6), modifierFlags: [])
    check("录制映射：⌥⌘J / F6 生成规范 HotKeySpec",
          recordedJ == HotKeySpec.parse("⌥⌘J") && recordedF6 == HotKeySpec.parse("F6"))
    check("录制映射拒绝无修饰键普通字母、修饰键本身与系统占用组合",
          ShortcutRecorderMapping.hotKeySpec(keyCode: UInt16(kVK_ANSI_A), modifierFlags: []) == nil
            && ShortcutRecorderMapping.hotKeySpec(keyCode: 58, modifierFlags: [.option]) == nil
            && ShortcutRecorderMapping.hotKeySpec(keyCode: UInt16(kVK_Space), modifierFlags: [.option, .command]) == nil
            && ShortcutRecorderMapping.rawHotKeySpec(keyCode: UInt16(kVK_Space), modifierFlags: [.option, .command]) == HotKeySpec.parse("⌥⌘Space"))

    // 录制浮窗：Esc 取消 / 合法组合键保存并关闭 / 回调拒绝与系统占用保持浮窗并显示原因
    do {
        var recorded: [HotKeySpec] = []
        var cancels = 0
        let recorder = ShortcutRecorderController(
            onRecorded: { candidate in recorded.append(candidate); return nil },
            onCancel: { cancels += 1 }
        )
        let res = recorder.handleRecordingKey(keyCode: UInt16(kVK_ANSI_J), modifierFlags: [.option, .command])
        check("录制浮窗：合法组合键回调保存并关闭（onCancel 触发一次）",
              res == .recorded(spec) && recorded == [spec] && cancels == 1)
    }
    do {
        var recordedCount = 0
        var cancels = 0
        let recorder = ShortcutRecorderController(
            onRecorded: { _ in recordedCount += 1; return "⌥⌘O 已被其他程序占用（status=-9878），已保留上一个可用快捷键。" },
            onCancel: { cancels += 1 }
        )
        let res = recorder.handleRecordingKey(keyCode: UInt16(kVK_ANSI_O), modifierFlags: [.option, .command])
        if case .rejected(let msg) = res {
            check("录制浮窗：回调拒绝时保持打开、显示冲突原因、不触发取消",
                  msg.contains("占用") && cancels == 0 && recordedCount == 1 && recorder.testMessageText.contains("占用"))
        } else {
            check("录制浮窗：回调拒绝时保持打开", false, "\(res)")
        }
    }
    do {
        var recordedCount = 0
        var cancels = 0
        let recorder = ShortcutRecorderController(
            onRecorded: { _ in recordedCount += 1; return nil },
            onCancel: { cancels += 1 }
        )
        let reservedRes = recorder.handleRecordingKey(keyCode: UInt16(kVK_Space), modifierFlags: [.option, .command])
        let bareRes = recorder.handleRecordingKey(keyCode: UInt16(kVK_ANSI_A), modifierFlags: [])
        let escRes = recorder.handleRecordingKey(keyCode: 53, modifierFlags: [])
        if case .rejected(let reservedMsg) = reservedRes, case .rejected(let bareMsg) = bareRes {
            check("录制浮窗：系统占用组合与裸字母显示原因且不保存，Esc 取消",
                  reservedMsg.contains("系统占用") && bareMsg.contains("不支持的按键")
                    && recordedCount == 0 && cancels == 1 && escRes == .cancelled)
        } else {
            check("录制浮窗：系统占用组合与裸字母显示原因且不保存", false, "\(reservedRes) / \(bareRes)")
        }
    }
    do {
        var cancels = 0
        let recorder = ShortcutRecorderController(onRecorded: { _ in nil }, onCancel: { cancels += 1 })
        recorder.show()
        check("录制浮窗：.prohibited 离屏进程不弹窗并立即回调取消", cancels == 1)
    }

    // 真实 Carbon 注册：稀有组合首次注册成功，重复注册返回明确冲突，注销后清理
    do {
        let realSpec = HotKeySpec.parse("⌃⌥⇧⌘F12")!
        HotKeyCenter.shared.unregister(id: 991101)
        HotKeyCenter.shared.unregister(id: 991102)
        let first = HotKeyCenter.shared.registerDetailed(id: 991101, spec: realSpec, action: {})
        let second = HotKeyCenter.shared.registerDetailed(id: 991102, spec: realSpec, action: {})
        HotKeyCenter.shared.unregister(id: 991101)
        HotKeyCenter.shared.unregister(id: 991102)
        var secondStatus: OSStatus = 0
        if case .conflict(let status) = second { secondStatus = status }
        check("真实 Carbon RegisterEventHotKey：稀有组合注册成功、重复同组合返回 conflict",
              first == .registered && secondStatus == OSStatus(eventHotKeyExistsErr),
              "first=\(first) second=\(second)")
    }

    var resultForSpec: (HotKeySpec) -> HotKeyRegistrationResult = { _ in .registered }
    var registeredSpecs: [HotKeySpec] = []
    var trusted = true
    let monitor = ShortcutTriggerMonitor(
        isBlocked: { false },
        onTrigger: { _ in },
        isAccessibilityTrusted: { trusted },
        registerHotKey: { _, spec, _ in
            registeredSpecs.append(spec)
            return resultForSpec(spec)
        },
        unregisterHotKey: { _ in },
        canInstallEventMonitors: { false },
        permissionPollingEnabled: false
    )
    let startOutcome = monitor.start(shortcut: .doubleModifier(.option))
    check("监听器启动默认双击 ⌥ 为 active", startOutcome.succeeded && startOutcome.status.state == .active)

    let combo = TriggerShortcut.hotKey(spec)
    let switchOK = monitor.switchShortcut(to: combo)
    check("监听器即时切换到组合键成功并注册 HotKeySpec",
          switchOK.succeeded && switchOK.active == combo && registeredSpecs.last == spec)

    let reservedSpec = HotKeySpec.parse("⌥⌘Space")!
    let reservedOutcome = monitor.switchShortcut(to: .hotKey(reservedSpec))
    check("监听器拦截系统占用组合（⌥⌘Space）：返回冲突提示、不注册该组合并保留原快捷键",
          reservedOutcome.reverted && !reservedOutcome.succeeded
            && reservedOutcome.active == combo
            && reservedOutcome.status.state == .conflict
            && reservedOutcome.status.message.contains("系统占用")
            && reservedOutcome.status.message.contains("保留上一个可用快捷键")
            && !registeredSpecs.contains(reservedSpec))

    let blockedSpec = HotKeySpec.parse("⌥⌘O")!
    resultForSpec = { candidate in
        candidate.display == "⌥⌘O" ? .conflict(OSStatus(eventHotKeyExistsErr)) : .registered
    }
    let conflictOutcome = monitor.switchShortcut(to: .hotKey(blockedSpec))
    check("组合键冲突时回退并保留上一个可用快捷键（active 仍为 ⌥⌘J）",
          conflictOutcome.reverted && !conflictOutcome.succeeded
            && conflictOutcome.active == combo
            && conflictOutcome.status.state == .conflict
            && conflictOutcome.status.message.contains("占用")
            && conflictOutcome.status.message.contains("保留上一个可用快捷键"))

    let failSpec = HotKeySpec.parse("F6")!
    resultForSpec = { candidate in candidate.display == "F6" ? .failed(-50) : .registered }
    let failOutcome = monitor.switchShortcut(to: .hotKey(failSpec))
    check("组合键注册失败时回退并给出 error 原因",
          failOutcome.reverted && failOutcome.active == combo
            && failOutcome.status.state == .error && failOutcome.status.message.contains("-50"))

    trusted = false
    resultForSpec = { _ in .registered }
    let axOutcome = monitor.switchShortcut(to: .doubleModifier(.command))
    check("切到双击修饰键但未授辅助功能时回退到上一个可用组合键并提示授权",
          axOutcome.reverted && axOutcome.active == combo
            && axOutcome.status.state == .error && axOutcome.status.message.contains("辅助功能"))
    monitor.stop()

    // 启动时持久化的组合键冲突：自动回退默认双击 ⌥，并把冲突原因写进状态
    let startTrusted = true
    let fallbackMonitor = ShortcutTriggerMonitor(
        isBlocked: { false },
        onTrigger: { _ in },
        isAccessibilityTrusted: { startTrusted },
        registerHotKey: { _, candidate, _ in
            candidate.display == "⌥⌘J" ? .conflict(OSStatus(eventHotKeyExistsErr)) : .registered
        },
        unregisterHotKey: { _ in },
        canInstallEventMonitors: { false },
        permissionPollingEnabled: false
    )
    let fallbackOutcome = fallbackMonitor.start(shortcut: combo)
    check("启动时组合键冲突自动回退默认双击 ⌥，状态保留冲突提示",
          fallbackOutcome.reverted && fallbackOutcome.active == .defaultShortcut
            && fallbackOutcome.status.state == .conflict
            && fallbackOutcome.status.message.contains("回退到默认快捷键"))
    _ = startTrusted
    fallbackMonitor.stop()

    // 启动回退也失败（默认双击 ⌥ 缺辅助功能）：activeShortcut/status 必须与已切到默认监听的内部状态一致
    let bothFailMonitor = ShortcutTriggerMonitor(
        isBlocked: { false },
        onTrigger: { _ in },
        isAccessibilityTrusted: { false },
        registerHotKey: { _, candidate, _ in
            candidate.display == "⌥⌘J" ? .conflict(OSStatus(eventHotKeyExistsErr)) : .registered
        },
        unregisterHotKey: { _ in },
        canInstallEventMonitors: { false },
        permissionPollingEnabled: false
    )
    let bothFailOutcome = bothFailMonitor.start(shortcut: combo)
    check("启动回退也失败时 activeShortcut 与内部默认监听保持一致（不再指向失败的组合键）",
          bothFailOutcome.reverted && !bothFailOutcome.succeeded
            && bothFailOutcome.active == .defaultShortcut
            && bothFailMonitor.activeShortcut == .defaultShortcut
            && bothFailMonitor.activeDetectorModifier == .option
            && bothFailOutcome.status.state == .conflict
            && bothFailOutcome.status.message.contains("也失败")
            && bothFailOutcome.status.message.contains("辅助功能"))
    bothFailMonitor.stop()

    // 双触发（3.5.5）：组合键 ⌥P 保持原行为，同时启用双击 ⌥ 备用触发；⌥P 按键序列绝不误触发双击。
    do {
        var triggered: [TextTriggerSource] = []
        var capturedHotKeyAction: (() -> Void)?
        let optionP = TriggerShortcut.hotKey(optionPSpec)
        let dualMonitor = ShortcutTriggerMonitor(
            isBlocked: { false },
            onTrigger: { source in triggered.append(source) },
            isAccessibilityTrusted: { true },
            registerHotKey: { _, spec, action in
                if spec == optionPSpec { capturedHotKeyAction = action }
                return .registered
            },
            unregisterHotKey: { _ in },
            canInstallEventMonitors: { false },
            permissionPollingEnabled: false
        )
        let dualOutcome = dualMonitor.start(shortcut: optionP)
        let detectorArmedForOption = dualMonitor.activeDetectorModifier == .option

        // 模拟按一次 ⌥P：⌥ down → Carbon 热键命中（重置状态机）→ P up → ⌥ up；
        // 随后单按一次 ⌥（down/up）不得被残留的首击拼成双击。
        _ = dualMonitor.handleFlagsChanged(keyCode: 58, modifierFlags: [.option], timestamp: 10.00)
        capturedHotKeyAction?()
        _ = dualMonitor.handleFlagsChanged(keyCode: 58, modifierFlags: [], timestamp: 10.08)
        _ = dualMonitor.handleFlagsChanged(keyCode: 58, modifierFlags: [.option], timestamp: 10.20)
        _ = dualMonitor.handleFlagsChanged(keyCode: 58, modifierFlags: [], timestamp: 10.28)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        let afterOptionPOnly = triggered
        let comboOnlyNoFalseDouble = afterOptionPOnly == [.hotKey]

        // 正常双击 ⌥（间隔 80ms）触发备用通道；触发源应标记为 doubleTapOption。
        _ = dualMonitor.handleFlagsChanged(keyCode: 58, modifierFlags: [.option], timestamp: 11.00)
        _ = dualMonitor.handleFlagsChanged(keyCode: 58, modifierFlags: [], timestamp: 11.08)
        _ = dualMonitor.handleFlagsChanged(keyCode: 58, modifierFlags: [.option], timestamp: 11.16)
        let secondUpFired = dualMonitor.handleFlagsChanged(keyCode: 58, modifierFlags: [], timestamp: 11.24)
        let doubleDelivered = waitUntil(timeout: 1.0) { triggered == [.hotKey, .doubleTapOption] }
        check("双触发：Option+P 与双击 Option 同时可用，Option+P 不误触发双击，双击 Option 正常唤起",
              dualOutcome.succeeded && dualOutcome.active == optionP
                && dualOutcome.status.state == .active
                && dualOutcome.status.message.contains("⌥P")
                && dualOutcome.status.message.contains("双击 ⌥")
                && detectorArmedForOption
                && comboOnlyNoFalseDouble && secondUpFired && doubleDelivered,
              "triggered=\(triggered) fired=\(secondUpFired)")
        dualMonitor.stop()
    }

    // 组合键模式下双击 Option 仍沿用旧阈值：按住过久或两次间隔过久都不触发。
    do {
        var triggered: [TextTriggerSource] = []
        let hotKeyMonitor = ShortcutTriggerMonitor(
            isBlocked: { false },
            onTrigger: { source in triggered.append(source) },
            isAccessibilityTrusted: { true },
            registerHotKey: { _, _, _ in .registered },
            unregisterHotKey: { _ in },
            canInstallEventMonitors: { false },
            permissionPollingEnabled: false
        )
        _ = hotKeyMonitor.start(shortcut: .hotKey(HotKeySpec.parse("F6")!))
        _ = hotKeyMonitor.handleFlagsChanged(keyCode: 58, modifierFlags: [.option], timestamp: 20.00)
        _ = hotKeyMonitor.handleFlagsChanged(keyCode: 58, modifierFlags: [], timestamp: 20.10)
        _ = hotKeyMonitor.handleFlagsChanged(keyCode: 58, modifierFlags: [.option], timestamp: 20.20)
        let heldTooLong = hotKeyMonitor.handleFlagsChanged(keyCode: 58, modifierFlags: [], timestamp: 20.60)
        let gapTooLongMonitor = hotKeyMonitor.handleFlagsChanged(keyCode: 58, modifierFlags: [.option], timestamp: 21.20)
        let gapTooLongEvenAfter = hotKeyMonitor.handleFlagsChanged(keyCode: 58, modifierFlags: [], timestamp: 21.28)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        check("双击 Option 沿用旧阈值：按住/间隔超过 0.35s 不触发，组合键模式同样生效",
              !heldTooLong && !gapTooLongMonitor && !gapTooLongEvenAfter && triggered.isEmpty,
              "triggered=\(triggered)")
        hotKeyMonitor.stop()
    }
}

// 9.4 触发策略热键路径：组合键不需要辅助功能权限即可触发，但无字无图时绝不弹空面板
do {
    testDefaults.set("⌥⌘J", forKey: "triggerShortcut")
    let hotNotice = TextTriggerPolicy.decideBeforeReading(
        source: .hotKey,
        accessibilityTrusted: false,
        screenCaptureGranted: false,
        autoAppShot: true
    )
    if case .notifyOnly(_, let message) = hotNotice {
        check("组合键无辅助功能/录屏权限：只发轻量通知，绝不弹空面板；提示跟随当前快捷键且不写死双击 ⌥",
              message.contains("⌥⌘J") && message.contains("辅助功能") && message.contains("屏幕录制")
                && !message.contains("双击 ⌥"))
    } else {
        check("组合键无辅助功能/录屏权限：只发轻量通知，绝不弹空面板", false, "\(String(describing: hotNotice))")
    }
    let comboClassicNoAX = TextTriggerPolicy.decideBeforeReading(
        source: .hotKey,
        accessibilityTrusted: false,
        screenCaptureGranted: true,
        autoAppShot: false
    )
    if case .startScreenshot(let notice) = comboClassicNoAX {
        check("组合键 + autoAppShot=false + 有录屏无辅助功能：直接进框选截图并带提示",
              notice?.contains("辅助功能") == true && notice?.contains("⌥⌘J") == true)
    } else {
        check("组合键 + autoAppShot=false + 有录屏无辅助功能：直接进框选截图", false, "\(String(describing: comboClassicNoAX))")
    }
    let hotTrustedAhead = TextTriggerPolicy.decideBeforeReading(
        source: .hotKey,
        accessibilityTrusted: false,
        screenCaptureGranted: true,
        autoAppShot: true
    )
    check("组合键 + 有录屏权限：继续后台截窗口（不因无辅助功能拦截）", hotTrustedAhead == nil)

    let hotNoShotNoText = TextTriggerPolicy.decideAfterCapture(
        source: .hotKey,
        text: nil,
        appShot: nil,
        autoAppShot: true,
        screenCaptureGranted: true,
        accessibilityTrusted: true
    )
    if case .notifyOnly(_, let message) = hotNoShotNoText {
        check("组合键自动截图模式抓到空上下文：只发轻量通知，绝不弹空面板", message.contains("框选截图"))
    } else {
        check("组合键自动截图模式抓到空上下文：只发轻量通知", false, "\(String(describing: hotNoShotNoText))")
    }
    let hotNoScreen = TextTriggerPolicy.decideAfterCapture(
        source: .hotKey,
        text: nil,
        appShot: nil,
        autoAppShot: true,
        screenCaptureGranted: false,
        accessibilityTrusted: true
    )
    if case .notifyOnly(_, let message) = hotNoScreen {
        check("组合键自动截图模式无录屏且无选字：提示开启屏幕录制、不弹空面板", message.contains("屏幕录制"))
    } else {
        check("组合键自动截图模式无录屏且无选字：提示开启屏幕录制", false, "\(String(describing: hotNoScreen))")
    }
    check("组合键 + autoAppShot=false + 无选字且有录屏：自动进入框选截图",
          TextTriggerPolicy.decideAfterCapture(
            source: .hotKey, text: "   \n", appShot: nil, autoAppShot: false,
            screenCaptureGranted: true, accessibilityTrusted: true
          ) == .startScreenshot(notice: nil))
    let hotClassicNoScreen = TextTriggerPolicy.decideAfterCapture(
        source: .hotKey, text: nil, appShot: nil, autoAppShot: false,
        screenCaptureGranted: false, accessibilityTrusted: true
    )
    if case .notifyOnly(_, let message) = hotClassicNoScreen {
        check("组合键 + autoAppShot=false + 无选字且无录屏：只发通知、不弹空面板", message.contains("屏幕录制"))
    } else {
        check("组合键 + autoAppShot=false + 无选字且无录屏：只发通知", false, "\(String(describing: hotClassicNoScreen))")
    }
    check("组合键 + autoAppShot=false + 有选字：直接发文字面板",
          TextTriggerPolicy.decideAfterCapture(
            source: .hotKey, text: "选中内容", appShot: nil, autoAppShot: false,
            screenCaptureGranted: true, accessibilityTrusted: true
          ) == .openPanel(text: "选中内容", screenshot: nil, notice: nil))
    let comboShot = AppShotResult(url: URL(fileURLWithPath: "/tmp/combo-shot-demo.png"), kind: .window(title: "Demo"), windowTitle: "Demo")
    check("组合键自动截图模式：有图有字同开面板、有图无字带图开面板",
          TextTriggerPolicy.decideAfterCapture(
            source: .hotKey, text: "重点", appShot: comboShot, autoAppShot: true,
            screenCaptureGranted: true, accessibilityTrusted: true
          ) == .openPanel(text: "重点", screenshot: comboShot, notice: nil)
            && TextTriggerPolicy.decideAfterCapture(
                source: .hotKey, text: "", appShot: comboShot, autoAppShot: true,
                screenCaptureGranted: true, accessibilityTrusted: true
            ) == .openPanel(text: "", screenshot: comboShot, notice: nil))
    testDefaults.removeObject(forKey: "triggerShortcut")
}

// 9.4b TextTriggerCoordinator 组合键端到端：无图无字不弹空面板、autoAppShot=false 无字进框选
do {
    let comboShot = AppShotResult(url: URL(fileURLWithPath: "/tmp/combo-shot-demo.png"), kind: .window(title: "Demo"), windowTitle: "Demo")
    // 组合键 + autoAppShot=false + 读到空选字：进框选截图
    var openedPanels = 0
    var startedShots = 0
    var notifications = 0
    let comboClassic = TextTriggerCoordinator(
        isBlocked: { false },
        isAccessibilityTrusted: { true },
        isScreenCaptureGranted: { true },
        isAutoAppShotEnabled: { false },
        promptAccessibility: {},
        readSelection: { _, _, _ in nil },
        openPanel: { _, _, _, _ in openedPanels += 1 },
        startScreenshot: { _ in startedShots += 1 },
        notify: { _, _ in notifications += 1 }
    )
    comboClassic.trigger(source: .hotKey, isFrontmostSelf: false)
    let classicDeadline = Date().addingTimeInterval(1.0)
    while comboClassic.isReading && Date() < classicDeadline {
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
    }
    check("组合键 + autoAppShot=false + 无选字：进框选截图、不弹空面板",
          openedPanels == 0 && startedShots == 1 && notifications == 0 && !comboClassic.isReading)

    // 组合键 + autoAppShot=true + 截图失败 + 选字为空：notifyOnly，绝不 openPanel
    var failedPanels = 0
    var failedShots = 0
    var failedNotices: [(String, String)] = []
    let comboAutoFail = TextTriggerCoordinator(
        isBlocked: { false },
        isAccessibilityTrusted: { true },
        isScreenCaptureGranted: { true },
        isAutoAppShotEnabled: { true },
        promptAccessibility: {},
        readSelection: { _, _, _ in "" },
        captureAppShot: { _, _ in nil },
        openPanel: { _, _, _, _ in failedPanels += 1 },
        startScreenshot: { _ in failedShots += 1 },
        notify: { title, message in failedNotices.append((title, message)) }
    )
    comboAutoFail.trigger(source: .hotKey, isFrontmostSelf: false)
    let failDeadline = Date().addingTimeInterval(1.0)
    while comboAutoFail.isReading && Date() < failDeadline {
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
    }
    check("组合键 + autoAppShot=true + 截图与选字都失败：只发轻量通知、绝不弹空面板",
          failedPanels == 0 && failedShots == 0 && failedNotices.count == 1
            && failedNotices[0].1.contains("框选截图") && !comboAutoFail.isReading)

    // 组合键 + autoAppShot=true + 只有截图成功：带图开面板
    var shotOnlyText: String?
    var shotOnlyShot: AppShotResult?
    var shotOnlyOpened = false
    let comboShotOnly = TextTriggerCoordinator(
        isBlocked: { false },
        isAccessibilityTrusted: { true },
        isScreenCaptureGranted: { true },
        isAutoAppShotEnabled: { true },
        promptAccessibility: {},
        readSelection: { _, _, _ in nil },
        captureAppShot: { _, _ in comboShot },
        openPanel: { text, shot, _, _ in
            shotOnlyOpened = true
            shotOnlyText = text
            shotOnlyShot = shot
        },
        startScreenshot: { _ in },
        notify: { _, _ in }
    )
    comboShotOnly.trigger(source: .hotKey, isFrontmostSelf: false)
    let shotDeadline = Date().addingTimeInterval(1.0)
    while comboShotOnly.isReading && Date() < shotDeadline {
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
    }
    check("组合键 + autoAppShot=true + 仅截图成功：带图开面板（不弹空面板）",
          shotOnlyOpened && shotOnlyText == "" && shotOnlyShot != nil && !comboShotOnly.isReading)

    // 组合键 + 无任何权限：早期只发通知，不弹面板也不提示辅助功能授权
    var noPermPanels = 0
    var noPermPrompts = 0
    var noPermNotices: [(String, String)] = []
    let comboNoPerm = TextTriggerCoordinator(
        isBlocked: { false },
        isAccessibilityTrusted: { false },
        isScreenCaptureGranted: { false },
        isAutoAppShotEnabled: { false },
        promptAccessibility: { noPermPrompts += 1 },
        readSelection: { _, _, _ in nil },
        openPanel: { _, _, _, _ in noPermPanels += 1 },
        startScreenshot: { _ in },
        notify: { title, message in noPermNotices.append((title, message)) }
    )
    comboNoPerm.trigger(source: .hotKey, isFrontmostSelf: false)
    check("组合键 + 无辅助功能/无录屏权限：只发轻量通知、不弹空面板、不弹辅助功能授权提示",
          noPermPanels == 0 && noPermPrompts == 0 && noPermNotices.count == 1
            && noPermNotices[0].1.contains("屏幕录制"))
}

// 9.5 Dashboard 文案跟随当前快捷键，并按 monitor.status 显示真实冲突/失败状态
do {
    let dashDir = v22TmpDir.appendingPathComponent("dash-shortcut")
    try? fm.createDirectory(at: dashDir, withIntermediateDirectories: true)
    let shortcutDash = DashboardWindowController(
        historyStore: HistoryStore(directory: dashDir.appendingPathComponent("outbox")),
        launchAgentManager: LaunchAgentManager(agentsDirectory: dashDir.appendingPathComponent("LaunchAgents")),
        configURL: dashDir.appendingPathComponent("config.json"),
        botsProvider: { [] },
        accessibilityProvider: { true },
        screenCaptureProvider: { true },
        sweepHandler: { completion in
            completion(SendOutcome(code: 0, stderr: "", stdout: "", timedOut: false))
        },
        historyLoadQueue: nil
    )
    shortcutDash.prepareOffscreenForTesting()

    testDefaults.set("double-command", forKey: "triggerShortcut")
    shortcutDash.refreshAll()
    check("Dashboard 双击 ⌘ 配置：状态条与提示跟随显示双击 ⌘",
          shortcutDash.testStatusBannerText.contains("双击 ⌘")
            && shortcutDash.testShortcutHintText.contains("双击 ⌘")
            && shortcutDash.testAutoAppShotNoteText.contains("双击 ⌘"),
          shortcutDash.testStatusBannerText)

    testDefaults.set("⌥⌘J", forKey: "triggerShortcut")
    shortcutDash.refreshAll()
    check("Dashboard 组合键配置：状态条与提示跟随显示 ⌥⌘J，并说明不需要辅助功能",
          shortcutDash.testStatusBannerText.contains("⌥⌘J")
            && shortcutDash.testStatusBannerText.contains("全局热键")
            && shortcutDash.testShortcutHintText.contains("⌥⌘J")
            && shortcutDash.testPermissionNoteText.contains("不需要辅助功能"),
          shortcutDash.testStatusBannerText)
    testDefaults.removeObject(forKey: "triggerShortcut")
    shortcutDash.refreshAll()

    var providerStatus: TriggerShortcutStatus?
    let monitorDash = DashboardWindowController(
        historyStore: HistoryStore(directory: dashDir.appendingPathComponent("outbox")),
        launchAgentManager: LaunchAgentManager(agentsDirectory: dashDir.appendingPathComponent("LaunchAgents")),
        configURL: dashDir.appendingPathComponent("config.json"),
        botsProvider: { [] },
        accessibilityProvider: { true },
        screenCaptureProvider: { true },
        sweepHandler: { completion in
            completion(SendOutcome(code: 0, stderr: "", stdout: "", timedOut: false))
        },
        historyLoadQueue: nil,
        shortcutStatusProvider: { providerStatus }
    )
    monitorDash.prepareOffscreenForTesting()
    testDefaults.set("double-option", forKey: "triggerShortcut")
    providerStatus = .conflict(
        .hotKey(HotKeySpec.parse("⌥⌘J")!),
        message: "⌥⌘J 已被其他程序或 macOS 系统快捷键占用（status=-9878），请换一个快捷键；已保留上一个可用快捷键：双击 ⌥。"
    )
    monitorDash.refreshAll()
    check("Dashboard monitor.status=conflict：状态条显示冲突原因，不再谎称监听已激活；提示合并冲突信息",
          monitorDash.testStatusBannerText.contains("冲突")
            && monitorDash.testStatusBannerText.contains("占用")
            && monitorDash.testStatusBannerText.contains("-9878")
            && !monitorDash.testStatusBannerText.contains("监听已激活")
            && monitorDash.testShortcutHintText.contains("快捷键状态")
            && monitorDash.testShortcutHintText.contains("占用"),
          monitorDash.testStatusBannerText)

    providerStatus = .error(.hotKey(HotKeySpec.parse("⌥⌘J")!), message: "⌥⌘J 注册失败（status=-50）。")
    monitorDash.refreshAll()
    check("Dashboard monitor.status=error：状态条显示不可用与失败原因",
          monitorDash.testStatusBannerText.contains("不可用")
            && monitorDash.testStatusBannerText.contains("-50")
            && !monitorDash.testStatusBannerText.contains("监听已激活")
            && monitorDash.testShortcutHintText.contains("-50"),
          monitorDash.testStatusBannerText)

    providerStatus = .active(.hotKey(HotKeySpec.parse("⌥⌘J")!), message: "⌥⌘J 已生效（Carbon 全局热键，无需辅助功能权限）。")
    testDefaults.set("⌥⌘J", forKey: "triggerShortcut")
    monitorDash.refreshAll()
    check("Dashboard monitor.status=active：状态条显示当前快捷键已激活且不残留冲突提示",
          monitorDash.testStatusBannerText.contains("⌥⌘J")
            && monitorDash.testStatusBannerText.contains("监听已激活")
            && !monitorDash.testStatusBannerText.contains("冲突")
            && !monitorDash.testShortcutHintText.contains("快捷键状态"),
          monitorDash.testStatusBannerText)
    testDefaults.removeObject(forKey: "triggerShortcut")
    monitorDash.refreshAll()
}

// 9.6 HelperCLI --status-json 快捷键与注册状态、--set-pref triggerShortcut 校验/通知/等待确认、热更新观察者
do {
    let scShortcutSuite = "com.onorca.a2orca.test.shortcut.\(ProcessInfo.processInfo.processIdentifier).\(UUID().uuidString)"
    let scDefaults = UserDefaults(suiteName: scShortcutSuite)!
    scDefaults.removePersistentDomain(forName: scShortcutSuite)
    let tmpDir = fm.temporaryDirectory.appendingPathComponent("a2orca-sc-shortcut-\(UUID().uuidString)")
    try? fm.createDirectory(at: tmpDir, withIntermediateDirectories: true)
    defer {
        scDefaults.removePersistentDomain(forName: scShortcutSuite)
        try? fm.removeItem(at: tmpDir)
    }
    let statusFile = tmpDir.appendingPathComponent("helper-status.json")
    var posted: [(name: String, object: String?)] = []
    let fixed = Date(timeIntervalSince1970: 1_800_000_000)
    let deps = HelperCLIDependencies(
        versionProvider: { "3.5.0" },
        bundleIdentifierProvider: { "com.onorca.entry" },
        runningPidsProvider: { _ in [4242] },
        nowProvider: { fixed },
        postDistributedNotification: { name, obj in posted.append((name, obj)) },
        openPrivacyPane: { _ in }
    )
    let opts = HelperCLIOptions(
        defaultsSuite: scShortcutSuite,
        configPath: tmpDir.appendingPathComponent("config.json").path,
        launchAgentDir: tmpDir.appendingPathComponent("LaunchAgents").path,
        statusFilePath: statusFile.path
    )

    func statusSettings() -> [String: Any]? {
        let res = HelperCLI.execute(command: .statusJSON, options: opts, dependencies: deps)
        let line = res.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        let obj = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any]
        return obj?["settings"] as? [String: Any]
    }

    try? HelperStatusStore.writeLiveSnapshot(
        pid: 4242,
        version: "3.5.0",
        bundleIdentifier: "com.onorca.entry",
        accessibilityTrusted: true,
        screenCaptureGranted: true,
        triggerShortcut: "⌥⌘J",
        triggerShortcutStatus: "active",
        triggerShortcutMessage: "⌥⌘J 已生效（Carbon 全局热键，无需辅助功能权限）。",
        now: fixed,
        to: statusFile
    )
    let activeSet = statusSettings()
    check("--status-json settings 输出当前快捷键及 active 状态与中文提示",
          activeSet?["triggerShortcut"] as? String == "⌥⌘J"
            && activeSet?["triggerShortcutDisplay"] as? String == "⌥⌘J"
            && activeSet?["triggerShortcutStatus"] as? String == "active"
            && (activeSet?["triggerShortcutMessage"] as? String)?.contains("已生效") == true)

    try? HelperStatusStore.writeLiveSnapshot(
        pid: 4242,
        version: "3.5.0",
        bundleIdentifier: "com.onorca.entry",
        accessibilityTrusted: true,
        screenCaptureGranted: true,
        triggerShortcut: "double-option",
        triggerShortcutStatus: "conflict",
        triggerShortcutMessage: "⌥⌘O 已被其他程序占用；已回退并保留上一个可用快捷键：双击 ⌥。",
        now: fixed,
        to: statusFile
    )
    let conflictSet = statusSettings()
    check("--status-json settings 输出 conflict 状态与回退提示",
          conflictSet?["triggerShortcutStatus"] as? String == "conflict"
            && (conflictSet?["triggerShortcutMessage"] as? String)?.contains("占用") == true)

    try? HelperStatusStore.writeLiveSnapshot(
        pid: 4242,
        version: "3.5.0",
        bundleIdentifier: "com.onorca.entry",
        accessibilityTrusted: false,
        screenCaptureGranted: true,
        triggerShortcut: "double-option",
        triggerShortcutStatus: "error",
        triggerShortcutMessage: "双击 ⌥ 需要辅助功能权限。",
        now: fixed,
        to: statusFile
    )
    let errorSet = statusSettings()
    check("--status-json settings 输出 error 状态与提示",
          errorSet?["triggerShortcutStatus"] as? String == "error"
            && (errorSet?["triggerShortcutMessage"] as? String)?.contains("辅助功能") == true)

    let notifyOpts = HelperCLIOptions(
        defaultsSuite: scShortcutSuite,
        launchAgentDir: tmpDir.appendingPathComponent("LaunchAgents").path,
        notifyNameOverride: "com.onorca.a2orca.test.shortcut.prefs"
    )
    let setShortcut = HelperCLI.execute(
        command: .setPref(keyRaw: "triggerShortcut", valueRaw: "option+command+j"),
        options: notifyOpts,
        dependencies: deps
    )
    check("--set-pref triggerShortcut 持久化规范写法并广播 triggerShortcut=⌥⌘J",
          setShortcut.exitCode == 0
            && scDefaults.string(forKey: "triggerShortcut") == "⌥⌘J"
            && posted.last?.object == "triggerShortcut=⌥⌘J",
          "\(setShortcut.exitCode) \(String(describing: posted.last))")
    let badShortcut = HelperCLI.execute(
        command: .setPref(keyRaw: "triggerShortcut", valueRaw: "hyper+O"),
        options: opts,
        dependencies: deps
    )
    let missingShortcut = HelperCLI.execute(
        command: .setPref(keyRaw: "triggerShortcut", valueRaw: nil),
        options: opts,
        dependencies: deps
    )
    let reservedShortcut = HelperCLI.execute(
        command: .setPref(keyRaw: "triggerShortcut", valueRaw: "option+command+space"),
        options: notifyOpts,
        dependencies: deps
    )
    check("--set-pref triggerShortcut 拒绝非法值、缺参数与系统占用组合且不改动原设置",
          badShortcut.exitCode != 0 && !badShortcut.stderr.isEmpty
            && missingShortcut.exitCode != 0 && !missingShortcut.stderr.isEmpty
            && reservedShortcut.exitCode == 2 && reservedShortcut.stderr.contains("系统占用")
            && scDefaults.string(forKey: "triggerShortcut") == "⌥⌘J")

    // 非隔离路径（不传 --defaults-suite / --launch-agent-dir）：等待运行中 Helper 确认 + 失败/超时回滚
    do {
        let waitStatus = tmpDir.appendingPathComponent("helper-status-wait.json")
        let waitBundle = "com.onorca.entry.test.wait.\(UUID().uuidString)"
        var waitPosts: [(name: String, object: String?)] = []
        var helperReply: (() -> Void)?
        let waitDeps = HelperCLIDependencies(
            versionProvider: { "3.5.0" },
            bundleIdentifierProvider: { waitBundle },
            runningPidsProvider: { _ in [5151] },
            nowProvider: { Date() },
            postDistributedNotification: { name, obj in
                waitPosts.append((name, obj))
                if obj == "triggerShortcut=⌥⌘J" { helperReply?() }
            },
            openPrivacyPane: { _ in },
            sleepFor: { _ in usleep(2_000) }
        )
        let waitOpts = HelperCLIOptions(
            statusFilePath: waitStatus.path,
            bundleIdOverride: waitBundle,
            shortcutConfirmTimeout: 0.15
        )
        check("等待路径测试配置为非隔离", !waitOpts.isIsolated)

        // 1) 成功：Helper 上报期望值 active 且时间戳落在请求之后
        testDefaults.set("double-command", forKey: "triggerShortcut")
        try? fm.removeItem(at: waitStatus)
        waitPosts.removeAll()
        helperReply = {
            try? HelperStatusStore.writeLiveSnapshot(
                pid: 5151,
                version: "3.5.0",
                bundleIdentifier: waitBundle,
                accessibilityTrusted: true,
                screenCaptureGranted: true,
                triggerShortcut: "⌥⌘J",
                triggerShortcutStatus: "active",
                triggerShortcutMessage: "⌥⌘J 已生效（Carbon 全局热键，无需辅助功能权限）。",
                now: Date().addingTimeInterval(0.01),
                to: waitStatus
            )
        }
        let confirmed = HelperCLI.execute(
            command: .setPref(keyRaw: "triggerShortcut", valueRaw: "option+command+j"),
            options: waitOpts,
            dependencies: waitDeps
        )
        check("非隔离 --set-pref 等待路径：期望值+时间戳+active 状态匹配才确认成功",
              confirmed.exitCode == 0
                && confirmed.stdout.contains("⌥⌘J")
                && testDefaults.string(forKey: "triggerShortcut") == "⌥⌘J"
                && waitPosts.count == 1
                && waitPosts.first?.object == "triggerShortcut=⌥⌘J",
              "\(confirmed.exitCode) \(confirmed.stderr)")

        // 2) 复现复审误判：15s 定时器写入旧 double-command active（时间戳新、值不是期望）→ 不得判成功
        testDefaults.set("double-command", forKey: "triggerShortcut")
        try? fm.removeItem(at: waitStatus)
        waitPosts.removeAll()
        helperReply = {
            try? HelperStatusStore.writeLiveSnapshot(
                pid: 5151,
                version: "3.5.0",
                bundleIdentifier: waitBundle,
                accessibilityTrusted: true,
                screenCaptureGranted: true,
                triggerShortcut: "double-command",
                triggerShortcutStatus: "active",
                triggerShortcutMessage: "双击 ⌘ 已生效（需要辅助功能权限，已授权）。",
                now: Date().addingTimeInterval(0.01),
                to: waitStatus
            )
        }
        let staleActive = HelperCLI.execute(
            command: .setPref(keyRaw: "triggerShortcut", valueRaw: "option+command+j"),
            options: waitOpts,
            dependencies: waitDeps
        )
        check("非隔离 --set-pref 等待路径：15s 定时写入的旧 active 记录不被误判为成功，超时回滚并返回非 0",
              staleActive.exitCode == 1
                && staleActive.stderr.contains("回滚")
                && testDefaults.string(forKey: "triggerShortcut") == "double-command"
                && waitPosts.count == 2
                && waitPosts.last?.object == "triggerShortcut=double-command",
              "\(staleActive.exitCode) \(staleActive.stderr) posts=\(waitPosts.count)")

        // 3) 冲突：Helper 明确上报 conflict 且指向本次期望快捷键 → 立即失败并回滚 Settings
        testDefaults.set("double-command", forKey: "triggerShortcut")
        try? fm.removeItem(at: waitStatus)
        waitPosts.removeAll()
        helperReply = {
            try? HelperStatusStore.writeLiveSnapshot(
                pid: 5151,
                version: "3.5.0",
                bundleIdentifier: waitBundle,
                accessibilityTrusted: true,
                screenCaptureGranted: true,
                triggerShortcut: "double-command",
                triggerShortcutStatus: "conflict",
                triggerShortcutMessage: "⌥⌘J 已被其他程序或 macOS 系统快捷键占用（status=-9878），请换一个快捷键；已保留上一个可用快捷键：双击 ⌘。",
                now: Date().addingTimeInterval(0.01),
                to: waitStatus
            )
        }
        let rejected = HelperCLI.execute(
            command: .setPref(keyRaw: "triggerShortcut", valueRaw: "option+command+j"),
            options: waitOpts,
            dependencies: waitDeps
        )
        check("非隔离 --set-pref 等待路径：冲突立即失败、回滚原设置并返回非 0",
              rejected.exitCode == 1
                && rejected.stderr.contains("占用")
                && testDefaults.string(forKey: "triggerShortcut") == "double-command"
                && waitPosts.count == 1,
              "\(rejected.exitCode) \(rejected.stderr)")

        // 4) 超时（Helper 无回应）：回滚 Settings 并补发回滚通知
        testDefaults.set("double-command", forKey: "triggerShortcut")
        try? fm.removeItem(at: waitStatus)
        waitPosts.removeAll()
        helperReply = nil
        let timedOut = HelperCLI.execute(
            command: .setPref(keyRaw: "triggerShortcut", valueRaw: "option+command+j"),
            options: waitOpts,
            dependencies: waitDeps
        )
        check("非隔离 --set-pref 等待路径：Helper 无回应超时后回滚 Settings 并补发回滚通知",
              timedOut.exitCode == 1
                && timedOut.stderr.contains("回滚")
                && testDefaults.string(forKey: "triggerShortcut") == "double-command"
                && waitPosts.count == 2
                && waitPosts.last?.object == "triggerShortcut=double-command",
              "\(timedOut.exitCode) \(waitPosts)")
        testDefaults.removeObject(forKey: "triggerShortcut")
    }

    // HelperPrefsSyncObserver 热更新 triggerShortcut 字符串
    let hotName = "com.onorca.a2orca.test.shortcut.observer.\(ProcessInfo.processInfo.processIdentifier).\(UUID().uuidString)"
    scDefaults.set("double-option", forKey: "triggerShortcut")
    scDefaults.synchronize()
    var observedChanges = 0
    let observer = HelperPrefsSyncObserver(
        notificationName: hotName,
        defaultsProvider: { scDefaults },
        onPrefsChanged: { _ in observedChanges += 1 }
    )
    DistributedNotificationCenter.default().postNotificationName(
        Notification.Name(hotName),
        object: "triggerShortcut=double-command",
        userInfo: nil,
        deliverImmediately: true
    )
    let deadline = Date().addingTimeInterval(1.0)
    while observedChanges == 0 && Date() < deadline {
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
    }
    observer.stop()
    check("HelperPrefsSyncObserver 收到 triggerShortcut 字符串通知后热更新设置",
          observedChanges == 1 && scDefaults.string(forKey: "triggerShortcut") == "double-command",
          "changes=\(observedChanges) stored=\(String(describing: scDefaults.string(forKey: "triggerShortcut")))")
}

// =========================================================================
// [10] A2Orca 3.5.1：ComposePanel 顶部窗口按钮（关闭 / 最小化 / 最大化·还原）
// =========================================================================
print("")
print("[10] 3.5.1 ComposePanel 窗口按钮：关闭 / 最小化 / 最大化·还原")

do {
    let pngBase64 = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg=="
    let windowPng = v22TmpDir.appendingPathComponent("window-351.png")
    if let data = Data(base64Encoded: pngBase64) { try? data.write(to: windowPng) }
    let bots = [
        BotInfo(name: "主", directory: v22TmpDir.appendingPathComponent("win-b1")),
        BotInfo(name: "开发", directory: v22TmpDir.appendingPathComponent("win-b2")),
    ]
    let windowText = (1...24).map { "窗口文字第 \($0) 行：用于验证最大化后预览区可伸展且文字不截断" }.joined(separator: "\n")
    let selectedText = (1...10).map { "选中文字第 \($0) 行：用于验证最大化后选字卡片高度可伸展" }.joined(separator: "\n")
    let visible = CGRect(x: 0, y: 0, width: 1440, height: 900)

    func makeWindowTestController(
        screenshot: URL? = nil,
        appshot: AppShotContext? = nil,
        sendHandler: ComposePanelController.SendHandler? = nil
    ) -> (ComposePanelController, SpyPanelDelegate) {
        let ctx = ComposeContext(
            sourceAppName: "Safari",
            sourceAppIcon: nil,
            text: selectedText,
            screenshot: screenshot,
            screenshotKind: screenshot == nil ? .regionSelection : .window(title: "Long Window"),
            windowTitle: screenshot == nil ? "" : "Long Window",
            initialInstruction: "",
            bots: bots,
            initialBot: "主",
            notice: nil,
            restoreApp: nil,
            appshot: appshot
        )
        let ctrl = ComposePanelController(context: ctx, sendHandler: sendHandler)
        let spy = SpyPanelDelegate()
        ctrl.delegate = spy
        ctrl.prepareOffscreenForTesting()
        ctrl.testVisibleFrameOverride = visible
        return (ctrl, spy)
    }

    // 10.1 三按钮存在、tooltip、22×22 点击热区、位于顶部且不遮挡/不越界
    do {
        let (controller, _) = makeWindowTestController()
        let panel = controller.testPanel
        panel.setFrameOrigin(CGPoint(x: 300, y: 200))
        panel.layoutIfNeeded()
        let buttons = controller.testWindowControlButtons
        check("3.5.1 顶部三按钮齐全（关闭 / 最小化 / 最大化）且默认可用",
              buttons.count == 3 && buttons.allSatisfy { !$0.isHidden && $0.isEnabled && $0.superview != nil },
              "count=\(buttons.count) enabled=\(buttons.map(\.isEnabled))")
        check("3.5.1 三按钮 tooltip 清晰写明关闭 / 最小化 / 最大化",
              controller.testCloseWindowButton.toolTip?.contains("关闭") == true
                && controller.testMinimizeWindowButton.toolTip?.contains("最小化") == true
                && controller.testZoomWindowButton.toolTip?.contains("最大化") == true,
              "tips=\(buttons.map { $0.toolTip ?? "nil" })")
        let frames = [controller.testCloseButtonFrameInPanel, controller.testMinimizeButtonFrameInPanel, controller.testZoomButtonFrameInPanel]
        let contentBounds = panel.contentView?.bounds ?? .zero
        let instructionFrame = controller.testInstructionTextView.convert(controller.testInstructionTextView.bounds, to: panel.contentView)
        check("3.5.1 三按钮热区均 >= 22×22 且从左到右排列在面板顶部不越界",
              frames.allSatisfy { $0.width >= 22 && $0.height >= 22 }
                && frames[0].maxX <= frames[1].minX + 0.5
                && frames[1].maxX <= frames[2].minX + 0.5
                && frames.allSatisfy { $0.minX >= contentBounds.minX + 12 && $0.maxX <= contentBounds.maxX - 12 }
                && frames.allSatisfy { $0.minY >= contentBounds.maxY - 60 && $0.maxY <= contentBounds.maxY - 12 },
              "frames=\(frames) bounds=\(contentBounds)")
        check("3.5.1 三按钮不遮挡指令输入框与现有内容",
              frames.allSatisfy { !$0.intersects(instructionFrame) },
              "buttons=\(frames) instruction=\(instructionFrame)")
    }

    // 10.2 关闭：正常走 cancel() 清理与焦点归还；发送中禁用并返回 blockedWhileSending，草稿不丢
    do {
        let (controller, spy) = makeWindowTestController()
        controller.testCloseWindowButton.performClick(nil)
        check("3.5.1 点击关闭按钮与 Esc/取消同语义：走 cancel 清理路径",
              spy.cancelCount == 1 && controller.isCancelled,
              "cancel=\(spy.cancelCount) cancelled=\(controller.isCancelled)")
    }

    do {
        var pending: ((SendOutcome) -> Void)?
        let (controller, spy) = makeWindowTestController { _, completion in pending = completion }
        let tv = controller.testInstructionTextView
        tv.string = "发送中的草稿不能丢"
        controller.testSendButton.performClick(nil)
        check("3.5.1 发送中三窗口按钮全部禁用且 tooltip 标明发送中",
              controller.isSending
                && controller.testWindowControlButtons.allSatisfy { !$0.isEnabled }
                && controller.testCloseWindowButton.toolTip?.contains("发送中") == true
                && controller.testMinimizeWindowButton.toolTip?.contains("发送中") == true
                && controller.testZoomWindowButton.toolTip?.contains("发送中") == true,
              "sending=\(controller.isSending) tips=\(controller.testWindowControlButtons.map { $0.toolTip ?? "nil" })")
        controller.testCloseWindowButton.performClick(nil)
        let closeResult = controller.requestWindowClose()
        check("3.5.1 发送中点关闭按钮被拦截（blockedWhileSending），不 cancel 且草稿完整",
              closeResult == .blockedWhileSending
                && spy.cancelCount == 0 && !controller.isCancelled && controller.isSending
                && tv.string == "发送中的草稿不能丢"
                && controller.testStatusText.contains("发送中"),
              "result=\(closeResult) cancel=\(spy.cancelCount) status=\(controller.testStatusText)")
        check("3.5.1 发送中最小化/最大化均被禁用且不会改状态",
              !controller.minimize() && !controller.testIsMinimized && !controller.toggleZoom() && !controller.testIsZoomed)
        pending?(SendOutcome(code: 1, stderr: "模拟失败", stdout: "", timedOut: false))
        let deadline = Date().addingTimeInterval(2.0)
        while controller.isSending && Date() < deadline {
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
        }
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        check("3.5.1 发送失败后窗口按钮恢复可用且草稿仍在，再点关闭走 cancel",
              !controller.isSending
                && controller.testWindowControlButtons.allSatisfy { $0.isEnabled }
                && controller.testZoomWindowButton.toolTip == "最大化到当前屏幕"
                && tv.string == "发送中的草稿不能丢"
                && controller.testStatusText.contains("模拟失败"),
              "enabled=\(controller.testWindowControlButtons.map(\.isEnabled)) status=\(controller.testStatusText)")
        controller.testCloseWindowButton.performClick(nil)
        check("3.5.1 失败后点击关闭按钮正常触发 cancel", spy.cancelCount == 1 && controller.isCancelled)
    }

    // 10.3 最小化：真正收起（保留草稿/截图/不 cancel、移除 Esc 监听）；恢复时按当前屏重新夹取，不被旧 frame 困惑
    do {
        let shot = windowPng
        let appshot = AppShotContext(appName: "Safari", bundleId: "com.apple.Safari", windowTitle: "Long Window", axStatus: .ok, axText: windowText)
        let (controller, spy) = makeWindowTestController(screenshot: shot, appshot: appshot)
        let panel = controller.testPanel
        panel.setFrameOrigin(CGPoint(x: 200, y: 200))
        controller.testInstructionTextView.string = "最小化保留这段草稿"
        let beforeSize = panel.frame.size
        controller.testMinimizeWindowButton.performClick(nil)
        check("3.5.1 最小化真正收起面板：不 cancel、保留草稿与截图、移除 Esc 监听",
              controller.testIsMinimized
                && !controller.isCancelled
                && spy.cancelCount == 0
                && controller.testInstructionTextView.string == "最小化保留这段草稿"
                && controller.testCurrentScreenshotURL == shot
                && !controller.hasActiveEscapeMonitor,
              "minimized=\(controller.testIsMinimized) cancel=\(spy.cancelCount) shot=\(String(describing: controller.testCurrentScreenshotURL))")
        check("3.5.1 最小化后仍可再次最小化幂等，非系统 miniaturize 状态",
              controller.minimize() && !panel.isMiniaturized)
        // 模拟收起后屏幕布局变化：把面板当前屏换成左侧副屏，旧 frame 完全不在新屏内，恢复必须夹回新屏 visibleFrame
        let otherScreen = CGRect(x: -1920, y: 0, width: 1920, height: 1080)
        controller.testVisibleFrameOverride = otherScreen
        let restored = controller.restoreFromMinimize()
        let restoredFrame = panel.frame
        check("3.5.1 最小化后从当前屏再次唤起恢复：未留在最小化态、默认 460 宽且夹回当前屏 visibleFrame",
              restored && !controller.testIsMinimized && !panel.isMiniaturized
                && abs(restoredFrame.width - 460) < 0.5
                && abs(restoredFrame.height - beforeSize.height) < 1.0
                && restoredFrame.minX >= otherScreen.minX + 8 - 0.5
                && restoredFrame.maxX <= otherScreen.maxX - 8 + 0.5
                && restoredFrame.minY >= otherScreen.minY + 8 - 0.5
                && restoredFrame.maxY <= otherScreen.maxY - 8 + 0.5
                && controller.testInstructionTextView.string == "最小化保留这段草稿"
                && controller.testCurrentScreenshotURL == shot,
              "frame=\(restoredFrame) other=\(otherScreen) sizeBefore=\(beforeSize)")
        check("3.5.1 恢复后 Esc 监听已装回、窗口按钮可用，且再次 restoreFromMinimize 返回 false（不重复激活）",
              controller.hasActiveEscapeMonitor
                && controller.testWindowControlButtons.allSatisfy(\.isEnabled)
                && !controller.restoreFromMinimize())
        controller.testVisibleFrameOverride = visible
    }

    // 10.3b 最大化状态下最小化再恢复：仍保持最大化并重新适配当前屏，随后可正常还原
    do {
        let (controller, _) = makeWindowTestController()
        controller.toggleZoom()
        check("3.5.1 最大化后最小化：状态保留", controller.testIsZoomed && controller.minimize() && controller.testIsMinimized)
        let newVisible = CGRect(x: 0, y: 0, width: 1280, height: 800)
        controller.testVisibleFrameOverride = newVisible
        _ = controller.restoreFromMinimize()
        let expected = ComposePanelController.zoomedFrame(in: newVisible)
        check("3.5.1 最大化中最小化再恢复：按当前屏重新最大化且仍在最大化态",
              controller.testIsZoomed && !controller.testIsMinimized
                && abs(controller.testPanel.frame.width - expected.width) < 0.5
                && abs(controller.testPanel.frame.height - expected.height) < 0.5
                && abs(controller.testPanel.frame.minX - expected.minX) < 0.5,
              "frame=\(controller.testPanel.frame) expected=\(expected)")
        controller.testVisibleFrameOverride = visible
    }

    // 10.4 最大化/还原：铺满当前屏 visibleFrame 留边距；输入框/窗口文字/选字/截图预览伸展；还原 460 宽自适应高度
    do {
        let shot = windowPng
        let appshot = AppShotContext(appName: "Safari", bundleId: "com.apple.Safari", windowTitle: "Long Window", axStatus: .ok, axText: windowText)
        var pending: ((SendOutcome) -> Void)?
        let (controller, spy) = makeWindowTestController(screenshot: shot, appshot: appshot) { _, completion in
            pending = completion
        }
        let panel = controller.testPanel
        panel.setFrameOrigin(CGPoint(x: 300, y: 200))
        panel.layoutIfNeeded()
        controller.testInstructionTextView.string = "最大化后保留的指令草稿"
        let initialFrame = panel.frame
        let initialInstructionHeight = controller.testInstructionScrollHeight
        let initialInstructionWidth = controller.testInstructionScrollWidth
        let initialContentHeight = controller.testContentScrollHeight
        let initialContentWidth = controller.testContentScrollWidth
        let initialWindowTextHeight = controller.testWindowTextPreviewHeight
        let initialWindowTextWidth = controller.testWindowTextPreviewWidth
        let initialThumbSize = controller.testScreenshotThumbView?.frame.size ?? .zero
        let initialPreviewRowWidth = controller.testScreenshotPreviewRow?.frame.width ?? 0
        check("3.5.1 默认面板 460 宽自适应高度且各预览区基准高度合理",
              abs(initialFrame.width - 460) < 0.5
                && initialFrame.height > 120
                && abs(initialInstructionHeight - 78) < 0.5
                && initialContentHeight >= 44
                && abs(initialWindowTextHeight - 72) < 0.5
                && initialThumbSize.width > 0 && initialThumbSize.height > 0,
              "frame=\(initialFrame) instr=\(initialInstructionHeight) content=\(initialContentHeight) windowText=\(initialWindowTextHeight) thumb=\(initialThumbSize)")

        controller.testZoomWindowButton.performClick(nil)
        panel.layoutIfNeeded()
        let zoomedFrame = panel.frame
        let expectedZoom = ComposePanelController.zoomedFrame(in: visible)
        check("3.5.1 点击最大化：面板放大到当前屏 visibleFrame（12pt 边距，不盖菜单栏/程序坞）",
              controller.testIsZoomed
                && abs(zoomedFrame.minX - expectedZoom.minX) < 0.5
                && abs(zoomedFrame.minY - expectedZoom.minY) < 0.5
                && abs(zoomedFrame.width - expectedZoom.width) < 0.5
                && abs(zoomedFrame.height - expectedZoom.height) < 0.5
                && zoomedFrame.width > initialFrame.width + 100
                && zoomedFrame.height > initialFrame.height,
              "zoomed=\(zoomedFrame) expected=\(expectedZoom) initial=\(initialFrame)")
        check("3.5.1 最大化后 tooltip 变为还原，关闭/最小化提示保持",
              controller.testZoomWindowButton.toolTip == "还原窗口"
                && controller.testCloseWindowButton.toolTip == "关闭（Esc）"
                && controller.testMinimizeWindowButton.toolTip?.contains("最小化") == true,
              "tips=\(controller.testWindowControlButtons.map { $0.toolTip ?? "nil" })")
        let zoomedInstructionHeight = controller.testInstructionScrollHeight
        let zoomedInstructionWidth = controller.testInstructionScrollWidth
        let zoomedContentHeight = controller.testContentScrollHeight
        let zoomedContentWidth = controller.testContentScrollWidth
        let zoomedWindowTextHeight = controller.testWindowTextPreviewHeight
        let zoomedWindowTextWidth = controller.testWindowTextPreviewWidth
        let zoomedThumbSize = controller.testScreenshotThumbView?.frame.size ?? .zero
        let zoomedPreviewRowWidth = controller.testScreenshotPreviewRow?.frame.width ?? 0
        check("3.5.1 最大化后指令框 / 选字 / 窗口文字 / 截图预览均伸展（宽度与高度同步增长）",
              zoomedInstructionHeight > initialInstructionHeight + 40
                && zoomedInstructionWidth > initialInstructionWidth + 400
                && zoomedContentHeight > initialContentHeight + 20
                && zoomedContentWidth > initialContentWidth + 400
                && zoomedWindowTextHeight > initialWindowTextHeight + 40
                && zoomedWindowTextWidth > initialWindowTextWidth + 400
                && zoomedThumbSize.width > initialThumbSize.width
                && zoomedThumbSize.height > initialThumbSize.height
                && zoomedPreviewRowWidth > initialPreviewRowWidth + 400,
              "instr=\(initialInstructionWidth)x\(initialInstructionHeight)->\(zoomedInstructionWidth)x\(zoomedInstructionHeight) content=\(initialContentWidth)x\(initialContentHeight)->\(zoomedContentWidth)x\(zoomedContentHeight) windowText=\(initialWindowTextWidth)x\(initialWindowTextHeight)->\(zoomedWindowTextWidth)x\(zoomedWindowTextHeight) thumb=\(initialThumbSize)->\(zoomedThumbSize)")
        let fitting = panel.contentView?.fittingSize ?? .zero
        let buttonsStillInBounds = [controller.testCloseButtonFrameInPanel, controller.testMinimizeButtonFrameInPanel, controller.testZoomButtonFrameInPanel]
            .allSatisfy { $0.width >= 22 && $0.height >= 22 && $0.maxY <= zoomedFrame.height - 8 && $0.maxX <= zoomedFrame.width - 8 }
        check("3.5.1 最大化布局无约束冲突（fitting 与面板一致）、文字草稿完整且提示不截断",
              abs(fitting.height - zoomedFrame.height) < 1.0
                && abs(fitting.width - zoomedFrame.width) < 1.0
                && controller.testInstructionTextView.string == "最大化后保留的指令草稿"
                && controller.testWindowTextPreviewText == windowText
                && controller.testContentTextView.string == selectedText
                && controller.testRoutingHintFits
                && controller.testShortcutHintFits
                && buttonsStillInBounds,
              "fitting=\(fitting) frame=\(zoomedFrame) routingFits=\(controller.testRoutingHintFits) shortcutFits=\(controller.testShortcutHintFits)")

        // 最大化状态下发送失败展开多行状态，仍不能出现约束冲突或改变最大化 frame
        controller.testSendButton.performClick(nil)
        let multiLineError = "第一行错误详情\n第二行错误详情很长很长很长很长很长很长很长很长\n第三行错误详情"
        pending?(SendOutcome(code: 1, stderr: multiLineError, stdout: "", timedOut: false))
        let deadline = Date().addingTimeInterval(2.0)
        while controller.isSending && Date() < deadline {
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
        }
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        let fitAfterError = panel.contentView?.fittingSize ?? .zero
        check("3.5.1 最大化状态下状态行展开：frame 保持最大化、布局重新分配不冲突",
              controller.testIsZoomed
                && abs(panel.frame.width - expectedZoom.width) < 0.5
                && abs(panel.frame.height - expectedZoom.height) < 0.5
                && abs(fitAfterError.height - panel.frame.height) < 1.0
                && controller.testStatusText.contains("第一行错误详情")
                && controller.testInstructionScrollHeight > 44,
              "frame=\(panel.frame) fitting=\(fitAfterError) status=\(controller.testStatusText)")

        controller.testZoomWindowButton.performClick(nil)
        panel.layoutIfNeeded()
        let restoredFrame = panel.frame
        let restoredFitting = panel.contentView?.fittingSize ?? .zero
        let restoredThumbSize = controller.testScreenshotThumbView?.frame.size ?? .zero
        check("3.5.1 再次点击还原：恢复 460 宽自适应高度（含错误状态高度）、留在当前屏内且预览区回到基准",
              !controller.testIsZoomed
                && abs(restoredFrame.width - 460) < 0.5
                && abs(restoredFrame.height - max(120, restoredFitting.height)) < 1.0
                && abs(restoredFitting.width - 460) < 1.0
                && abs(controller.testInstructionScrollHeight - 78) < 0.5
                && abs(controller.testWindowTextPreviewHeight - 72) < 0.5
                && abs(restoredThumbSize.width - initialThumbSize.width) < 0.5
                && abs(restoredThumbSize.height - initialThumbSize.height) < 0.5
                && restoredFrame.minX >= visible.minX + 8 - 0.5
                && restoredFrame.maxX <= visible.maxX - 8 + 0.5
                && restoredFrame.minY >= visible.minY + 8 - 0.5
                && restoredFrame.maxY <= visible.maxY - 8 + 0.5
                && abs(restoredFrame.minX - initialFrame.minX) < 1.0
                && controller.testZoomWindowButton.toolTip == "最大化到当前屏幕"
                && controller.testInstructionTextView.string == "最大化后保留的指令草稿",
              "frame=\(restoredFrame) fitting=\(restoredFitting) initial=\(initialFrame) instr=\(controller.testInstructionScrollHeight) windowText=\(controller.testWindowTextPreviewHeight) thumb=\(restoredThumbSize)/\(initialThumbSize)")
        check("3.5.1 还原后从最大化态退出未触发 cancel，窗口按钮恢复可用",
              spy.cancelCount == 0 && !controller.isCancelled && controller.testWindowControlButtons.allSatisfy(\.isEnabled))
    }

    // 10.5 纯函数：最大化 frame 夹取边界（极小屏/负坐标副屏）
    do {
        let small = CGRect(x: 100, y: 50, width: 20, height: 20)
        let tiny = ComposePanelController.zoomedFrame(in: small)
        check("3.5.1 zoomedFrame 极小屏安全夹取不出现负宽高",
              tiny.width >= 1 && tiny.height >= 1
                && tiny.minX >= small.minX && tiny.minY >= small.minY
                && tiny.maxX <= small.maxX + 0.001 && tiny.maxY <= small.maxY + 0.001,
              "tiny=\(tiny)")
        let leftScreen = CGRect(x: -1920, y: 0, width: 1920, height: 1080)
        let leftZoom = ComposePanelController.zoomedFrame(in: leftScreen)
        check("3.5.1 zoomedFrame 在负坐标副屏保留 12pt 边距",
              abs(leftZoom.minX - (-1908)) < 0.01
                && abs(leftZoom.minY - 12) < 0.01
                && abs(leftZoom.maxX - (-12)) < 0.01
                && abs(leftZoom.maxY - 1068) < 0.01,
              "leftZoom=\(leftZoom)")
    }

    // 10.6 窗口按钮 hover / pressed 状态与视觉反馈（红黄绿本体 + 深浅色可读）
    do {
        let (controller, _) = makeWindowTestController()
        let closeButton = controller.testCloseWindowButton as! WindowControlButton
        let zoomButton = controller.testZoomWindowButton as! WindowControlButton
        let baseCloseFill = closeButton.testFillColor
        let baseCloseBorder = closeButton.testBorderColor
        let baseZoomFill = zoomButton.testFillColor
        check("3.5.1 窗口按钮初始未悬停未按下，红黄绿配色各自区分",
              !closeButton.isHovered && !closeButton.isPressed && !zoomButton.isHovered
                && !baseCloseFill.isEqual(baseZoomFill),
              "close=\(baseCloseFill) zoom=\(baseZoomFill)")
        closeButton.updateHoverState(true)
        let hoverFill = closeButton.testFillColor
        let hoverBorder = closeButton.testBorderColor
        check("3.5.1 悬停状态生效：填充变亮、边框加强且与基础态不同",
              closeButton.isHovered && !closeButton.isPressed
                && !hoverFill.isEqual(baseCloseFill)
                && !hoverBorder.isEqual(baseCloseBorder),
              "hover=\(hoverFill) base=\(baseCloseFill)")
        closeButton.updatePressedState(true)
        let pressedFill = closeButton.testFillColor
        check("3.5.1 按下状态生效：填充变暗且区别于悬停/基础态",
              closeButton.isPressed && closeButton.isHovered
                && !pressedFill.isEqual(hoverFill)
                && !pressedFill.isEqual(baseCloseFill)
                && !closeButton.testGlyphColor.isEqual(NSColor(calibratedWhite: 0.08, alpha: 0.78)),
              "pressed=\(pressedFill) hover=\(hoverFill)")
        closeButton.highlight(true)
        let highlighted = closeButton.isPressed
        closeButton.highlight(false)
        check("3.5.1 NSButton highlight(true/false) 同步按下态并复位",
              highlighted && !closeButton.isPressed)
        closeButton.updateHoverState(false)
        closeButton.updatePressedState(false)
        check("3.5.1 离开/松开后回到基础配色",
              !closeButton.isHovered && !closeButton.isPressed
                && closeButton.testFillColor.isEqual(baseCloseFill))
        closeButton.isEnabled = false
        closeButton.updateHoverState(true)
        closeButton.updatePressedState(true)
        check("3.5.1 禁用态忽略悬停/按下反馈",
              !closeButton.isHovered && !closeButton.isPressed)
        closeButton.isEnabled = true
        closeButton.appearance = NSAppearance(named: .darkAqua)
        closeButton.updateHoverState(true)
        closeButton.updatePressedState(true)
        check("3.5.1 暗色外观下悬停/按下仍有可区分的视觉反馈",
              closeButton.isHovered && closeButton.isPressed
                && !closeButton.testFillColor.isEqual(baseCloseFill)
                && !closeButton.testGlyphColor.isEqual(NSColor(calibratedWhite: 0.08, alpha: 0.78)))
        closeButton.updateHoverState(false)
        closeButton.updatePressedState(false)
    }

    // 10.7 最大化/还原拖动边界：最大化禁用拖动并夹回 zoomedFrame；普通态拖出屏也夹回 visibleFrame
    do {
        let (controller, _) = makeWindowTestController()
        let panel = controller.testPanel
        panel.setFrameOrigin(CGPoint(x: 300, y: 200))
        check("3.5.1 普通态允许背景拖动与窗口移动",
              panel.isMovableByWindowBackground && panel.isMovable)
        panel.setFrameOrigin(CGPoint(x: visible.maxX + 400, y: visible.maxY + 400))
        controller.windowDidMove(Notification(name: NSWindow.didMoveNotification, object: panel))
        let clampedRight = panel.frame
        check("3.5.1 普通态拖出右下屏外后夹回 visibleFrame（8pt 安全边距）",
              clampedRight.maxX <= visible.maxX - 8 + 0.5
                && clampedRight.maxY <= visible.maxY - 8 + 0.5
                && clampedRight.minX >= visible.minX + 8 - 0.5
                && clampedRight.minY >= visible.minY + 8 - 0.5,
              "frame=\(clampedRight)")
        panel.setFrameOrigin(CGPoint(x: visible.minX - 400, y: visible.minY - 400))
        controller.windowDidMove(Notification(name: NSWindow.didMoveNotification, object: panel))
        let clampedLeft = panel.frame
        check("3.5.1 普通态拖出左上屏外后夹回 visibleFrame",
              clampedLeft.minX >= visible.minX + 8 - 0.5
                && clampedLeft.minY >= visible.minY + 8 - 0.5
                && clampedLeft.maxX <= visible.maxX - 8 + 0.5
                && clampedLeft.maxY <= visible.maxY - 8 + 0.5,
              "frame=\(clampedLeft)")
        controller.testZoomWindowButton.performClick(nil)
        let expectedZoom = ComposePanelController.zoomedFrame(in: visible)
        check("3.5.1 最大化态禁用背景拖动与窗口移动",
              controller.testIsZoomed && !panel.isMovableByWindowBackground && !panel.isMovable,
              "zoom=\(controller.testIsZoomed) bg=\(panel.isMovableByWindowBackground) movable=\(panel.isMovable)")
        panel.setFrameOrigin(CGPoint(x: visible.minX + 80, y: visible.minY + 60))
        controller.windowDidMove(Notification(name: NSWindow.didMoveNotification, object: panel))
        let clampedZoom = panel.frame
        check("3.5.1 最大化态即使被移动也夹回当前屏 zoomedFrame 内",
              abs(clampedZoom.minX - expectedZoom.minX) < 0.5
                && abs(clampedZoom.minY - expectedZoom.minY) < 0.5
                && abs(clampedZoom.width - expectedZoom.width) < 0.5
                && abs(clampedZoom.height - expectedZoom.height) < 0.5,
              "frame=\(clampedZoom) expected=\(expectedZoom)")
        controller.toggleZoom()
        check("3.5.1 还原后恢复可拖动并留在当前屏内",
              !controller.testIsZoomed && panel.isMovableByWindowBackground && panel.isMovable
                && panel.frame.minX >= visible.minX + 8 - 0.5 && panel.frame.maxX <= visible.maxX - 8 + 0.5,
              "frame=\(panel.frame)")
        let leftVisible = CGRect(x: -1920, y: 0, width: 1920, height: 1080)
        controller.testVisibleFrameOverride = leftVisible
        panel.setFrameOrigin(CGPoint(x: 500, y: 500))
        controller.windowDidMove(Notification(name: NSWindow.didMoveNotification, object: panel))
        let crossClamped = panel.frame
        check("3.5.1 副屏场景：拖到当前屏 visibleFrame 外也夹回当前屏",
              crossClamped.minX >= leftVisible.minX + 8 - 0.5
                && crossClamped.maxX <= leftVisible.maxX - 8 + 0.5
                && crossClamped.minY >= leftVisible.minY + 8 - 0.5
                && crossClamped.maxY <= leftVisible.maxY - 8 + 0.5,
              "frame=\(crossClamped) visible=\(leftVisible)")
        controller.testVisibleFrameOverride = visible
    }

    // 10.8 发送中最大化态 tooltip 明确写「还原窗口（发送中暂不可用）」
    do {
        var pending: ((SendOutcome) -> Void)?
        let (controller, _) = makeWindowTestController { _, completion in pending = completion }
        controller.testInstructionTextView.string = "最大化发送中 tooltip"
        controller.toggleZoom()
        check("3.5.1 最大化态 tooltip 为还原窗口", controller.testZoomWindowButton.toolTip == "还原窗口")
        controller.testSendButton.performClick(nil)
        check("3.5.1 发送中最大化态 tooltip 写还原窗口（发送中暂不可用），不再误写最大化",
              controller.isSending
                && controller.testZoomWindowButton.toolTip == "还原窗口（发送中暂不可用）"
                && controller.testCloseWindowButton.toolTip == "关闭（发送中暂不可用）"
                && controller.testMinimizeWindowButton.toolTip == "最小化（发送中暂不可用）",
              "tips=\(controller.testWindowControlButtons.map { $0.toolTip ?? "nil" })")
        pending?(SendOutcome(code: 1, stderr: "模拟失败", stdout: "", timedOut: false))
        let deadline = Date().addingTimeInterval(2.0)
        while controller.isSending && Date() < deadline {
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
        }
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        check("3.5.1 发送结束后最大化态 tooltip 恢复为还原窗口",
              !controller.isSending && controller.testZoomWindowButton.toolTip == "还原窗口",
              "tip=\(controller.testZoomWindowButton.toolTip ?? "nil")")
    }

    // 10.9 AppDelegate 最小化恢复路径（含 triggerManualShot 与 restore 失败分支）
    do {
        let delegate = AppDelegate(launchShowsDashboard: false, launchInBackground: true)
        check("3.5.1 AppDelegate 无面板/未最小化时 restore 返回 false",
              !delegate.testRestoreMinimizedComposePanelIfNeeded())

        let (controller, spy) = makeWindowTestController()
        controller.testInstructionTextView.string = "最小化保留的 AppDelegate 草稿"
        _ = controller.minimize(activate: false)
        delegate.testComposePanel = controller
        check("3.5.1 AppDelegate 最小化面板：restore 返回 true 并恢复同一面板与草稿",
              controller.testIsMinimized
                && delegate.testRestoreMinimizedComposePanelIfNeeded()
                && !controller.testIsMinimized
                && delegate.testComposePanel === controller
                && controller.testInstructionTextView.string == "最小化保留的 AppDelegate 草稿",
              "minimized=\(controller.testIsMinimized)")

        _ = controller.minimize(activate: false)
        delegate.testTriggerUnifiedForRestore()
        check("3.5.1 AppDelegate triggerUnified：最小化态恢复同一面板并保留草稿，不另起触发",
              !controller.testIsMinimized && delegate.testComposePanel === controller
                && controller.testInstructionTextView.string == "最小化保留的 AppDelegate 草稿"
                && spy.cancelCount == 0,
              "minimized=\(controller.testIsMinimized) same=\(delegate.testComposePanel === controller)")

        _ = controller.minimize(activate: false)
        var captureCount = 0
        var capturedSkip: Bool?
        var capturedSource: NSRunningApplication?
        var capturedRestore: NSRunningApplication?
        delegate.testManualShotPermissionProvider = { true }
        delegate.testManualShotCaptureHandler = { source, restore, skip in
            captureCount += 1
            capturedSource = source
            capturedRestore = restore
            capturedSkip = skip
        }
        delegate.testTriggerManualShot()
        check("3.5.1 AppDelegate triggerManualShot：最小化态保持隐藏进入框选并继续执行截图动作，不先恢复上屏",
              controller.testIsMinimized && !controller.testPanel.isVisible
                && delegate.testComposePanel === controller
                && controller.testInstructionTextView.string == "最小化保留的 AppDelegate 草稿"
                && captureCount == 1
                && capturedSource?.processIdentifier == capturedRestore?.processIdentifier,
              "minimized=\(controller.testIsMinimized) visible=\(controller.testPanel.isVisible) captures=\(captureCount) skip=\(String(describing: capturedSkip))")
        controller.close()
        delegate.testComposePanel = nil

        let (cancelledController, _) = makeWindowTestController()
        cancelledController.delegate = nil
        _ = cancelledController.minimize(activate: false)
        cancelledController.cancel()
        let cancelledWasMinimized = cancelledController.isCancelled && cancelledController.testIsMinimized
        delegate.testComposePanel = cancelledController
        let restoredCancelled = delegate.testRestoreMinimizedComposePanelIfNeeded()
        check("3.5.1 AppDelegate restoreFromMinimize 返回 false 时返回 false 并清理过期面板引用",
              cancelledWasMinimized && !restoredCancelled && delegate.testComposePanel == nil,
              "pre=\(cancelledWasMinimized) restored=\(restoredCancelled) nil=\(delegate.testComposePanel == nil)")

        let (cancelledShotController, _) = makeWindowTestController()
        cancelledShotController.delegate = nil
        _ = cancelledShotController.minimize(activate: false)
        cancelledShotController.cancel()
        delegate.testComposePanel = cancelledShotController
        captureCount = 0
        delegate.testTriggerManualShot()
        check("3.5.1 AppDelegate triggerManualShot：旧面板恢复失败返回 false 也不吞掉框选动作",
              captureCount == 1 && delegate.testComposePanel == nil,
              "captures=\(captureCount) nil=\(delegate.testComposePanel == nil)")

        // 真实框选路径（不注入 testManualShotCaptureHandler）：
        // 最小化面板保持隐藏到框选完成，选完复用同一控制器/面板回收结果与草稿，不关闭重建。
        do {
            let oldShot = v22TmpDir.appendingPathComponent("min-region-old.png")
            let newShot = v22TmpDir.appendingPathComponent("min-region-new.png")
            try? FileManager.default.removeItem(at: oldShot)
            try? FileManager.default.removeItem(at: newShot)
            try? FileManager.default.copyItem(at: windowPng, to: oldShot)
            let appshot = AppShotContext(appName: "Safari", bundleId: "com.apple.Safari", windowTitle: "Long Window", axStatus: .ok, axText: windowText)
            let (regionController, regionSpy) = makeWindowTestController(screenshot: oldShot, appshot: appshot)
            regionController.testInstructionTextView.string = "最小化框选保留草稿"
            regionController.toggleZoom()
            _ = regionController.minimize(activate: false)
            let shiftedVisible = CGRect(x: -1280, y: 0, width: 1280, height: 800)
            regionController.testVisibleFrameOverride = shiftedVisible
            delegate.testComposePanel = regionController
            delegate.testManualShotPermissionProvider = { true }
            delegate.testScreenCapturePermissionProvider = { true }
            delegate.testManualShotCaptureHandler = nil
            var overlayMinimized = false
            var overlayVisible = true
            var overlaySame = false
            var overlayCancelled = true
            var overlayActive = false
            var overlayOldExists = false
            var pendingCompletion: ((CGRect?) -> Void)?
            delegate.testOverlayBeginHandler = { _, completion in
                pendingCompletion = completion
                overlayMinimized = regionController.testIsMinimized
                overlayVisible = regionController.testPanel.isVisible
                overlaySame = delegate.testComposePanel === regionController
                overlayCancelled = regionController.isCancelled
                overlayActive = delegate.testHasActiveOverlay
                overlayOldExists = FileManager.default.fileExists(atPath: oldShot.path)
            }
            var captureRect: CGRect?
            var oldExistedAtCapture = false
            var regionCaptureCount = 0
            delegate.testScreenshotCaptureProvider = { rect in
                regionCaptureCount += 1
                captureRect = rect
                oldExistedAtCapture = FileManager.default.fileExists(atPath: oldShot.path)
                try? FileManager.default.removeItem(at: newShot)
                try? FileManager.default.copyItem(at: windowPng, to: newShot)
                return newShot
            }
            delegate.testTriggerManualShot()
            check("3.5.1 AppDelegate 最小化框选：进入遮罩时面板仍隐藏且未恢复上屏（避免被 screencapture 截入）",
                  pendingCompletion != nil
                    && overlayMinimized && !overlayVisible && overlaySame && !overlayCancelled
                    && overlayActive && overlayOldExists,
                  "minimized=\(overlayMinimized) visible=\(overlayVisible) same=\(overlaySame) cancelled=\(overlayCancelled) overlay=\(overlayActive) old=\(overlayOldExists)")
            let targetRect = CGRect(x: 100, y: 120, width: 220, height: 140)
            pendingCompletion?(targetRect)
            let finished = waitUntil(timeout: 2.0) {
                !delegate.testHasActiveOverlay
                    && !regionController.testIsMinimized
                    && regionController.testCurrentScreenshotURL == newShot
            }
            let expectedZoomFrame = ComposePanelController.zoomedFrame(in: shiftedVisible)
            check("3.5.1 AppDelegate 最小化框选成功：回到同一 controller/面板并保留草稿/缩放态，按当前屏夹回并聚焦",
                  finished
                    && delegate.testComposePanel === regionController
                    && !regionController.isCancelled && regionSpy.cancelCount == 0
                    && regionController.testInstructionTextView.string == "最小化框选保留草稿"
                    && regionController.testContentTextView.string == selectedText
                    && regionController.testIsZoomed
                    && regionController.testCurrentScreenshotURL == newShot
                    && FileManager.default.fileExists(atPath: newShot.path)
                    && regionCaptureCount == 1 && captureRect == targetRect
                    && oldExistedAtCapture
                    && !regionController.testWindowTextSectionVisible
                    && regionController.testScreenshotBadgeText == "框选截图"
                    && regionController.hasActiveEscapeMonitor
                    && regionController.testPanel.firstResponder === regionController.testInstructionTextView
                    && abs(regionController.testPanel.frame.minX - expectedZoomFrame.minX) < 0.5
                    && abs(regionController.testPanel.frame.minY - expectedZoomFrame.minY) < 0.5
                    && abs(regionController.testPanel.frame.width - expectedZoomFrame.width) < 0.5
                    && abs(regionController.testPanel.frame.height - expectedZoomFrame.height) < 0.5,
                  "finished=\(finished) same=\(delegate.testComposePanel === regionController) cancel=\(regionSpy.cancelCount) shot=\(String(describing: regionController.testCurrentScreenshotURL)) frame=\(regionController.testPanel.frame) expected=\(expectedZoomFrame) frOK=\(regionController.testPanel.firstResponder === regionController.testInstructionTextView)")
            regionController.close()
            delegate.testComposePanel = nil
            delegate.testOverlayBeginHandler = nil
            delegate.testScreenshotCaptureProvider = nil
            delegate.testManualShotPermissionProvider = nil
            delegate.testScreenCapturePermissionProvider = nil
        }

        // 最小化框选失败：复用同一面板，原截图文件/窗口文字/草稿/缩放态均保留并提示。
        do {
            let oldShot = v22TmpDir.appendingPathComponent("min-region-fail-old.png")
            try? FileManager.default.removeItem(at: oldShot)
            try? FileManager.default.copyItem(at: windowPng, to: oldShot)
            let appshot = AppShotContext(appName: "Safari", bundleId: "com.apple.Safari", windowTitle: "Long Window", axStatus: .ok, axText: windowText)
            let (failController, failSpy) = makeWindowTestController(screenshot: oldShot, appshot: appshot)
            failController.testInstructionTextView.string = "失败也保留草稿"
            failController.toggleZoom()
            _ = failController.minimize(activate: false)
            let failVisible = CGRect(x: 0, y: 0, width: 1024, height: 700)
            failController.testVisibleFrameOverride = failVisible
            delegate.testComposePanel = failController
            delegate.testManualShotPermissionProvider = { true }
            delegate.testScreenCapturePermissionProvider = { true }
            delegate.testManualShotCaptureHandler = nil
            var failCompletion: ((CGRect?) -> Void)?
            var failOverlayMinimized = false
            delegate.testOverlayBeginHandler = { _, completion in
                failCompletion = completion
                failOverlayMinimized = failController.testIsMinimized && !failController.testPanel.isVisible
            }
            var failCaptureCount = 0
            delegate.testScreenshotCaptureProvider = { _ in
                failCaptureCount += 1
                return nil
            }
            delegate.testTriggerManualShot()
            failCompletion?(CGRect(x: 10, y: 10, width: 80, height: 80))
            let failFinished = waitUntil(timeout: 2.0) {
                !delegate.testHasActiveOverlay && !failController.testIsMinimized
                    && failController.testStatusText.contains("已保留原截图")
            }
            let expectedFailFrame = ComposePanelController.zoomedFrame(in: failVisible)
            check("3.5.1 AppDelegate 最小化框选失败：复用同一面板，原截图文件/窗口文字/草稿/缩放态保留并提示",
                  failOverlayMinimized
                    && failFinished
                    && delegate.testComposePanel === failController
                    && !failController.isCancelled && failSpy.cancelCount == 0
                    && failCaptureCount == 1
                    && failController.testInstructionTextView.string == "失败也保留草稿"
                    && failController.testContentTextView.string == selectedText
                    && failController.testCurrentScreenshotURL == oldShot
                    && FileManager.default.fileExists(atPath: oldShot.path)
                    && failController.testWindowTextSectionVisible
                    && failController.testWindowTextPreviewText == windowText
                    && failController.testScreenshotBadgeText.contains("含窗口文字")
                    && failController.testIsZoomed
                    && failController.hasActiveEscapeMonitor
                    && failController.testPanel.firstResponder === failController.testInstructionTextView
                    && abs(failController.testPanel.frame.minX - expectedFailFrame.minX) < 0.5
                    && abs(failController.testPanel.frame.width - expectedFailFrame.width) < 0.5,
                  "overlay=\(failOverlayMinimized) finished=\(failFinished) same=\(delegate.testComposePanel === failController) shot=\(String(describing: failController.testCurrentScreenshotURL)) status=\(failController.testStatusText) exists=\(FileManager.default.fileExists(atPath: oldShot.path))")
            failController.close()
            delegate.testComposePanel = nil
            delegate.testOverlayBeginHandler = nil
            delegate.testScreenshotCaptureProvider = nil
            delegate.testManualShotPermissionProvider = nil
            delegate.testScreenCapturePermissionProvider = nil
        }

        // 最小化框选 Esc 取消：复用同一面板，不采集、不取消、不删原截图，保留窗口文字/草稿/缩放态。
        do {
            let oldShot = v22TmpDir.appendingPathComponent("min-region-cancel-old.png")
            try? FileManager.default.removeItem(at: oldShot)
            try? FileManager.default.copyItem(at: windowPng, to: oldShot)
            let appshot = AppShotContext(appName: "Safari", bundleId: "com.apple.Safari", windowTitle: "Long Window", axStatus: .ok, axText: windowText)
            let (cancelController, cancelSpy) = makeWindowTestController(screenshot: oldShot, appshot: appshot)
            cancelController.testInstructionTextView.string = "取消也保留草稿"
            cancelController.toggleZoom()
            _ = cancelController.minimize(activate: false)
            let cancelVisible = CGRect(x: 0, y: 0, width: 1180, height: 760)
            cancelController.testVisibleFrameOverride = cancelVisible
            delegate.testComposePanel = cancelController
            delegate.testManualShotPermissionProvider = { true }
            delegate.testScreenCapturePermissionProvider = { true }
            delegate.testManualShotCaptureHandler = nil
            var cancelCompletion: ((CGRect?) -> Void)?
            var cancelOverlayMinimized = false
            delegate.testOverlayBeginHandler = { _, completion in
                cancelCompletion = completion
                cancelOverlayMinimized = cancelController.testIsMinimized && !cancelController.testPanel.isVisible
            }
            var cancelCaptureCount = 0
            delegate.testScreenshotCaptureProvider = { _ in
                cancelCaptureCount += 1
                return nil
            }
            delegate.testTriggerManualShot()
            cancelCompletion?(nil)
            let cancelFinished = waitUntil(timeout: 2.0) {
                !delegate.testHasActiveOverlay && !cancelController.testIsMinimized
            }
            let expectedCancelFrame = ComposePanelController.zoomedFrame(in: cancelVisible)
            check("3.5.1 AppDelegate 最小化框选 Esc 取消：复用同一面板，不采集、不取消、不删原截图并保留窗口文字/草稿/缩放态",
                  cancelOverlayMinimized
                    && cancelFinished
                    && delegate.testComposePanel === cancelController
                    && !cancelController.isCancelled && cancelSpy.cancelCount == 0
                    && cancelCaptureCount == 0
                    && cancelController.testInstructionTextView.string == "取消也保留草稿"
                    && cancelController.testContentTextView.string == selectedText
                    && cancelController.testCurrentScreenshotURL == oldShot
                    && FileManager.default.fileExists(atPath: oldShot.path)
                    && cancelController.testWindowTextSectionVisible
                    && cancelController.testWindowTextPreviewText == windowText
                    && cancelController.testIsZoomed
                    && !cancelController.testStatusVisible
                    && cancelController.hasActiveEscapeMonitor
                    && cancelController.testPanel.firstResponder === cancelController.testInstructionTextView
                    && abs(cancelController.testPanel.frame.minX - expectedCancelFrame.minX) < 0.5
                    && abs(cancelController.testPanel.frame.width - expectedCancelFrame.width) < 0.5,
                  "overlay=\(cancelOverlayMinimized) finished=\(cancelFinished) same=\(delegate.testComposePanel === cancelController) captures=\(cancelCaptureCount) shot=\(String(describing: cancelController.testCurrentScreenshotURL)) exists=\(FileManager.default.fileExists(atPath: oldShot.path))")
            cancelController.close()
            delegate.testComposePanel = nil
            delegate.testOverlayBeginHandler = nil
            delegate.testScreenshotCaptureProvider = nil
            delegate.testManualShotPermissionProvider = nil
            delegate.testScreenCapturePermissionProvider = nil
        }

        // 面板内点「框选」按钮：同样不关闭重建，选完由同一 controller 回收新截图与草稿。
        do {
            let oldShot = v22TmpDir.appendingPathComponent("panel-region-old.png")
            let newShot = v22TmpDir.appendingPathComponent("panel-region-new.png")
            try? FileManager.default.removeItem(at: oldShot)
            try? FileManager.default.removeItem(at: newShot)
            try? FileManager.default.copyItem(at: windowPng, to: oldShot)
            let appshot = AppShotContext(appName: "Safari", bundleId: "com.apple.Safari", windowTitle: "Long Window", axStatus: .ok, axText: windowText)
            let (panelController, panelSpy) = makeWindowTestController(screenshot: oldShot, appshot: appshot)
            panelController.testInstructionTextView.string = "面板框选保留草稿"
            panelController.toggleZoom()
            delegate.testComposePanel = panelController
            delegate.testWireRegionCaptureHandler(for: panelController)
            delegate.testScreenCapturePermissionProvider = { true }
            delegate.testManualShotCaptureHandler = nil
            var panelCompletion: ((CGRect?) -> Void)?
            var panelOverlayMinimized = false
            var panelOverlayVisible = true
            var panelOverlaySame = false
            var panelOverlayCancelled = true
            var panelOverlayActive = false
            delegate.testOverlayBeginHandler = { _, completion in
                panelCompletion = completion
                panelOverlayMinimized = panelController.testIsMinimized
                panelOverlayVisible = panelController.testPanel.isVisible
                panelOverlaySame = delegate.testComposePanel === panelController
                panelOverlayCancelled = panelController.isCancelled
                panelOverlayActive = delegate.testHasActiveOverlay
            }
            delegate.testScreenshotCaptureProvider = { _ in
                try? FileManager.default.removeItem(at: newShot)
                try? FileManager.default.copyItem(at: windowPng, to: newShot)
                return newShot
            }
            panelController.testRegionCaptureButton.performClick(nil)
            check("3.5.1 AppDelegate 面板「框选」：进入遮罩时收起隐藏，原控制器未关闭/取消",
                  panelCompletion != nil
                    && panelOverlayMinimized && !panelOverlayVisible && panelOverlaySame
                    && !panelOverlayCancelled && panelOverlayActive,
                  "minimized=\(panelOverlayMinimized) visible=\(panelOverlayVisible) same=\(panelOverlaySame) cancelled=\(panelOverlayCancelled) overlay=\(panelOverlayActive)")
            panelCompletion?(CGRect(x: 20, y: 20, width: 160, height: 100))
            let panelFinished = waitUntil(timeout: 2.0) {
                !delegate.testHasActiveOverlay && !panelController.testIsMinimized
                    && panelController.testCurrentScreenshotURL == newShot
            }
            check("3.5.1 AppDelegate 面板「框选」成功：复用同一 controller/面板回收新图与草稿，不关闭重建",
                  panelFinished
                    && delegate.testComposePanel === panelController
                    && !panelController.isCancelled && panelSpy.cancelCount == 0
                    && panelController.testInstructionTextView.string == "面板框选保留草稿"
                    && panelController.testContentTextView.string == selectedText
                    && panelController.testIsZoomed
                    && panelController.testCurrentScreenshotURL == newShot
                    && FileManager.default.fileExists(atPath: newShot.path)
                    && !panelController.testWindowTextSectionVisible
                    && panelController.testScreenshotBadgeText == "框选截图"
                    && panelController.hasActiveEscapeMonitor
                    && panelController.testPanel.firstResponder === panelController.testInstructionTextView,
                  "finished=\(panelFinished) same=\(delegate.testComposePanel === panelController) cancel=\(panelSpy.cancelCount) shot=\(String(describing: panelController.testCurrentScreenshotURL)) frOK=\(panelController.testPanel.firstResponder === panelController.testInstructionTextView)")
            panelController.close()
            delegate.testComposePanel = nil
            delegate.testOverlayBeginHandler = nil
            delegate.testScreenshotCaptureProvider = nil
            delegate.testScreenCapturePermissionProvider = nil
        }

        // 10.10 可重入竞态：最小化面板进入 pending overlay / 截图期间再触发统一唤起，
        // 不得先把面板恢复上屏（会被 screencapture 截入）或吞掉正在进行框选。
        do {
            let oldShot = v22TmpDir.appendingPathComponent("reentry-region-old.png")
            let newShot = v22TmpDir.appendingPathComponent("reentry-region-new.png")
            try? FileManager.default.removeItem(at: oldShot)
            try? FileManager.default.removeItem(at: newShot)
            try? FileManager.default.copyItem(at: windowPng, to: oldShot)
            let appshot = AppShotContext(appName: "Safari", bundleId: "com.apple.Safari", windowTitle: "Long Window", axStatus: .ok, axText: windowText)
            let (controller, spy) = makeWindowTestController(screenshot: oldShot, appshot: appshot)
            controller.testInstructionTextView.string = "可重入竞态保留草稿"
            controller.toggleZoom()
            _ = controller.minimize(activate: false)
            let reentryVisible = CGRect(x: 0, y: 0, width: 1100, height: 720)
            controller.testVisibleFrameOverride = reentryVisible
            let delegate = AppDelegate(launchShowsDashboard: false, launchInBackground: true)
            delegate.testComposePanel = controller
            delegate.testManualShotPermissionProvider = { true }
            delegate.testScreenCapturePermissionProvider = { true }
            delegate.testManualShotCaptureHandler = nil
            var pendingCompletion: ((CGRect?) -> Void)?
            var overlayMinimized = false
            var overlayVisible = true
            var overlayActive = false
            delegate.testOverlayBeginHandler = { _, completion in
                pendingCompletion = completion
                overlayMinimized = controller.testIsMinimized
                overlayVisible = controller.testPanel.isVisible
                overlayActive = delegate.testHasActiveOverlay
            }
            let captureStarted = DispatchSemaphore(value: 0)
            let allowCapture = DispatchSemaphore(value: 0)
            var captureCount = 0
            delegate.testScreenshotCaptureProvider = { _ in
                captureCount += 1
                captureStarted.signal()
                _ = allowCapture.wait(timeout: .now() + 5.0)
                try? FileManager.default.removeItem(at: newShot)
                try? FileManager.default.copyItem(at: windowPng, to: newShot)
                return newShot
            }
            delegate.testTriggerManualShot()
            check("3.5.1 AppDelegate 最小化面板进入 pending overlay：尚未恢复上屏",
                  pendingCompletion != nil
                    && overlayMinimized && !overlayVisible && overlayActive
                    && delegate.testComposePanel === controller
                    && controller.testInstructionTextView.string == "可重入竞态保留草稿",
                  "pending=\(pendingCompletion != nil) minimized=\(overlayMinimized) visible=\(overlayVisible) overlay=\(overlayActive)")

            delegate.testTriggerUnifiedForRestore()
            check("3.5.1 AppDelegate triggerUnified 在 pending overlay 期间不恢复最小化面板、不绕过阻塞、不打断框选",
                  controller.testIsMinimized && !controller.testPanel.isVisible
                    && delegate.testComposePanel === controller
                    && delegate.testHasActiveOverlay
                    && pendingCompletion != nil
                    && controller.testInstructionTextView.string == "可重入竞态保留草稿"
                    && !controller.isCancelled && spy.cancelCount == 0,
                  "minimized=\(controller.testIsMinimized) visible=\(controller.testPanel.isVisible) same=\(delegate.testComposePanel === controller) overlay=\(delegate.testHasActiveOverlay) cancelled=\(controller.isCancelled)")

            pendingCompletion?(CGRect(x: 90, y: 110, width: 210, height: 130))
            let captureDidStart = captureStarted.wait(timeout: .now() + 2.0) == .success
            delegate.testTriggerUnifiedForRestore()
            check("3.5.1 AppDelegate triggerUnified 在 capturingScreenshot 期间同样保持最小化隐藏且不打断截图",
                  captureDidStart
                    && controller.testIsMinimized && !controller.testPanel.isVisible
                    && delegate.testComposePanel === controller
                    && !delegate.testHasActiveOverlay
                    && controller.testInstructionTextView.string == "可重入竞态保留草稿"
                    && !controller.isCancelled && spy.cancelCount == 0,
                  "started=\(captureDidStart) minimized=\(controller.testIsMinimized) visible=\(controller.testPanel.isVisible) same=\(delegate.testComposePanel === controller) overlay=\(delegate.testHasActiveOverlay) cancelled=\(controller.isCancelled)")

            allowCapture.signal()
            let finished = waitUntil(timeout: 2.0) {
                !delegate.testHasActiveOverlay
                    && !controller.testIsMinimized
                    && controller.testCurrentScreenshotURL == newShot
            }
            let expectedFrame = ComposePanelController.zoomedFrame(in: reentryVisible)
            check("3.5.1 AppDelegate 框选完成后仍复用同一最小化面板并保留草稿/新截图/缩放态",
                  finished
                    && delegate.testComposePanel === controller
                    && !controller.isCancelled && spy.cancelCount == 0
                    && captureCount == 1
                    && controller.testInstructionTextView.string == "可重入竞态保留草稿"
                    && controller.testContentTextView.string == selectedText
                    && controller.testCurrentScreenshotURL == newShot
                    && FileManager.default.fileExists(atPath: newShot.path)
                    && controller.testIsZoomed
                    && abs(controller.testPanel.frame.minX - expectedFrame.minX) < 0.5
                    && abs(controller.testPanel.frame.width - expectedFrame.width) < 0.5,
                  "finished=\(finished) same=\(delegate.testComposePanel === controller) captures=\(captureCount) shot=\(String(describing: controller.testCurrentScreenshotURL)) frame=\(controller.testPanel.frame) expected=\(expectedFrame)")

            // 无 overlay / 未 capturing 的正常唤起仍恢复同一最小化面板与草稿。
            _ = controller.minimize(activate: false)
            delegate.testTriggerUnifiedForRestore()
            check("3.5.1 AppDelegate 无 overlay/未 capturing 时触发统一唤起仍恢复最小化面板",
                  !controller.testIsMinimized
                    && delegate.testComposePanel === controller
                    && controller.testInstructionTextView.string == "可重入竞态保留草稿"
                    && controller.testCurrentScreenshotURL == newShot
                    && controller.testIsZoomed
                    && controller.hasActiveEscapeMonitor
                    && controller.testPanel.firstResponder === controller.testInstructionTextView
                    && abs(controller.testPanel.frame.minX - expectedFrame.minX) < 0.5
                    && abs(controller.testPanel.frame.width - expectedFrame.width) < 0.5
                    && spy.cancelCount == 0,
                  "minimized=\(controller.testIsMinimized) same=\(delegate.testComposePanel === controller) sameShot=\(controller.testCurrentScreenshotURL == newShot) escaped=\(controller.hasActiveEscapeMonitor) frame=\(controller.testPanel.frame) expected=\(expectedFrame)")

            controller.close()
            delegate.testComposePanel = nil
            delegate.testOverlayBeginHandler = nil
            delegate.testScreenshotCaptureProvider = nil
            delegate.testManualShotPermissionProvider = nil
            delegate.testScreenCapturePermissionProvider = nil
        }
    }
}


// =========================================================================
// [10] 3.5.2 唤起提速：首个产物先弹面板、后台流式补齐、发送等待与竞态防护
// =========================================================================
print("\n[10] 3.5.2 流式上下文：面板先弹 / 后台补齐 / 发送等待 / 竞态防护")
do {
    let pngBase64 = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg=="
    func writeTinyPNG(_ name: String) -> URL {
        let url = v22TmpDir.appendingPathComponent(name)
        if let data = Data(base64Encoded: pngBase64) { try? data.write(to: url) }
        return url
    }
    let bots = [
        BotInfo(name: "主", directory: v22TmpDir.appendingPathComponent("s10b1")),
        BotInfo(name: "开发", directory: v22TmpDir.appendingPathComponent("s10b2")),
    ]

    // 10.1 截图先到：不等待选字/AX/OCR，立刻开面板；随后 AX、OCR、选字逐项回填
    do {
        let shotURL = writeTinyPNG("stream-shot-101.png")
        let seed = AppShotResult(
            url: shotURL,
            kind: .window(title: "财报 PDF"),
            windowTitle: "财报 PDF",
            appName: "Preview",
            bundleId: "com.apple.Preview",
            axStatus: .unavailable,
            axText: "",
            windowTextSource: "ax",
            windowTextPending: true
        )
        let axUpdate = AppShotResult(
            url: shotURL,
            kind: .window(title: "财报 PDF"),
            windowTitle: "财报 PDF",
            appName: "Preview",
            bundleId: "com.apple.Preview",
            axStatus: .ok,
            axText: "AX 正文\n营收 42%",
            windowTextSource: "ax",
            windowTextPending: false
        )
        let ocrUpdate = AppShotResult(
            url: shotURL,
            kind: .window(title: "财报 PDF"),
            windowTitle: "财报 PDF",
            appName: "Preview",
            bundleId: "com.apple.Preview",
            axStatus: .ok,
            axText: "AX 正文\n营收 42%\n[OCR 补充]\nOCR 补充行",
            windowTextSource: "ax+ocr",
            windowTextPending: false
        )
        var opened: [(String, AppShotResult?)] = []
        var updates: [(String?, AppShotResult?)] = []
        var onScreenshot: ((AppShotResult) -> Void)?
        var onText: ((AppShotResult) -> Void)?
        var onFinished: (() -> Void)?
        var selectionStarted = false
        let selectionGate = DispatchSemaphore(value: 0)
        let coordinator = TextTriggerCoordinator(
            isBlocked: { false },
            isAccessibilityTrusted: { true },
            isScreenCaptureGranted: { true },
            isAutoAppShotEnabled: { true },
            promptAccessibility: {},
            readSelection: { _, _, _ in
                selectionStarted = true
                _ = selectionGate.wait(timeout: .now() + 2.0)
                return "迟到的选中文字"
            },
            captureAppShotProgress: { _, _, _, screenshotCB, textCB, finishedCB in
                onScreenshot = screenshotCB
                onText = textCB
                onFinished = finishedCB
            },
            openPanel: { text, shot, _, _ in opened.append((text, shot)) },
            onContextUpdate: { text, shot, _ in updates.append((text, shot)) },
            startScreenshot: { _ in },
            notify: { _, _ in },
            readQueue: DispatchQueue(label: "com.onorca.a2orca.test.streaming101", attributes: .concurrent),
            mainQueue: .main
        )
        coordinator.trigger(source: .hotKey, isFrontmostSelf: false, sourcePID: 101)
        let callbacksReady = waitUntil { selectionStarted && onScreenshot != nil && onText != nil && onFinished != nil }
        let t0 = Date()
        onScreenshot?(seed)
        let openedFast = waitUntil(timeout: 0.3) { !opened.isEmpty }
        let openMs = Int(Date().timeIntervalSince(t0) * 1000)
        check("10.1 首个产物截图到达即开面板（不等选字/AX/OCR）",
              callbacksReady && openedFast && opened.count == 1
                && opened[0].0 == "" && opened[0].1?.url == shotURL
                && opened[0].1?.windowTextPending == true && !coordinator.isReading,
              "openMs=\(openMs) opened=\(opened.count) reading=\(coordinator.isReading)")

        // AX 文本先回填（OCR 还没完成、选字也还在阻塞）
        onText?(axUpdate)
        let axBackfilled = waitUntil(timeout: 0.5) {
            updates.contains { $0.1?.axText == "AX 正文\n营收 42%" && $0.1?.windowTextSource == "ax" }
        }
        check("10.1 AX 强窗口：AX 文本先回填，不等 OCR 完成、不重开面板",
              axBackfilled && opened.count == 1 && updates.count >= 1)

        onText?(ocrUpdate)
        let ocrBackfilled = waitUntil(timeout: 0.5) {
            updates.contains { $0.1?.windowTextSource == "ax+ocr" && ($0.1?.axText.contains("OCR 补充行") == true) }
        }
        check("10.1 OCR 完成后继续回填（来源 ax+ocr），面板仍只开一次",
              ocrBackfilled && opened.count == 1)

        selectionGate.signal()
        let selectionBackfilled = waitUntil(timeout: 0.5) {
            updates.contains { $0.0 == "迟到的选中文字" }
        }
        check("10.1 选字迟到后作为上下文更新回填，不重开面板",
              selectionBackfilled && opened.count == 1)
        onFinished?()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        check("10.1 后台收尾后仍不重复开面板", opened.count == 1)
        coordinator.cancelActiveContext()
    }

    // 10.2 选字先到：仅带选字立即开面板；截图随后到达作为更新挂上
    do {
        let shotURL = writeTinyPNG("stream-shot-102.png")
        let seed = AppShotResult(
            url: shotURL,
            kind: .window(title: "备忘录"),
            windowTitle: "备忘录",
            appName: "Notes",
            bundleId: "com.apple.Notes",
            axStatus: .unavailable,
            axText: "",
            windowTextSource: "ax",
            windowTextPending: true
        )
        var opened: [(String, AppShotResult?)] = []
        var updates: [(String?, AppShotResult?)] = []
        var onScreenshot: ((AppShotResult) -> Void)?
        var onFinished: (() -> Void)?
        let coordinator = TextTriggerCoordinator(
            isBlocked: { false },
            isAccessibilityTrusted: { true },
            isScreenCaptureGranted: { true },
            isAutoAppShotEnabled: { true },
            promptAccessibility: {},
            readSelection: { _, _, _ in "先到的选中文字" },
            captureAppShotProgress: { _, _, _, screenshotCB, _, finishedCB in
                onScreenshot = screenshotCB
                onFinished = finishedCB
            },
            openPanel: { text, shot, _, _ in opened.append((text, shot)) },
            onContextUpdate: { text, shot, _ in updates.append((text, shot)) },
            startScreenshot: { _ in },
            notify: { _, _ in },
            readQueue: DispatchQueue(label: "com.onorca.a2orca.test.streaming102", attributes: .concurrent),
            mainQueue: .main
        )
        coordinator.trigger(source: .hotKey, isFrontmostSelf: false, sourcePID: 102)
        let openedOnText = waitUntil(timeout: 0.5) { !opened.isEmpty }
        check("10.2 选字先到：只带选字立即开面板，不等截图",
              openedOnText && opened.count == 1 && opened[0].0 == "先到的选中文字"
                && opened[0].1 == nil && !coordinator.isReading)
        onScreenshot?(seed)
        let shotBackfilled = waitUntil(timeout: 0.5) {
            updates.contains { $0.1?.url == shotURL && $0.1?.windowTitle == "备忘录" }
        }
        check("10.2 迟到的截图挂到已开面板，不重开面板", shotBackfilled && opened.count == 1)
        onFinished?()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        coordinator.cancelActiveContext()
    }

    // 10.3 无图无字：仍然绝不弹空面板（仅轻量通知）
    do {
        var openedCount = 0
        var notifications = 0
        var onFinished: (() -> Void)?
        let coordinator = TextTriggerCoordinator(
            isBlocked: { false },
            isAccessibilityTrusted: { true },
            isScreenCaptureGranted: { true },
            isAutoAppShotEnabled: { true },
            promptAccessibility: {},
            readSelection: { _, _, _ in nil },
            captureAppShotProgress: { _, _, _, _, _, finishedCB in onFinished = finishedCB },
            openPanel: { _, _, _, _ in openedCount += 1 },
            onContextUpdate: { _, _, _ in },
            startScreenshot: { _ in },
            notify: { _, _ in notifications += 1 },
            readQueue: DispatchQueue(label: "com.onorca.a2orca.test.streaming103", attributes: .concurrent),
            mainQueue: .main
        )
        coordinator.trigger(source: .hotKey, isFrontmostSelf: false, sourcePID: 103)
        let cbReady = waitUntil(timeout: 0.5) { onFinished != nil }
        onFinished?()
        let settled = waitUntil(timeout: 0.5) { !coordinator.isReading }
        check("10.3 流式采集无图无字：绝不弹空面板，只发轻量通知",
              cbReady && settled && openedCount == 0 && notifications == 1,
              "opened=\(openedCount) notify=\(notifications)")
    }

    // 10.4 看门狗超时后迟到的截图/文本不得弹面板，落盘截图中途丢弃并清理
    do {
        let lateURL = writeTinyPNG("stream-shot-104.png")
        let lateSeed = AppShotResult(
            url: lateURL,
            kind: .window(title: "迟到窗口"),
            windowTitle: "迟到窗口",
            axStatus: .unavailable,
            windowTextPending: true
        )
        var openedCount = 0
        var notifications = 0
        var onScreenshot: ((AppShotResult) -> Void)?
        var onText: ((AppShotResult) -> Void)?
        var sawCancel = false
        let coordinator = TextTriggerCoordinator(
            isBlocked: { false },
            isAccessibilityTrusted: { true },
            isScreenCaptureGranted: { true },
            isAutoAppShotEnabled: { true },
            promptAccessibility: {},
            readSelection: { _, _, cancellation in
                let deadline = Date().addingTimeInterval(0.3)
                while Date() < deadline {
                    if cancellation.isCancelled { sawCancel = true; return nil }
                    usleep(10_000)
                }
                return nil
            },
            captureAppShotProgress: { _, _, _, screenshotCB, textCB, _ in
                onScreenshot = screenshotCB
                onText = textCB
            },
            openPanel: { _, _, _, _ in openedCount += 1 },
            onContextUpdate: { _, _, _ in },
            startScreenshot: { _ in },
            notify: { _, _ in notifications += 1 },
            readQueue: DispatchQueue(label: "com.onorca.a2orca.test.streaming104", attributes: .concurrent),
            mainQueue: .main,
            readTimeout: 0.06
        )
        coordinator.trigger(source: .hotKey, isFrontmostSelf: false, sourcePID: 104)
        let timedOut = waitUntil(timeout: 0.5) { notifications == 1 && !coordinator.isReading }
        onScreenshot?(lateSeed)
        onText?(lateSeed)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.08))
        check("10.4 超时后迟到截图不弹面板且清理未交付文件；选字收到取消令牌",
              timedOut && sawCancel && openedCount == 0 && notifications == 1
                && !FileManager.default.fileExists(atPath: lateURL.path),
              "timedOut=\(timedOut) cancel=\(sawCancel) opened=\(openedCount) fileExists=\(FileManager.default.fileExists(atPath: lateURL.path))")
    }

    // 10.5 取消/新一轮唤起隔离：上一轮迟到回填不得混入新面板
    do {
        let shot1 = writeTinyPNG("stream-shot-105a.png")
        let shot2 = writeTinyPNG("stream-shot-105b.png")
        let seed1 = AppShotResult(url: shot1, kind: .window(title: "第一轮"), windowTitle: "第一轮", axStatus: .unavailable, windowTextPending: true)
        let seed2 = AppShotResult(url: shot2, kind: .window(title: "第二轮"), windowTitle: "第二轮", axStatus: .unavailable, windowTextPending: true)
        let oldUpdate = AppShotResult(url: shot1, kind: .window(title: "第一轮"), windowTitle: "第一轮", axStatus: .ok, axText: "第一轮旧文字", windowTextSource: "ax", windowTextPending: false)
        var opened: [(String, AppShotResult?)] = []
        var updates: [(String?, AppShotResult?)] = []
        var streams: [((AppShotResult) -> Void, (AppShotResult) -> Void, () -> Void)] = []
        var selectionCall = 0
        let firstSelectionGate = DispatchSemaphore(value: 0)
        let coordinator = TextTriggerCoordinator(
            isBlocked: { false },
            isAccessibilityTrusted: { true },
            isScreenCaptureGranted: { true },
            isAutoAppShotEnabled: { true },
            promptAccessibility: {},
            readSelection: { _, _, _ in
                selectionCall += 1
                if selectionCall == 1 {
                    _ = firstSelectionGate.wait(timeout: .now() + 2.0)
                    return "第一轮迟到选字"
                }
                return nil
            },
            captureAppShotProgress: { _, _, _, screenshotCB, textCB, finishedCB in
                streams.append((screenshotCB, textCB, finishedCB))
            },
            openPanel: { text, shot, _, _ in opened.append((text, shot)) },
            onContextUpdate: { text, shot, _ in updates.append((text, shot)) },
            startScreenshot: { _ in },
            notify: { _, _ in },
            readQueue: DispatchQueue(label: "com.onorca.a2orca.test.streaming105", attributes: .concurrent),
            mainQueue: .main
        )
        coordinator.trigger(source: .hotKey, isFrontmostSelf: false, sourcePID: 105)
        let stream1Ready = waitUntil(timeout: 0.5) { streams.count == 1 }
        streams[0].0(seed1)
        let opened1 = waitUntil(timeout: 0.5) { opened.count == 1 }
        coordinator.cancelActiveContext()
        streams[0].1(oldUpdate)
        firstSelectionGate.signal()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.08))
        check("10.5 cancelActiveContext 后上一轮 AX/选字迟到回填被丢弃",
              stream1Ready && opened1 && opened.count == 1 && updates.isEmpty,
              "opened=\(opened.count) updates=\(updates.count)")

        coordinator.trigger(source: .hotKey, isFrontmostSelf: false, sourcePID: 106)
        let stream2Ready = waitUntil(timeout: 0.5) { streams.count == 2 }
        streams[1].0(seed2)
        let opened2 = waitUntil(timeout: 0.5) { opened.count == 2 }
        // 第一轮回调在新一轮之后继续迟到
        streams[0].1(oldUpdate)
        streams[0].2()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.08))
        check("10.5 新一轮唤起只显示新上下文，不混入上一轮迟到状态",
              stream2Ready && opened2 && opened.count == 2
                && opened[1].1?.url == shot2 && opened[1].0 == ""
                && !updates.contains { $0.0 == "第一轮迟到选字" || $0.1?.axText == "第一轮旧文字" },
              "opened=\(opened.count) updates=\(updates.count)")
        coordinator.cancelActiveContext()
    }

    // 10.6 面板迟到回填：选字不改已有内容、AX→OCR 逐级回填、移除窗口文字/框选/移除截图后不被复活
    do {
        let shotURL = writeTinyPNG("stream-shot-106.png")
        let regionURL = writeTinyPNG("stream-region-106.png")
        let seed = AppShotResult(url: shotURL, kind: .window(title: "财报 PDF"), windowTitle: "财报 PDF", appName: "Preview", bundleId: "com.apple.Preview", axStatus: .unavailable, windowTextPending: true)
        let axUpdate = AppShotResult(url: shotURL, kind: .window(title: "财报 PDF"), windowTitle: "财报 PDF", appName: "Preview", bundleId: "com.apple.Preview", axStatus: .ok, axText: "AX 正文\n营收 42%", windowTextSource: "ax", windowTextPending: false)
        let ocrUpdate = AppShotResult(url: shotURL, kind: .window(title: "财报 PDF"), windowTitle: "财报 PDF", appName: "Preview", bundleId: "com.apple.Preview", axStatus: .ok, axText: "AX 正文\n营收 42%\n[OCR 补充]\nOCR 补充行", windowTextSource: "ax+ocr", windowTextPending: false)
        let noAppshotPanel = ComposePanelController(context: ComposeContext(
            sourceAppName: "Preview",
            sourceAppIcon: nil,
            text: "",
            screenshot: shotURL,
            screenshotKind: .window(title: "财报 PDF"),
            windowTitle: "财报 PDF",
            bots: bots,
            initialBot: "主",
            notice: nil,
            restoreApp: nil,
            appshot: nil
        ))
        noAppshotPanel.prepareOffscreenForTesting()
        check("10.6 流式种子开面板：先显示截图，不提前显示假的降级窗口文字",
              noAppshotPanel.testScreenshotSectionVisible
                && !noAppshotPanel.testWindowTextSectionVisible
                && !noAppshotPanel.testScreenshotBadgeText.contains("无窗口文字"),
              "badge=\(noAppshotPanel.testScreenshotBadgeText)")
        noAppshotPanel.applyLateSelectionText("迟到的选中文字")
        check("10.6 迟到选中文字回填到空内容卡片",
              noAppshotPanel.testContentTextView.string == "迟到的选中文字"
                && noAppshotPanel.testContentSectionVisible)
        noAppshotPanel.applyLateSelectionText("另一段迟到文字")
        check("10.6 已有内容不会被迟到选中文字覆盖",
              noAppshotPanel.testContentTextView.string == "迟到的选中文字")
        noAppshotPanel.applyLateAppshot(axUpdate)
        check("10.6 AX 文本回填窗口文字卡片，badge 更新为含窗口文字",
              noAppshotPanel.testWindowTextSectionVisible
                && noAppshotPanel.testWindowTextPreviewText.contains("营收 42%")
                && noAppshotPanel.testScreenshotBadgeText.contains("含窗口文字"),
              "caption=\(noAppshotPanel.testWindowTextCaptionText) badge=\(noAppshotPanel.testScreenshotBadgeText)")
        noAppshotPanel.testRemoveWindowTextButton.performClick(nil)
        noAppshotPanel.applyLateAppshot(ocrUpdate)
        check("10.6 用户移除窗口文字后，迟到 OCR 回填不覆盖",
              !noAppshotPanel.testWindowTextSectionVisible
                && noAppshotPanel.testWindowTextPreviewText.isEmpty)
        noAppshotPanel.close()

        // 框选替换成 regionSelection 后，旧窗口的迟到回填不得污染
        let regionPanel = ComposePanelController(context: ComposeContext(
            sourceAppName: "Preview",
            sourceAppIcon: nil,
            text: "",
            screenshot: shotURL,
            screenshotKind: .window(title: "财报 PDF"),
            windowTitle: "财报 PDF",
            bots: bots,
            initialBot: "主",
            notice: nil,
            restoreApp: nil,
            appshot: nil
        ))
        regionPanel.prepareOffscreenForTesting()
        regionPanel.applyRegionCaptureScreenshot(regionURL)
        regionPanel.applyLateAppshot(axUpdate)
        check("10.6 框选替换截图后，迟到整窗 AX/OCR 回填不污染 region 上下文",
              regionPanel.testCurrentScreenshotURL == regionURL
                && !regionPanel.testWindowTextSectionVisible)
        regionPanel.close()

        // 移除截图后，迟到回填不得把旧截图/窗口文字挂回来
        let removedPanel = ComposePanelController(context: ComposeContext(
            sourceAppName: "Preview",
            sourceAppIcon: nil,
            text: "",
            screenshot: shotURL,
            screenshotKind: .window(title: "财报 PDF"),
            windowTitle: "财报 PDF",
            bots: bots,
            initialBot: "主",
            notice: nil,
            restoreApp: nil,
            appshot: nil
        ))
        removedPanel.prepareOffscreenForTesting()
        removedPanel.testRemoveScreenshotButton.performClick(nil)
        removedPanel.applyLateAppshot(axUpdate)
        check("10.6 移除截图后，迟到窗口文字/截图回填不复活旧上下文",
              removedPanel.testCurrentScreenshotURL == nil
                && !removedPanel.testWindowTextSectionVisible
                && removedPanel.testScreenshotBadgeText == "未附截图")
        removedPanel.close()

        // 取消关闭后的面板不接受迟到回填
        let closedPanel = ComposePanelController(context: ComposeContext(
            sourceAppName: "Preview",
            sourceAppIcon: nil,
            text: "",
            screenshot: shotURL,
            screenshotKind: .window(title: "财报 PDF"),
            windowTitle: "财报 PDF",
            bots: bots,
            initialBot: "主",
            notice: nil,
            restoreApp: nil,
            appshot: nil
        ))
        closedPanel.prepareOffscreenForTesting()
        closedPanel.cancel()
        closedPanel.applyLateSelectionText("关闭后的迟到文字")
        closedPanel.applyLateAppshot(axUpdate)
        check("10.6 已取消关闭的面板拒绝迟到选字/窗口文字回填",
              closedPanel.testContentTextView.string.isEmpty
                && !closedPanel.testWindowTextSectionVisible)
        closedPanel.close()

        // 最小化期间后台补齐：保留指令草稿，恢复后能看到补齐内容
        let minimizedPanel = ComposePanelController(context: ComposeContext(
            sourceAppName: "Preview",
            sourceAppIcon: nil,
            text: "",
            screenshot: shotURL,
            screenshotKind: .window(title: "财报 PDF"),
            windowTitle: "财报 PDF",
            bots: bots,
            initialBot: "主",
            notice: nil,
            restoreApp: nil,
            appshot: nil
        ))
        minimizedPanel.prepareOffscreenForTesting()
        minimizedPanel.testInstructionTextView.string = "最小化期间保留的草稿"
        _ = minimizedPanel.minimize(activate: false)
        minimizedPanel.applyLateSelectionText("最小化期间补齐的选字")
        minimizedPanel.applyLateAppshot(axUpdate)
        check("10.6 最小化期间迟到回填保留草稿并更新上下文（恢复后可见）",
              minimizedPanel.testIsMinimized
                && minimizedPanel.testInstructionTextView.string == "最小化期间保留的草稿"
                && minimizedPanel.testContentTextView.string == "最小化期间补齐的选字"
                && minimizedPanel.testWindowTextPreviewText.contains("营收 42%"))
        _ = minimizedPanel.restoreFromMinimize(activate: false)
        check("10.6 最小化恢复后补齐内容与草稿同时保留",
              !minimizedPanel.testIsMinimized
                && minimizedPanel.testInstructionTextView.string == "最小化期间保留的草稿"
                && minimizedPanel.testContentTextView.string == "最小化期间补齐的选字"
                && minimizedPanel.testWindowTextSectionVisible)
        minimizedPanel.close()
    }

    // 10.7 发送等待：后台未完成时等待；等待中补齐的选字/AX 编入同一条发送，且只发一次
    do {
        let shotURL = writeTinyPNG("stream-shot-107.png")
        let seed = AppShotResult(url: shotURL, kind: .window(title: "财报 PDF"), windowTitle: "财报 PDF", appName: "Preview", bundleId: "com.apple.Preview", axStatus: .unavailable, windowTextPending: true)
        let axUpdate = AppShotResult(url: shotURL, kind: .window(title: "财报 PDF"), windowTitle: "财报 PDF", appName: "Preview", bundleId: "com.apple.Preview", axStatus: .ok, axText: "AX 正文\n营收 42%", windowTextSource: "ax", windowTextPending: false)
        var onScreenshot: ((AppShotResult) -> Void)?
        var onText: ((AppShotResult) -> Void)?
        var onFinished: (() -> Void)?
        var sendCount = 0
        var capturedReq: SendRequest?
        var capturedSidecar: [String: Any]?
        let panel = ComposePanelController(context: ComposeContext(
            sourceAppName: "Preview",
            sourceAppIcon: nil,
            text: "",
            screenshot: shotURL,
            screenshotKind: .window(title: "财报 PDF"),
            windowTitle: "财报 PDF",
            bots: bots,
            initialBot: "主",
            notice: nil,
            restoreApp: nil,
            appshot: nil
        )) { req, completion in
            sendCount += 1
            capturedReq = req
            if let data = FileManager.default.contents(atPath: req.appshotContextPath),
               let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
                capturedSidecar = obj
            }
            completion(SendOutcome(code: 0, stderr: "", stdout: "", timedOut: false))
        }
        check("10.7 默认发送等待预算在 0.8–1.0s 之间",
              ComposePanelController.defaultContextWaitTimeout >= 0.8
                && ComposePanelController.defaultContextWaitTimeout <= 1.0
                && TriggerContextSession.defaultSendWait <= 1.0)
        let coordinator = TextTriggerCoordinator(
            isBlocked: { false },
            isAccessibilityTrusted: { true },
            isScreenCaptureGranted: { true },
            isAutoAppShotEnabled: { true },
            promptAccessibility: {},
            readSelection: { _, _, _ in "等待中补齐的选字" },
            captureAppShotProgress: { _, _, _, screenshotCB, textCB, finishedCB in
                onScreenshot = screenshotCB
                onText = textCB
                onFinished = finishedCB
            },
            openPanel: { text, shot, _, _ in
                if !text.isEmpty { panel.applyLateSelectionText(text) }
                if let shot { panel.applyLateAppshot(shot) }
            },
            onContextUpdate: { text, shot, _ in
                if let text { panel.applyLateSelectionText(text) }
                if let shot { panel.applyLateAppshot(shot) }
            },
            startScreenshot: { _ in },
            notify: { _, _ in },
            readQueue: DispatchQueue(label: "com.onorca.a2orca.test.streaming107", attributes: .concurrent),
            mainQueue: .main
        )
        panel.prepareOffscreenForTesting()
        panel.contextWaitTimeout = 0.08
        panel.contextWaitHandler = { timeout, completion in
            coordinator.waitForPendingContext(timeout: timeout, completion: { _ in completion(false) })
        }
        coordinator.trigger(source: .hotKey, isFrontmostSelf: false, sourcePID: 107)
        let cbReady = waitUntil(timeout: 0.5) { onScreenshot != nil && onFinished != nil }
        onScreenshot?(seed)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        onText?(axUpdate)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        check("10.7 发送前上下文条件：种子已开、选字已回填、OCR 尚未完成",
              cbReady && panel.testContentTextView.string == "等待中补齐的选字"
                && panel.testWindowTextPreviewText.contains("营收 42%"))
        let t0 = Date()
        panel.testSendButton.performClick(nil)
        let sent = waitUntil(timeout: 0.8) { sendCount == 1 }
        let waitedMs = Int(Date().timeIntervalSince(t0) * 1000)
        check("10.7 后台 OCR 未完成时发送等待到预算上限再降级发送已就绪上下文（≤1.0s）",
              sent && sendCount == 1 && waitedMs >= 60 && waitedMs <= 600
                && capturedReq?.text == "等待中补齐的选字"
                && capturedReq?.images == [shotURL.path]
                && capturedSidecar?["windowTextSource"] as? String == "ax"
                && (capturedSidecar?["axText"] as? String)?.contains("营收 42%") == true,
              "sent=\(sent) waitedMs=\(waitedMs) count=\(sendCount) source=\(String(describing: capturedSidecar?["windowTextSource"]))")
        let ocrUpdate = AppShotResult(url: shotURL, kind: .window(title: "财报 PDF"), windowTitle: "财报 PDF", appName: "Preview", bundleId: "com.apple.Preview", axStatus: .ok, axText: "AX 正文\n营收 42%\n[OCR 补充]\nOCR 补充行", windowTextSource: "ax+ocr", windowTextPending: false)
        onText?(ocrUpdate)
        onFinished?()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1))
        check("10.7 发送后迟到 OCR 不重复发送、不改变已捕获请求",
              sendCount == 1 && capturedSidecar?["windowTextSource"] as? String == "ax")
        coordinator.cancelActiveContext()
        panel.close()
    }

    // 10.8 发送等待：后台在预算内完成时提前发送（不等满超时）
    do {
        let shotURL = writeTinyPNG("stream-shot-108.png")
        let seed = AppShotResult(url: shotURL, kind: .window(title: "备忘录"), windowTitle: "备忘录", appName: "Notes", bundleId: "com.apple.Notes", axStatus: .unavailable, windowTextPending: true)
        let finalUpdate = AppShotResult(url: shotURL, kind: .window(title: "备忘录"), windowTitle: "备忘录", appName: "Notes", bundleId: "com.apple.Notes", axStatus: .ok, axText: "最终窗口文字", windowTextSource: "ax+ocr", windowTextPending: false)
        var onScreenshot: ((AppShotResult) -> Void)?
        var onText: ((AppShotResult) -> Void)?
        var onFinished: (() -> Void)?
        var sendCount = 0
        var capturedSidecar: [String: Any]?
        let panel = ComposePanelController(context: ComposeContext(
            sourceAppName: "Notes",
            sourceAppIcon: nil,
            text: "",
            screenshot: shotURL,
            screenshotKind: .window(title: "备忘录"),
            windowTitle: "备忘录",
            bots: bots,
            initialBot: "主",
            notice: nil,
            restoreApp: nil,
            appshot: nil
        )) { req, completion in
            sendCount += 1
            if let data = FileManager.default.contents(atPath: req.appshotContextPath),
               let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
                capturedSidecar = obj
            }
            completion(SendOutcome(code: 0, stderr: "", stdout: "", timedOut: false))
        }
        let coordinator = TextTriggerCoordinator(
            isBlocked: { false },
            isAccessibilityTrusted: { true },
            isScreenCaptureGranted: { true },
            isAutoAppShotEnabled: { true },
            promptAccessibility: {},
            readSelection: { _, _, _ in "就绪选字" },
            captureAppShotProgress: { _, _, _, screenshotCB, textCB, finishedCB in
                onScreenshot = screenshotCB
                onText = textCB
                onFinished = finishedCB
            },
            openPanel: { text, shot, _, _ in
                if !text.isEmpty { panel.applyLateSelectionText(text) }
                if let shot { panel.applyLateAppshot(shot) }
            },
            onContextUpdate: { text, shot, _ in
                if let text { panel.applyLateSelectionText(text) }
                if let shot { panel.applyLateAppshot(shot) }
            },
            startScreenshot: { _ in },
            notify: { _, _ in },
            readQueue: DispatchQueue(label: "com.onorca.a2orca.test.streaming108", attributes: .concurrent),
            mainQueue: .main
        )
        panel.prepareOffscreenForTesting()
        panel.contextWaitTimeout = 0.6
        panel.contextWaitHandler = { timeout, completion in
            coordinator.waitForPendingContext(timeout: timeout, completion: { _ in completion(false) })
        }
        coordinator.trigger(source: .hotKey, isFrontmostSelf: false, sourcePID: 108)
        let cbReady = waitUntil(timeout: 0.5) { onScreenshot != nil && onText != nil && onFinished != nil && panel.testContentTextView.string == "就绪选字" }
        onScreenshot?(seed)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        let t0 = Date()
        panel.testSendButton.performClick(nil)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        check("10.8 后台未完成时进入等待，尚未发送", cbReady && sendCount == 0)
        onText?(finalUpdate)
        onFinished?()
        let sent = waitUntil(timeout: 0.5) { sendCount == 1 }
        let elapsedMs = Int(Date().timeIntervalSince(t0) * 1000)
        check("10.8 后台在预算内完成后立即发送（不空等满超时），携带完整 AX+OCR 窗口文字",
              sent && sendCount == 1 && elapsedMs < 400
                && capturedSidecar?["windowTextSource"] as? String == "ax+ocr"
                && (capturedSidecar?["axText"] as? String)?.contains("最终窗口文字") == true,
              "elapsedMs=\(elapsedMs) source=\(String(describing: capturedSidecar?["windowTextSource"]))")
        coordinator.cancelActiveContext()
        panel.close()
    }
}


// =========================================================================
// [11] 3.5.2 复审修复：选字定向、回退截图防截面板、pending 种子降级、框选取消保留、发送文案
// =========================================================================
print("\n[11] 3.5.2 复审修复：选字定向 / 整屏回退保护 / pending 种子元数据 / 框选取消 / 发送状态")
do {
    let pngBase64 = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg=="
    func writePNG11(_ name: String) -> URL {
        let url = v22TmpDir.appendingPathComponent(name)
        if let data = Data(base64Encoded: pngBase64) { try? data.write(to: url) }
        return url
    }
    let bots11 = [
        BotInfo(name: "主", directory: v22TmpDir.appendingPathComponent("s11b1")),
        BotInfo(name: "开发", directory: v22TmpDir.appendingPathComponent("s11b2")),
    ]

    // 11.1 选字定向：AX 元素 PID 校验 + ⌘C 定向投递到源 PID
    do {
        let ownPid = getpid()
        let ownApp = AXUIElementCreateApplication(ownPid)
        check("11.1 AX 元素归属校验：源 PID 匹配才接受，其他 PID/SystemWide 丢弃",
              SelectionReader.elementBelongsToPID(ownApp, pid: ownPid)
                && !SelectionReader.elementBelongsToPID(ownApp, pid: pid_t(1))
                && !SelectionReader.elementBelongsToPID(AXUIElementCreateSystemWide(), pid: ownPid))
        let source = CGEventSource(stateID: .privateState)
        let keyDown = CGEvent(keyboardEventSource: source, virtualKey: 8, keyDown: true)
        let keyUp = CGEvent(keyboardEventSource: source, virtualKey: 8, keyDown: false)
        var globalPosts = 0
        var directedPosts = 0
        var lastDirectedPid: pid_t = 0
        SelectionReader.postCommandC(
            keyDown: keyDown,
            keyUp: keyUp,
            to: 4242,
            postGlobal: { _ in globalPosts += 1 },
            postToPid: { _, pid in directedPosts += 1; lastDirectedPid = pid },
            sleep: {}
        )
        check("11.1 ⌘C 指定源 PID 时走 postToPid 定向投递，不发 cghid 全局事件",
              globalPosts == 0 && directedPosts == 2 && lastDirectedPid == 4242,
              "global=\(globalPosts) directed=\(directedPosts) pid=\(lastDirectedPid)")
        globalPosts = 0
        directedPosts = 0
        SelectionReader.postCommandC(
            keyDown: keyDown,
            keyUp: keyUp,
            to: nil,
            postGlobal: { _ in globalPosts += 1 },
            postToPid: { _, _ in directedPosts += 1 },
            sleep: {}
        )
        check("11.1 ⌘C 无源 PID 时保持全局投递兼容旧调用",
              globalPosts == 2 && directedPosts == 0,
              "global=\(globalPosts) directed=\(directedPosts)")
    }

    // 11.2 选字先弹面板后：禁止整屏回退截到 A2Orca 面板；窗口 -l 截图仍可后续回填
    do {
        let shotURL = writePNG11("region-fallback-guard.png")
        let seed = AppShotResult(
            url: shotURL,
            kind: .window(title: "目标窗口"),
            windowTitle: "目标窗口",
            appName: "Preview",
            bundleId: "com.apple.Preview",
            axStatus: .unavailable,
            windowTextPending: true
        )
        var opened: [(String, AppShotResult?)] = []
        var updates: [(String?, AppShotResult?)] = []
        var fallbackToken: ReadCancellationToken?
        var onScreenshot: ((AppShotResult) -> Void)?
        var onFinished: (() -> Void)?
        let coordinator = TextTriggerCoordinator(
            isBlocked: { false },
            isAccessibilityTrusted: { true },
            isScreenCaptureGranted: { true },
            isAutoAppShotEnabled: { true },
            promptAccessibility: {},
            readSelection: { _, _, _ in "先到的选中文字" },
            captureAppShotProgress: { _, _, fallbackCancellation, screenshotCB, _, finishedCB in
                fallbackToken = fallbackCancellation
                onScreenshot = screenshotCB
                onFinished = finishedCB
            },
            openPanel: { text, shot, _, _ in opened.append((text, shot)) },
            onContextUpdate: { text, shot, _ in updates.append((text, shot)) },
            startScreenshot: { _ in },
            notify: { _, _ in },
            readQueue: DispatchQueue(label: "com.onorca.a2orca.test.s11.2", attributes: .concurrent),
            mainQueue: .main
        )
        coordinator.trigger(source: .hotKey, isFrontmostSelf: false, sourcePID: 202)
        let openedOnText = waitUntil(timeout: 0.5) { !opened.isEmpty && fallbackToken != nil }
        check("11.2 选字先弹面板：立即作废整屏回退令牌，避免把已上屏的 A2Orca 截进去",
              openedOnText && opened.count == 1 && opened[0].0 == "先到的选中文字"
                && fallbackToken?.isCancelled == true,
              "opened=\(opened.count) fallbackCancelled=\(fallbackToken?.isCancelled ?? false)")
        onScreenshot?(seed)
        let windowShotBackfilled = waitUntil(timeout: 0.5) {
            updates.contains { $0.1?.url == shotURL }
        }
        check("11.2 仅禁用整屏回退，窗口 -l 截图仍可迟到回填到已开面板",
              windowShotBackfilled && opened.count == 1)
        onFinished?()
        coordinator.cancelActiveContext()

        let parentA = ReadCancellationToken()
        let parentB = ReadCancellationToken()
        let child = ReadCancellationToken()
        child.addParent(parentA)
        child.addParent(parentB)
        let initiallyClear = !child.isCancelled
        parentB.cancel()
        check("11.2 ReadCancellationToken 父令牌传播：任一父令牌取消即取消",
              initiallyClear && child.isCancelled)
        let cancelledA = ReadCancellationToken(); cancelledA.cancel()
        let cancelledB = ReadCancellationToken(); cancelledB.cancel()
        check("11.2 整屏回退守卫：主取消或回退取消任一成立都跳过 screenFallback",
              AppShotCapturer.shouldRunScreenFallback(
                  cancellation: ReadCancellationToken(),
                  screenFallbackCancellation: ReadCancellationToken()
              )
                && !AppShotCapturer.shouldRunScreenFallback(
                    cancellation: cancelledA,
                    screenFallbackCancellation: ReadCancellationToken()
                )
                && !AppShotCapturer.shouldRunScreenFallback(
                    cancellation: ReadCancellationToken(),
                    screenFallbackCancellation: cancelledB
                ))
    }

    // 11.3 & 11.5 pending 种子发送超时：保留元数据、写 ax_timeout 降级 sidecar；状态文案只在实际等待时显示并恢复
    do {
        let shotURL = writePNG11("pending-seed-timeout.png")
        let pendingContext = AppShotContext(
            appName: "Preview",
            bundleId: "com.apple.Preview",
            windowTitle: "财报 PDF",
            axStatus: .unavailable,
            axText: "",
            windowTextSource: "ax"
        )
        var sendCount = 0
        var capturedReq: SendRequest?
        var capturedSidecar: [String: Any]?
        var statusAtSend = ""
        var waitHandlerCalls = 0
        var pendingCompletion: ((Bool) -> Void)?
        var panelRef: ComposePanelController?
        let panel = ComposePanelController(context: ComposeContext(
            sourceAppName: "Preview",
            sourceAppIcon: nil,
            text: "",
            screenshot: shotURL,
            screenshotKind: .window(title: "财报 PDF"),
            windowTitle: "财报 PDF",
            bots: bots11,
            initialBot: "主",
            notice: nil,
            restoreApp: nil,
            appshot: pendingContext,
            appshotPending: true,
            configuredTargetBot: "主"
        )) { req, completion in
            sendCount += 1
            capturedReq = req
            statusAtSend = panelRef?.testStatusText ?? ""
            if let data = FileManager.default.contents(atPath: req.appshotContextPath),
               let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
                capturedSidecar = obj
            }
            completion(SendOutcome(code: 0, stderr: "", stdout: "", timedOut: false))
        }
        panelRef = panel
        panel.prepareOffscreenForTesting()
        check("11.3 pending 种子首屏：截图可见、窗口文字卡片隐藏、不提前显示假的降级标签",
              panel.testScreenshotSectionVisible
                && !panel.testWindowTextSectionVisible
                && !panel.testScreenshotBadgeText.contains("无窗口文字"),
              "badge=\(panel.testScreenshotBadgeText)")
        panel.hasPendingContextForSend = { true }
        panel.contextWaitTimeout = 0.05
        panel.contextWaitHandler = { _, completion in
            waitHandlerCalls += 1
            pendingCompletion = completion
        }
        panel.testInstructionTextView.string = "pending 种子超时也要带元数据"
        panel.testSendButton.performClick(nil)
        check("11.5 确实在等待时显示「正在补齐窗口上下文…」且尚未发送",
              waitHandlerCalls == 1 && pendingCompletion != nil && sendCount == 0
                && panel.testStatusText == "正在补齐窗口上下文…",
              "waitCalls=\(waitHandlerCalls) status=\(panel.testStatusText) count=\(sendCount)")
        pendingCompletion?(true)
        let sent = waitUntil(timeout: 0.5) { sendCount == 1 }
        check("11.5 等待结束开始发送前状态恢复为「正在新建会话发送…」",
              sent && statusAtSend == "正在新建会话发送…",
              "statusAtSend=\(statusAtSend) sent=\(sent)")
        let sidecar = capturedSidecar
        let argv = capturedReq.map { Bridge.arguments(for: $0) } ?? []
        check("11.3 pending 种子发送超时：仍写 sidecar 并保留 App/bundle/窗口标题与 ax_timeout 降级标记",
              sent && capturedReq?.images == [shotURL.path]
                && argv.contains("--appshot-context")
                && (argv.firstIndex(of: "--appshot-context").map { argv[$0 + 1] } == capturedReq?.appshotContextPath)
                && sidecar?["appName"] as? String == "Preview"
                && sidecar?["bundleId"] as? String == "com.apple.Preview"
                && sidecar?["windowTitle"] as? String == "财报 PDF"
                && sidecar?["axStatus"] as? String == "ax_timeout"
                && (sidecar?["axText"] as? String ?? "") == ""
                && sidecar?["windowTextSource"] as? String == "ax",
              "sidecar=\(String(describing: sidecar)) argv=\(argv)")
        panel.close()

        // pending==0 时不显示「正在补齐窗口上下文…」、不进入等待，直接保持发送文案
        let shotURL2 = writePNG11("no-pending-status.png")
        var sendCount2 = 0
        var statusAtSend2 = ""
        var waitCalls2 = 0
        var panel2Ref: ComposePanelController?
        let panel2 = ComposePanelController(context: ComposeContext(
            sourceAppName: "Preview",
            sourceAppIcon: nil,
            text: "已有上下文",
            screenshot: shotURL2,
            screenshotKind: .window(title: "无待补齐"),
            windowTitle: "无待补齐",
            bots: bots11,
            initialBot: "主",
            notice: nil,
            restoreApp: nil,
            appshot: nil
        )) { _, completion in
            sendCount2 += 1
            statusAtSend2 = panel2Ref?.testStatusText ?? ""
            completion(SendOutcome(code: 0, stderr: "", stdout: "", timedOut: false))
        }
        panel2Ref = panel2
        panel2.prepareOffscreenForTesting()
        panel2.hasPendingContextForSend = { false }
        panel2.contextWaitHandler = { _, completion in
            waitCalls2 += 1
            completion(false)
        }
        panel2.testInstructionTextView.string = "没有后台任务"
        panel2.testSendButton.performClick(nil)
        let sent2 = waitUntil(timeout: 0.5) { sendCount2 == 1 }
        check("11.5 无 pending 后台任务时不显示「正在补齐窗口上下文…」也不走等待",
              sent2 && waitCalls2 == 0 && statusAtSend2 == "正在新建会话发送…",
              "waitCalls=\(waitCalls2) statusAtSend=\(statusAtSend2)")
        panel2.close()
    }

    // 11.4 pending 上下文时框选后取消：不得提前取消旧会话，迟到补齐仍可回填，旧截图/窗口文字保留
    do {
        let oldShot = writePNG11("region-cancel-pending-old.png")
        let oldAppshot = AppShotContext(
            appName: "Preview",
            bundleId: "com.apple.Preview",
            windowTitle: "旧窗口",
            axStatus: .ok,
            axText: "旧窗口文字",
            windowTextSource: "ax"
        )
        let panel = ComposePanelController(context: ComposeContext(
            sourceAppName: "Preview",
            sourceAppIcon: nil,
            text: "",
            screenshot: oldShot,
            screenshotKind: .window(title: "旧窗口"),
            windowTitle: "旧窗口",
            bots: bots11,
            initialBot: "主",
            notice: nil,
            restoreApp: nil,
            appshot: oldAppshot
        ))
        panel.prepareOffscreenForTesting()
        panel.testInstructionTextView.string = "框选取消后保留的草稿"
        let delegate = AppDelegate(launchShowsDashboard: false, launchInBackground: true)
        delegate.testComposePanel = panel
        delegate.testManualShotPermissionProvider = { true }
        delegate.testScreenCapturePermissionProvider = { true }
        delegate.testManualShotCaptureHandler = nil
        var onScreenshot: ((AppShotResult) -> Void)?
        var onText: ((AppShotResult) -> Void)?
        var onFinished: (() -> Void)?
        let coordinator = TextTriggerCoordinator(
            isBlocked: { false },
            isAccessibilityTrusted: { true },
            isScreenCaptureGranted: { true },
            isAutoAppShotEnabled: { true },
            promptAccessibility: {},
            readSelection: { _, _, _ in nil },
            captureAppShotProgress: { _, _, _, screenshotCB, textCB, finishedCB in
                onScreenshot = screenshotCB
                onText = textCB
                onFinished = finishedCB
            },
            openPanel: { _, _, _, _ in },
            onContextUpdate: { text, shot, _ in
                if let text { panel.applyLateSelectionText(text) }
                if let shot { panel.applyLateAppshot(shot) }
            },
            startScreenshot: { _ in },
            notify: { _, _ in },
            readQueue: DispatchQueue(label: "com.onorca.a2orca.test.s11.4", attributes: .concurrent),
            mainQueue: .main
        )
        delegate.testTriggerCoordinator = coordinator
        let initialSeed = AppShotResult(
            url: oldShot,
            kind: .window(title: "旧窗口"),
            windowTitle: "旧窗口",
            appName: "Preview",
            bundleId: "com.apple.Preview",
            axStatus: .unavailable,
            windowTextPending: true
        )
        coordinator.trigger(source: .hotKey, isFrontmostSelf: false, sourcePID: 204)
        let callbacksReady = waitUntil(timeout: 0.5) { onScreenshot != nil && onText != nil && onFinished != nil }
        onScreenshot?(initialSeed)
        let coordinatorOpen = waitUntil(timeout: 0.5) { !coordinator.isReading }
        var overlayCompletion: ((CGRect?) -> Void)?
        delegate.testOverlayBeginHandler = { _, completion in overlayCompletion = completion }
        delegate.testWireRegionCaptureHandler(for: panel)
        panel.testRegionCaptureButton.performClick(nil)
        let enteredOverlay = waitUntil(timeout: 0.5) {
            panel.testIsMinimized && delegate.testHasActiveOverlay && overlayCompletion != nil
        }
        check("11.4 面板点框选：进入遮罩并保留原面板/草稿",
              callbacksReady && coordinatorOpen && enteredOverlay
                && delegate.testComposePanel === panel
                && panel.testInstructionTextView.string == "框选取消后保留的草稿",
              "ready=\(callbacksReady) open=\(coordinatorOpen) overlay=\(enteredOverlay)")
        overlayCompletion?(nil)
        let restored = waitUntil(timeout: 0.5) {
            !panel.testIsMinimized && !delegate.testHasActiveOverlay
        }
        check("11.4 框选取消：恢复同一面板且旧截图/窗口文字保留",
              restored && panel.testCurrentScreenshotURL == oldShot
                && panel.testWindowTextPreviewText == "旧窗口文字"
                && panel.testInstructionTextView.string == "框选取消后保留的草稿")
        let lateUpdate = AppShotResult(
            url: oldShot,
            kind: .window(title: "旧窗口"),
            windowTitle: "旧窗口",
            appName: "Preview",
            bundleId: "com.apple.Preview",
            axStatus: .ok,
            axText: "旧窗口文字\n后台补齐的新行",
            windowTextSource: "ax+ocr",
            windowTextPending: false
        )
        onText?(lateUpdate)
        let lateApplied = waitUntil(timeout: 0.5) {
            panel.testWindowTextPreviewText.contains("后台补齐的新行")
        }
        check("11.4 pending 上下文时框选后取消：不取消后台会话，迟到补齐仍能回填旧面板",
              lateApplied && panel.testCurrentScreenshotURL == oldShot
                && panel.testContentTextView.string.isEmpty,
              "applied=\(lateApplied) preview=\(panel.testWindowTextPreviewText.prefix(40))")
        onFinished?()
        coordinator.cancelActiveContext()
        delegate.testComposePanel = nil
        delegate.testTriggerCoordinator = nil
        delegate.testOverlayBeginHandler = nil
        panel.close()
    }
}

cleanupV22Tmp()

print("")
print("汇总：\(total - failed)/\(total) 项通过")
if failed > 0 { print("有 \(failed) 项失败") }
cleanupAndExit(failed == 0 ? 0 : 1)
