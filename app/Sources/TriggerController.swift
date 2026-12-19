import AppKit
import Foundation

/// 触发「派活」的来源。
/// - `doubleTapOption`：双击修饰键（默认 ⌥；默认自动附带当前窗口截图 AppShot，有选字一并附带强调；关闭默认 AppShot 时回退「有选字发文字、无选字框选截图」）；
/// - `hotKey`：组合键（Carbon 全局热键，不需要辅助功能权限；抓选字仍需要辅助功能权限）；
/// - `manual`：主动手动入口（控制台「试着派活」/ 菜单点击），允许打开手输面板。
enum TextTriggerSource: Equatable {
    case doubleTapOption
    case hotKey
    case manual
}

/// 触发判定结果（纯数据，便于离屏与 `--self-check` 直接单测）。
enum TextTriggerAction: Equatable {
    /// 打开派活面板（可同时带自动窗口截图 AppShot 与选中文字，或单独带其中之一）。
    case openPanel(text: String, screenshot: AppShotResult?, notice: String?)
    /// 进入手动框选截图遮罩。
    case startScreenshot(notice: String?)
    /// 仅发轻量非阻塞系统通知，绝不弹空面板、绝不抢焦点。
    case notifyOnly(title: String, message: String)
    /// 静默忽略。
    case ignore(reason: String)
}

/// 纯策略：决定「唤起快捷键」或手动入口在不同权限、开关与抓取结果下的唯一动作。
enum TextTriggerPolicy {
    static func isValidSelection(_ text: String?) -> Bool {
        SelectionReader.isValidSelection(text)
    }

    /// 抓取之前：检查权限状态。返回 nil 表示可继续进入后台抓取阶段。
    static func decideBeforeReading(
        source: TextTriggerSource,
        accessibilityTrusted: Bool,
        screenCaptureGranted: Bool,
        autoAppShot: Bool = true,
        shortcutDisplay: String = Settings.triggerShortcutDisplay
    ) -> TextTriggerAction? {
        switch source {
        case .doubleTapOption:
            if accessibilityTrusted { return nil }
            if screenCaptureGranted {
                if autoAppShot {
                    // 已授录屏且开启默认 AppShot：允许继续后台抓 AppShot（跳过 AX 选字），绝不阻塞。
                    return nil
                }
                return .startScreenshot(
                    notice: "未授辅助功能权限，已切入框选截图；外部 App 响应\(shortcutDisplay)与抓取选中文字需先开启「辅助功能」。"
                )
            }
            return .notifyOnly(
                title: "A2Orca 需要系统权限",
                message: "外部 App 响应\(shortcutDisplay)与读取选中文字需开启「辅助功能」，默认附带窗口截图需开启「屏幕录制」（系统设置 → 隐私与安全性）。"
            )
        case .hotKey:
            // 组合键走 Carbon RegisterEventHotKey，触发本身不需要辅助功能权限；
            // 但读选字/截图缺权限时与双击修饰键同一红线：无字可读且有录屏才进框选，否则只发轻量通知，绝不弹空面板。
            if accessibilityTrusted { return nil }
            if screenCaptureGranted {
                if autoAppShot { return nil }
                return .startScreenshot(
                    notice: "已触发 \(shortcutDisplay)；未授辅助功能权限无法读取选中文字，已切入框选截图；外部 App 响应\(shortcutDisplay)抓取选中文字需先开启「辅助功能」。"
                )
            }
            return .notifyOnly(
                title: "A2Orca 需要系统权限",
                message: "已触发 \(shortcutDisplay)；读取选中文字需开启「辅助功能」，自动附带窗口截图或框选截图需开启「屏幕录制」（系统设置 → 隐私与安全性）。"
            )
        case .manual:
            if accessibilityTrusted { return nil }
            return .openPanel(
                text: "",
                screenshot: nil,
                notice: "还没有辅助功能权限：已弹出系统授权提示。授权后\(shortcutDisplay)即可自动抓选字；这里也可以直接手输。"
            )
        }
    }

