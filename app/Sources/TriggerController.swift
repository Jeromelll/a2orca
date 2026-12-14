import AppKit
import Foundation

/// 触发「派活」的来源。
/// - `doubleTapOption`：双击 ⌥ 一键通吃（有选字开文字面板，无选字自动进入框选截图，绝不弹空面板）；
/// - `manual`：主动手动入口（引导窗口「试着派活」/ 菜单点击），允许打开手输面板。
enum TextTriggerSource: Equatable {
    case doubleTapOption
    case manual
}

/// 触发判定结果（纯数据，便于离屏与 `--self-check` 直接单测）。
enum TextTriggerAction: Equatable {
    /// 打开文字派活面板（带选中文字或手动输入提示）。
    case openPanel(text: String, notice: String?)
    /// 进入框选截图（刚确认无选字或无辅助功能权限时切入；可选轻量提示文案）。
    case startScreenshot(notice: String?)
    /// 仅发轻量非阻塞系统通知，绝不弹空面板、绝不抢焦点。
    case notifyOnly(title: String, message: String)
    /// 静默忽略。
    case ignore(reason: String)
}

/// 纯策略：决定「双击 ⌥ 一键通吃」或手动入口在不同权限与选区结果下的唯一动作。
enum TextTriggerPolicy {
    static func isValidSelection(_ text: String?) -> Bool {
        SelectionReader.isValidSelection(text)
    }

    /// 读选区之前：检查辅助功能权限。返回 nil 表示权限就绪、继续读选区。
    static func decideBeforeReading(
        source: TextTriggerSource,
        accessibilityTrusted: Bool,
        screenCaptureGranted: Bool
    ) -> TextTriggerAction? {
        if accessibilityTrusted { return nil }
        switch source {
        case .doubleTapOption:
            if screenCaptureGranted {
                // 本 App 窗口内本地监听仍可触发；若已授录屏权限先切入框选截图，并提醒开启辅助功能后才可在外部 App 全局双击 ⌥ 与抓选字。
                return .startScreenshot(
                    notice: "未授辅助功能权限，已切入框选截图；外部 App 响应双击 ⌥ 与抓取选中文字需先开启「辅助功能」。"
                )
            }
            return .notifyOnly(
                title: "A2Orca 需要辅助功能权限",
                message: "外部 App 响应双击 ⌥ 与读取选中文字需开启「辅助功能」，框选截图需开启「屏幕录制」（系统设置 → 隐私与安全性）。"
            )
        case .manual:
            return .openPanel(
                text: "",
                notice: "还没有辅助功能权限：已弹出系统授权提示。授权后双击 ⌥ 即可自动抓选字；这里也可以直接手输。"
            )
        }
    }

    /// 读选区之后：有有效选中文字进文字面板，无选中文字时按来源分流（双击 ⌥ 切入框选截图或轻量通知）。
    static func decideAfterReading(
        source: TextTriggerSource,
        text: String?,
        screenCaptureGranted: Bool
    ) -> TextTriggerAction {
        if let text, isValidSelection(text) {
            return .openPanel(text: text, notice: nil)
        }
        switch source {
        case .doubleTapOption:
            if screenCaptureGranted {
                return .startScreenshot(notice: nil)
            }
            return .notifyOnly(
                title: "A2Orca 未检测到选中文字",
                message: "未检测到选中文字；如需双击 ⌥ 自动框选截图，请到「系统设置 → 隐私与安全性 → 屏幕录制」勾选 A2Orca 并退出重开。"
            )
        case .manual:
            return .openPanel(
                text: "",
                notice: "没读到选中文字（这个 App 可能不暴露选区）。直接手输要发的内容就行。"
            )
        }
    }
}

/// 单次选区读取的凭证：携带唯一代数 id 与线程安全取消令牌。
struct SelectionReadTicket {
    let id: UInt64
    let cancellation: ReadCancellationToken
}

/// 保护 `readingSelection` 标志位的状态闸：
/// - 防止重复触发导致并发读选区；
/// - 带超时看门狗，即使底层 AX/剪贴板卡死也会在超时后自动取消后台令牌、复位状态并丢弃过期回调。
final class SelectionReadGate {
    private(set) var isReading = false
    private var activeToken: UInt64 = 0
    private var activeCancellation: ReadCancellationToken?
    private var watchdog: DispatchWorkItem?
    private let queue: DispatchQueue

    init(queue: DispatchQueue = .main) {
        self.queue = queue
    }

