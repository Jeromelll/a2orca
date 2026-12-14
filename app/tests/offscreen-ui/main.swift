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

var total = 0
var failed = 0

func check(_ name: String, _ condition: @autoclosure () -> Bool, _ detail: String = "") {
    total += 1
    let ok = condition()
    if !ok { failed += 1 }
    let suffix = detail.isEmpty ? "" : " —— \(detail)"
    print("  \(ok ? "✓" : "✗") \(name)\(suffix)")
}

func makeEscEvent(windowNumber: Int, modifiers: NSEvent.ModifierFlags = []) -> NSEvent {
    NSEvent.keyEvent(
        with: .keyDown,
        location: .zero,
        modifierFlags: modifiers,
        timestamp: ProcessInfo.processInfo.systemUptime,
        windowNumber: windowNumber,
        context: nil,
        characters: "\u{1b}",
        charactersIgnoringModifiers: "\u{1b}",
        isARepeat: false,
        keyCode: 53
    )!
}

func makeController(
    text: String = "被选中的一段测试文字",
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
    controller.prepareOffscreenForTesting(origin: CGPoint(x: -10000, y: -10000))
    return (controller, spy)
}

// 必须先设为 .prohibited：不进 Dock、不激活、不弹窗。
let app = NSApplication.shared
app.setActivationPolicy(.prohibited)