    /// 抓取之后：按 `autoAppShot` 与实际产物分流，严守「无图且无字时绝不弹空面板」红线。
    static func decideAfterCapture(
        source: TextTriggerSource,
        text: String?,
        appShot: AppShotResult?,
        autoAppShot: Bool,
        screenCaptureGranted: Bool,
        accessibilityTrusted: Bool = true,
        shortcutDisplay: String = Settings.triggerShortcutDisplay
    ) -> TextTriggerAction {
        let validText = (text != nil && isValidSelection(text)) ? text! : ""
        let hasText = !validText.isEmpty
        let hasShot = appShot != nil

        switch source {
        case .manual:
            if hasShot || hasText {
                return .openPanel(text: validText, screenshot: appShot, notice: nil)
            }
            return .openPanel(
                text: "",
                screenshot: nil,
                notice: "没读到选中文字（这个 App 可能不暴露选区）。直接手输要发的内容就行。"
            )

        case .hotKey:
            return decideShortcutAfterCapture(
                source: .hotKey,
                validText: validText,
                hasText: hasText,
                hasShot: hasShot,
                appShot: appShot,
                autoAppShot: autoAppShot,
                screenCaptureGranted: screenCaptureGranted,
                accessibilityTrusted: accessibilityTrusted,
                shortcutDisplay: shortcutDisplay
            )

        case .doubleTapOption:
            return decideShortcutAfterCapture(
                source: .doubleTapOption,
                validText: validText,
                hasText: hasText,
                hasShot: hasShot,
                appShot: appShot,
                autoAppShot: autoAppShot,
                screenCaptureGranted: screenCaptureGranted,
                accessibilityTrusted: accessibilityTrusted,
                shortcutDisplay: shortcutDisplay
            )
        }
    }

    /// 快捷键（双击修饰键 / 组合键）抓取后的统一分流：严守「无图且无字时绝不弹空面板」红线。
    private static func decideShortcutAfterCapture(
        source: TextTriggerSource,
        validText: String,
        hasText: Bool,
        hasShot: Bool,
        appShot: AppShotResult?,
        autoAppShot: Bool,
        screenCaptureGranted: Bool,
        accessibilityTrusted: Bool,
        shortcutDisplay: String
    ) -> TextTriggerAction {
        let isCombo = source == .hotKey
        let triggerWord = isCombo ? "用\(shortcutDisplay)触发时" : "响应\(shortcutDisplay)并"
        if autoAppShot {
            if hasShot && hasText {
                return .openPanel(text: validText, screenshot: appShot, notice: nil)
            }
            if hasShot {
                let notice = accessibilityTrusted
                    ? nil
                    : "已附窗口截图；授予「辅助功能」后可在外部 App \(triggerWord)附带选中文字。"
                return .openPanel(text: "", screenshot: appShot, notice: notice)
            }
            if hasText {
                let notice = screenCaptureGranted
                    ? nil
                    : "未授屏幕录制权限，本次仅发送选中文字（开启屏幕录制后\(shortcutDisplay)会默认附带窗口截图）。"
                return .openPanel(text: validText, screenshot: nil, notice: notice)
            }
            return .notifyOnly(
                title: "A2Orca 未获取到窗口截图或选中文字",
                message: screenCaptureGranted
                    ? "未检测到选中文字，窗口截图也未成功；请重试或从菜单栏点「框选截图」。"
                    : "未检测到选中文字；请到「系统设置 → 隐私与安全性 → 屏幕录制」勾选 A2Orca 并退出重开，\(shortcutDisplay)将默认附带窗口截图。"
            )
        }

        // autoAppShot == false：经典「有选字发文字、无选字进手动框选截图」；无录屏权限时只发轻量通知。
        if hasText {
            return .openPanel(text: validText, screenshot: nil, notice: nil)
        }
        if screenCaptureGranted {
            return .startScreenshot(notice: nil)
        }
        return .notifyOnly(
            title: "A2Orca 未检测到选中文字",
            message: "未检测到选中文字；如需\(shortcutDisplay)自动框选截图，请到「系统设置 → 隐私与安全性 → 屏幕录制」勾选 A2Orca 并退出重开。"
        )
    }