    func begin(timeout: TimeInterval = 2.5, onTimeout: @escaping () -> Void) -> SelectionReadTicket? {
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

/// 编排「双击 ⌥ 一键通吃」与手动派活流程（依赖全部可注入，供离屏测试无副作用验证）。
final class TextTriggerCoordinator {
    private let gate: SelectionReadGate
    private let isBlocked: () -> Bool
    private let isAccessibilityTrusted: () -> Bool
    private let isScreenCaptureGranted: () -> Bool
    private let promptAccessibility: () -> Void
    private let readSelection: (TextTriggerSource, pid_t?, ReadCancellationToken) -> String?
    private let openPanel: (_ text: String, _ notice: String?, _ shouldRestoreFocus: Bool) -> Void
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
        promptAccessibility: @escaping () -> Void,
        readSelection: @escaping (TextTriggerSource, pid_t?, ReadCancellationToken) -> String?,
        openPanel: @escaping (_ text: String, _ notice: String?, _ shouldRestoreFocus: Bool) -> Void,
        startScreenshot: @escaping (_ notice: String?) -> Void,
        notify: @escaping (_ title: String, _ message: String) -> Void,
        readQueue: DispatchQueue = DispatchQueue.global(qos: .userInitiated),
        mainQueue: DispatchQueue = .main,
        readTimeout: TimeInterval = 2.5
    ) {
        self.gate = SelectionReadGate(queue: mainQueue)
        self.isBlocked = isBlocked
        self.isAccessibilityTrusted = isAccessibilityTrusted
        self.isScreenCaptureGranted = isScreenCaptureGranted
        self.promptAccessibility = promptAccessibility
        self.readSelection = readSelection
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
        if !trusted {
            promptAccessibility()
        }

        if let earlyAction = TextTriggerPolicy.decideBeforeReading(
            source: source,
            accessibilityTrusted: trusted,
            screenCaptureGranted: isScreenCaptureGranted()
        ) {
            apply(earlyAction, shouldRestoreFocus: !isFrontmostSelf)
            return
        }

        // 手动从引导窗口点「试着派活」时，前台就是本 App：别在自己身上模拟 ⌘C，直接开手输面板。
        if source == .manual && isFrontmostSelf {
            openPanel("", "直接手输要发的内容就行，也可以在其他 App 里双击 ⌥ 派活。", false)
            return
        }

        // 双击 ⌥ 时若前台是本 App 自己，不模拟 ⌘C 读自己，直接走无选区分流（进框选截图或轻量提示）。
        if source == .doubleTapOption && isFrontmostSelf {
            let action = TextTriggerPolicy.decideAfterReading(
                source: .doubleTapOption,
                text: nil,
                screenCaptureGranted: isScreenCaptureGranted()
            )
            apply(action, shouldRestoreFocus: false)
            return
        }

        guard let ticket = gate.begin(timeout: readTimeout, onTimeout: { [weak self] in
            guard let self else { return }
            NSLog("A2Orca selection read timed out after %.2fs; cancellation signaled & reading gate reset", self.readTimeout)
            switch source {
            case .doubleTapOption:
                self.notify("A2Orca 读取选区超时", "目标应用响应过慢，请重试或稍后再双击 ⌥。")
            case .manual:
                self.openPanel("", "读取选中文字超时，可以直接手输内容发送。", !isFrontmostSelf)
            }
        }) else {
            return
        }

        readQueue.async { [weak self] in
            guard let self else { return }
            let text = self.readSelection(source, sourcePID, ticket.cancellation)
            self.mainQueue.async { [weak self] in
                guard let self else { return }
                guard self.gate.finish(token: ticket.id) else {
                    NSLog("A2Orca selection read completed after timeout; discarding stale result")
                    return
                }
                let action = TextTriggerPolicy.decideAfterReading(
                    source: source,
                    text: text,
                    screenCaptureGranted: self.isScreenCaptureGranted()
                )
                self.apply(action, shouldRestoreFocus: !isFrontmostSelf)
            }
        }
    }

    private func apply(_ action: TextTriggerAction, shouldRestoreFocus: Bool) {
        switch action {
        case .openPanel(let text, let notice):
            openPanel(text, notice, shouldRestoreFocus)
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
        // 安全护栏：离屏测试进程（.prohibited）绝不向桌面发真实通知。
        if Thread.isMainThread && NSApp.activationPolicy() == .prohibited { return }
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