// 独立测试 defaults suite，绝不碰真实 com.onorca.entry
let testSuiteName = "com.onorca.a2orca.test"
let testDefaults = UserDefaults(suiteName: testSuiteName)!
testDefaults.removePersistentDomain(forName: testSuiteName)
defer {
    testDefaults.removePersistentDomain(forName: testSuiteName)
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

do {
    let (controller, spy) = makeController()
    let tv = controller.testContentTextView
    _ = controller.testPanel.makeFirstResponder(tv)
    tv.doCommand(by: #selector(NSResponder.complete(_:)))
    check("正常状态：NSTextView doCommand(complete:) 触发 cancel", spy.cancelCount == 1 && controller.isCancelled)
}

do {
    let (controller, spy) = makeController()
    let popup = controller.testBotPopup
    _ = controller.testPanel.makeFirstResponder(popup)
    controller.testPanel.sendEvent(makeEscEvent(windowNumber: controller.testPanel.windowNumber))
    check("正常状态：焦点在 botPopup 时按 Esc 触发 cancel", spy.cancelCount == 1 && controller.isCancelled)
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
// [2] 触发策略：无权限 / 空选区绝不弹空面板；手动入口允许；reading 状态机防卡死
// =========================================================================
print("[2] ⌥⌘O 空选区与未授权拦截 / 手动入口 / reading 状态机")

// 2.1 未授权时按 ⌥⌘O：绝不弹面板，走轻量通知
do {
    var openedPanels = 0
    var notifications: [(String, String)] = []
    var promptCount = 0

    let coordinator = TextTriggerCoordinator(
        isBlocked: { false },
        isAccessibilityTrusted: { false },
        promptAccessibility: { promptCount += 1 },
        hotKeyDisplay: { "⌥⌘O" },
        readSelection: { _, _ in fatalError("未授权时不该读选区") },
        openPanel: { _, _, _ in openedPanels += 1 },
        notify: { title, msg in notifications.append((title, msg)) }
    )
    coordinator.trigger(source: .hotKey, isFrontmostSelf: false)
    check("未授权按 ⌥⌘O：绝不打开面板", openedPanels == 0)
    check("未授权按 ⌥⌘O：触发非阻塞权限提示", promptCount == 1)
    check("未授权按 ⌥⌘O：发送轻量通知提醒辅助功能权限", notifications.count == 1 && notifications[0].0.contains("辅助功能"))
    check("未授权按 ⌥⌘O：isReading 保持 false", !coordinator.isReading)
}

// 2.2 已授权按 ⌥⌘O 但读到空串 / 全空白 / nil：绝不弹面板
for (label, sample) in [("nil", Optional<String>.none), ("空串", ""), ("全空白换行", "   \n\t  ")] {
    var openedPanels = 0
    var notifications: [(String, String)] = []
    let coordinator = TextTriggerCoordinator(
        isBlocked: { false },
        isAccessibilityTrusted: { true },
        promptAccessibility: { },
        hotKeyDisplay: { "⌥⌘O" },
        readSelection: { _, _ in sample },
        openPanel: { _, _, _ in openedPanels += 1 },
        notify: { title, msg in notifications.append((title, msg)) },
        readQueue: .global(qos: .userInitiated),
        mainQueue: .main
    )
    coordinator.trigger(source: .hotKey, isFrontmostSelf: false)
    let deadline = Date().addingTimeInterval(1.0)
    while coordinator.isReading && Date() < deadline {
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
    }
    check("已授权按 ⌥⌘O 读到 \(label)：绝不打开空面板", openedPanels == 0)
    check("已授权按 ⌥⌘O 读到 \(label)：reading 正确复位为 false", !coordinator.isReading)
    check("已授权按 ⌥⌘O 读到 \(label)：发轻量通知（不弹窗不抢焦点）", notifications.count == 1)
}

// 2.3 已授权按 ⌥⌘O 抓到有效选中文字：正常打开面板且保留原缩进
do {
    var openedText: String?
    var openedNotice: String?
    var openedRestore: Bool?
    var notifications = 0
    let coordinator = TextTriggerCoordinator(
        isBlocked: { false },
        isAccessibilityTrusted: { true },
        promptAccessibility: { },
        hotKeyDisplay: { "⌥⌘O" },
        readSelection: { _, _ in "  let x = 1\n  let y = 2" },
        openPanel: { text, notice, shouldRestore in
            openedText = text
            openedNotice = notice
            openedRestore = shouldRestore
        },
        notify: { _, _ in notifications += 1 }
    )
    coordinator.trigger(source: .hotKey, isFrontmostSelf: false)
    let deadline = Date().addingTimeInterval(1.0)
    while openedText == nil && Date() < deadline {
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
    }
    check("已授权按 ⌥⌘O 抓到有效文字：打开面板且保留原始缩进", openedText == "  let x = 1\n  let y = 2")
    check("已授权按 ⌥⌘O 抓到有效文字：无多余 notice、无通知、归还焦点标志为 true", openedNotice == nil && notifications == 0 && openedRestore == true)
    check("已授权按 ⌥⌘O 抓到有效文字：reading 复位为 false", !coordinator.isReading)
}

// 2.4 手动入口（引导窗口「试着派活」/ 菜单）：未授权或空选区允许打开手输面板
do {
    var openedText: String?
    var openedNotice: String?
    let coordinator = TextTriggerCoordinator(
        isBlocked: { false },
        isAccessibilityTrusted: { false },
        promptAccessibility: { },
        hotKeyDisplay: { "⌥⌘O" },
        readSelection: { _, _ in nil },
        openPanel: { text, notice, _ in openedText = text; openedNotice = notice },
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
        promptAccessibility: { },
        hotKeyDisplay: { "⌥⌘O" },
        readSelection: { _, _ in readCalled = true; return "" },
        openPanel: { text, notice, _ in openedText = text; openedNotice = notice },
        notify: { _, _ in }
    )
    // 当从引导窗口点击「试着派活」时前台是本 App 自己，不应在自己身上模拟 ⌘C
    coordinator.trigger(source: .manual, isFrontmostSelf: true)
    check("手动入口（前台为本 App）：跳过跨进程读选区直接开手输面板", !readCalled && openedText == "" && openedNotice != nil)
}

// 2.5 readingSelection 超时看门狗防卡死 + 过期回调丢弃
do {
    let gate = SelectionReadGate(queue: .main)
    var timedOut = 0
    let token1 = gate.begin(timeout: 0.08) { timedOut += 1 }
    check("SelectionReadGate 首次 begin 成功且 isReading == true", token1 != nil && gate.isReading)
    check("SelectionReadGate 读取期间重入 begin 返回 nil", gate.begin(timeout: 0.08) { } == nil)

    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.14))
    check("SelectionReadGate 超时后自动复位 isReading == false 并触发超时回调", !gate.isReading && timedOut == 1)
    check("SelectionReadGate 过期 token 的 finish 返回 false（丢弃迟到结果）", !gate.finish(token: token1!))

    let token2 = gate.begin(timeout: 0.5) { timedOut += 1 }
    check("SelectionReadGate 超时复位后下次热键可正常进入", token2 != nil && gate.isReading)
    check("SelectionReadGate 正常 finish 返回 true 且复位 isReading", gate.finish(token: token2!) && !gate.isReading)
}

// 2.5b TextTriggerCoordinator 端到端超时恢复与迟到结果丢弃
do {
    var openedTexts: [String] = []
    var notifications: [(String, String)] = []
    var shouldHang = true
    let coordinator = TextTriggerCoordinator(
        isBlocked: { false },
        isAccessibilityTrusted: { true },
        promptAccessibility: { },
        hotKeyDisplay: { "⌥⌘O" },
        readSelection: { _, _ in
            if shouldHang {
                usleep(180_000)
                return "迟到的过期选区"
            }
            return "恢复后的新选区"
        },
        openPanel: { text, _, _ in openedTexts.append(text) },
        notify: { title, msg in notifications.append((title, msg)) },
        readQueue: DispatchQueue(label: "com.onorca.a2orca.test.hang", attributes: .concurrent),
        mainQueue: .main,
        readTimeout: 0.06
    )

    coordinator.trigger(source: .hotKey, isFrontmostSelf: false)
    let t1 = Date().addingTimeInterval(0.35)
    while coordinator.isReading && Date() < t1 {
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
    }
    check("读选区卡死超时：isReading 自动复位为 false", !coordinator.isReading)
    check("读选区卡死超时：发超时通知且不开面板", notifications.count == 1 && openedTexts.isEmpty)

    // 等迟到的后台线程跑完，确认过期选区被丢弃不会突然弹窗
    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.18))
    check("读选区卡死后迟到结果被丢弃，绝不补弹面板", openedTexts.isEmpty)

    // 下一次热键正常恢复
    shouldHang = false
    coordinator.trigger(source: .hotKey, isFrontmostSelf: false)
    let t2 = Date().addingTimeInterval(0.5)
    while openedTexts.isEmpty && Date() < t2 {
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
    }
    check("超时恢复后下一次 ⌥⌘O 正常读选区并开面板", openedTexts == ["恢复后的新选区"] && !coordinator.isReading)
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
print("汇总：\(total - failed)/\(total) 项通过")
if failed > 0 { print("有 \(failed) 项失败") }
exit(failed == 0 ? 0 : 1)