    /// 兼容旧调用点（默认按 `autoAppShot = false` 的纯文本分流）。
    static func decideAfterReading(
        source: TextTriggerSource,
        text: String?,
        screenCaptureGranted: Bool
    ) -> TextTriggerAction {
        decideAfterCapture(
            source: source,
            text: text,
            appShot: nil,
            autoAppShot: false,
            screenCaptureGranted: screenCaptureGranted,
            accessibilityTrusted: true
        )
    }
}

/// 单次选区/截图读取的凭证：携带唯一代数 id 与线程安全取消令牌。
struct SelectionReadTicket {
    let id: UInt64
    let cancellation: ReadCancellationToken
}

/// 保护 `readingSelection` 标志位的状态闸：
/// - 防止重复触发导致并发读选区/并发截图；
/// - 带超时看门狗，即使底层 AX/剪贴板/screencapture 卡死也会在超时后自动取消后台令牌、复位状态并丢弃过期回调。
final class SelectionReadGate {
    private(set) var isReading = false
    private var activeToken: UInt64 = 0
    private var activeCancellation: ReadCancellationToken?
    private var watchdog: DispatchWorkItem?
    private let queue: DispatchQueue

    init(queue: DispatchQueue = .main) {
        self.queue = queue
    }

    func begin(timeout: TimeInterval = TextTriggerCoordinator.defaultReadTimeout, onTimeout: @escaping () -> Void) -> SelectionReadTicket? {
        guard !isReading else { return nil }
        isReading = true
        activeToken &+= 1
        let token = activeToken
        let cancellation = ReadCancellationToken()
        activeCancellation = cancellation
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.isReading, self.activeToken == token else { return }
            cancellation.cancel()
            self.activeCancellation = nil
            self.isReading = false
            self.watchdog = nil
            onTimeout()
        }
        watchdog = item
        queue.asyncAfter(deadline: .now() + timeout, execute: item)
        return SelectionReadTicket(id: token, cancellation: cancellation)
    }

    @discardableResult
    func finish(token: UInt64) -> Bool {
        guard isReading, activeToken == token else { return false }
        watchdog?.cancel()
        watchdog = nil
        activeCancellation = nil
        isReading = false
        return true
    }

    func reset() {
        watchdog?.cancel()
        watchdog = nil
        activeCancellation?.cancel()
        activeCancellation = nil
        isReading = false
        activeToken &+= 1
    }
}

/// 并行后台抓取时的线程安全结果容器。
private final class ParallelCaptureBox {
    private let lock = NSLock()
    private var textValue: String?
    private var shotValue: AppShotResult?

    func setText(_ value: String?) {
        lock.lock()
        textValue = value
        lock.unlock()
    }

    func setShot(_ value: AppShotResult?) {
        lock.lock()
        shotValue = value
        lock.unlock()
    }

    func snapshot() -> (text: String?, shot: AppShotResult?) {
        lock.lock()
        defer { lock.unlock() }
        return (textValue, shotValue)
    }
}

/// 编排「唤起快捷键（默认双击 ⌥，默认并行 AppShot + 选字强调）」与手动派活流程（依赖全部可注入，供离屏测试无副作用验证）。
final class TextTriggerCoordinator {
    /// 默认看门狗超时严格大于 AppShot 3.0s 总预算，避免提前掐死正常回退中的截图。
    static let defaultReadTimeout: TimeInterval = 4.0

    private let gate: SelectionReadGate
    private let isBlocked: () -> Bool
    private let isAccessibilityTrusted: () -> Bool
    private let isScreenCaptureGranted: () -> Bool
    private let isAutoAppShotEnabled: () -> Bool
    private let shortcutDisplayProvider: () -> String
    private let promptAccessibility: () -> Void
    private let readSelection: (TextTriggerSource, pid_t?, ReadCancellationToken) -> String?
    private let captureAppShot: (pid_t?, ReadCancellationToken) -> AppShotResult?
    private let openPanel: (_ text: String, _ screenshot: AppShotResult?, _ notice: String?, _ shouldRestoreFocus: Bool) -> Void
    private let startScreenshot: (_ notice: String?) -> Void
    private let notify: (_ title: String, _ message: String) -> Void
    private let readQueue: DispatchQueue
    private let mainQueue: DispatchQueue
    private let readTimeout: TimeInterval

    var isReading: Bool { gate.isReading }

    init(
        isBlocked: @escaping () -> Bool,
        isAccessibilityTrusted: @escaping () -> Bool,
        isScreenCaptureGranted: @escaping () -> Bool,
        isAutoAppShotEnabled: @escaping () -> Bool = { false },
        shortcutDisplayProvider: @escaping () -> String = { Settings.triggerShortcutDisplay },
        promptAccessibility: @escaping () -> Void,
        readSelection: @escaping (TextTriggerSource, pid_t?, ReadCancellationToken) -> String?,
        captureAppShot: @escaping (pid_t?, ReadCancellationToken) -> AppShotResult? = { _, _ in nil },
        openPanel: @escaping (_ text: String, _ screenshot: AppShotResult?, _ notice: String?, _ shouldRestoreFocus: Bool) -> Void,
        startScreenshot: @escaping (_ notice: String?) -> Void,
        notify: @escaping (_ title: String, _ message: String) -> Void,
        readQueue: DispatchQueue = DispatchQueue.global(qos: .userInitiated),
        mainQueue: DispatchQueue = .main,
        readTimeout: TimeInterval = TextTriggerCoordinator.defaultReadTimeout
    ) {
        self.gate = SelectionReadGate(queue: mainQueue)
        self.isBlocked = isBlocked
        self.isAccessibilityTrusted = isAccessibilityTrusted
        self.isScreenCaptureGranted = isScreenCaptureGranted
        self.isAutoAppShotEnabled = isAutoAppShotEnabled
        self.shortcutDisplayProvider = shortcutDisplayProvider
        self.promptAccessibility = promptAccessibility
        self.readSelection = readSelection
        self.captureAppShot = captureAppShot
        self.openPanel = openPanel
        self.startScreenshot = startScreenshot
        self.notify = notify
        self.readQueue = readQueue
        self.mainQueue = mainQueue
        self.readTimeout = readTimeout
    }

    func trigger(source: TextTriggerSource, isFrontmostSelf: Bool, sourcePID: pid_t? = nil) {
        guard !isBlocked(), !gate.isReading else {
            NSLog("A2Orca trigger skipped (blocked=%@ reading=%@)", isBlocked() ? "yes" : "no", gate.isReading ? "yes" : "no")
            return
        }

        let trusted = isAccessibilityTrusted()
        let screenGranted = isScreenCaptureGranted()
        let autoShot = isAutoAppShotEnabled()
        let shortcutDisplay = shortcutDisplayProvider()
        if !trusted && source != .hotKey {
            promptAccessibility()
        }

        if let earlyAction = TextTriggerPolicy.decideBeforeReading(
            source: source,
            accessibilityTrusted: trusted,
            screenCaptureGranted: screenGranted,
            autoAppShot: autoShot,
            shortcutDisplay: shortcutDisplay
        ) {
            apply(earlyAction, shouldRestoreFocus: !isFrontmostSelf)
            return
        }

        // 手动从控制台点「试着派活」在本 App 前台触发时：别在自己身上模拟 ⌘C，直接开手输面板。
        if source == .manual && isFrontmostSelf {
            openPanel("", nil, "直接手输要发的内容就行，也可以在其他 App 里用\(shortcutDisplay)派活。", false)
            return
        }

        // 快捷键触发时若前台是本 App 自己：不截自己也不对自己发 ⌘C，有录屏进框选截图，无录屏/无选字只发提示。
        if (source == .doubleTapOption || source == .hotKey) && isFrontmostSelf {
            let action = TextTriggerPolicy.decideAfterCapture(
                source: source,
                text: nil,
                appShot: nil,
                autoAppShot: false,
                screenCaptureGranted: screenGranted,
                accessibilityTrusted: trusted,
                shortcutDisplay: shortcutDisplay
            )
            apply(action, shouldRestoreFocus: false)
            return
        }

        guard let ticket = gate.begin(timeout: readTimeout, onTimeout: { [weak self] in
            guard let self else { return }
            NSLog("A2Orca capture/selection timed out after %.2fs; cancellation signaled & reading gate reset", self.readTimeout)
            switch source {
            case .doubleTapOption, .hotKey:
                self.notify("A2Orca 抓取上下文超时", "目标应用响应过慢，请重试或稍后再按\(shortcutDisplay)。")
            case .manual:
                self.openPanel("", nil, "读取选中文字超时，可以直接手输内容发送。", !isFrontmostSelf)
            }
        }) else {
            return
        }

        let shouldReadSelection = trusted
        let shouldCaptureShot = (source == .doubleTapOption || source == .hotKey) && autoShot && screenGranted
        let box = ParallelCaptureBox()
        let group = DispatchGroup()

        if shouldReadSelection {
            group.enter()
            readQueue.async { [weak self] in
                defer { group.leave() }
                guard let self else { return }
                let text = self.readSelection(source, sourcePID, ticket.cancellation)
                box.setText(text)
            }
        }

        if shouldCaptureShot {
            group.enter()
            readQueue.async { [weak self] in
                defer { group.leave() }
                guard let self else { return }
                let shot = self.captureAppShot(sourcePID, ticket.cancellation)
                box.setShot(shot)
            }
        }

        group.notify(queue: mainQueue) { [weak self] in
            guard let self else { return }
            let result = box.snapshot()
            guard self.gate.finish(token: ticket.id) else {
                NSLog("A2Orca capture/selection completed after timeout; discarding stale result")
                Screenshot.remove(result.shot?.url)
                return
            }
            let action = TextTriggerPolicy.decideAfterCapture(
                source: source,
                text: result.text,
                appShot: result.shot,
                autoAppShot: autoShot,
                screenCaptureGranted: self.isScreenCaptureGranted(),
                accessibilityTrusted: trusted,
                shortcutDisplay: self.shortcutDisplayProvider()
            )
            self.apply(action, shouldRestoreFocus: !isFrontmostSelf)
        }
    }

    private func apply(_ action: TextTriggerAction, shouldRestoreFocus: Bool) {
        switch action {
        case .openPanel(let text, let screenshot, let notice):
            openPanel(text, screenshot, notice, shouldRestoreFocus)
        case .startScreenshot(let notice):
            NSLog("A2Orca switching to screenshot overlay (notice=%@)", notice ?? "none")
            startScreenshot(notice)
        case .notifyOnly(let title, let message):
            NSLog("A2Orca notify-only (no panel): %@ — %@", title, message)
            notify(title, message)
        case .ignore(let reason):
            NSLog("A2Orca trigger ignored: %@", reason)
        }
    }
}

/// 轻量非阻塞系统通知：不弹窗口、不抢焦点、不阻塞主线程。
/// 走 `/usr/bin/osascript -e 'display notification ...'`（与 bridge/lib/notify.js 一致），
/// 在 `.prohibited` 离屏测试进程里自动静默跳过。
enum SystemNotifier {
    private static let queue = DispatchQueue(label: "com.onorca.entry.notifier", qos: .utility)

    /// 先折叠空白并截断，再转义反斜杠与双引号（防止先转义后截断留下尾部悬挂 `\`）。
    static func appleScript(title: String, message: String) -> String {
        let safeTitle = sanitize(title, maxLength: 60, fallback: "A2Orca")
        let safeMessage = sanitize(message, maxLength: 160, fallback: "")
        return "display notification \"\(safeMessage)\" with title \"\(safeTitle)\""
    }

    private static func sanitize(_ raw: String, maxLength: Int, fallback: String) -> String {
        let collapsed = raw
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        let clipped = String(collapsed.prefix(maxLength))
        let base = clipped.isEmpty ? fallback : clipped
        return base
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "'")
    }

    static func post(title: String, message: String) {
        // 安全护栏：离屏测试进程（.prohibited）在任意线程都绝不向桌面发真实通知。
        if AppProcessGuard.isProhibited { return }
        let script = appleScript(title: title, message: message)
        queue.async {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            process.arguments = ["-e", script]
            process.standardOutput = Pipe()
            process.standardError = Pipe()
            do {
                try process.run()
            } catch {
                NSLog("A2Orca SystemNotifier failed to launch osascript: %@", error.localizedDescription)
                return
            }
            let deadline = Date().addingTimeInterval(5)
            while process.isRunning && Date() < deadline {
                usleep(50_000)
            }
            if process.isRunning {
                process.terminate()
            }
        }
    }
}
