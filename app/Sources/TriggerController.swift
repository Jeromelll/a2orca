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

/// 一次唤起后台上下文补齐会话：跟踪选字 / 截图 / AX / OCR 任务。
/// 面板发送时如果后台还在跑，`wait(timeout:)` 最多等待预算；任务全部结束或超时后恰好回调一次。
final class TriggerContextSession {
    /// 发送时等待后台上下文补齐的默认上限（≤1.0s，避免按 Enter 后卡太久）。
    static let defaultSendWait: TimeInterval = 0.9

    private let lock = NSLock()
    private let mainQueue: DispatchQueue
    private var pending = 0
    private var waiters: [(Bool) -> Void] = []
    private var timeoutItem: DispatchWorkItem?
    private var waiterGeneration: UInt64 = 0
    private var cancelled = false

    init(mainQueue: DispatchQueue = .main) {
        self.mainQueue = mainQueue
    }

    var hasPendingJobs: Bool {
        lock.lock()
        defer { lock.unlock() }
        return !cancelled && pending > 0
    }

    func beginJob() {
        lock.lock()
        pending += 1
        lock.unlock()
    }

    func endJob() {
        lock.lock()
        if pending > 0 { pending -= 1 }
        let idle = pending == 0
        lock.unlock()
        if idle { fire(timedOut: false) }
    }

    /// 等待所有后台任务结束；`timedOut == true` 表示等到预算上限仍有任务未完成（按已就绪部分降级发送）。
    func wait(timeout: TimeInterval, completion: @escaping (Bool) -> Void) {
        lock.lock()
        if cancelled || pending <= 0 {
            lock.unlock()
            mainQueue.async { completion(false) }
            return
        }
        waiters.append(completion)
        waiterGeneration &+= 1
        let generation = waiterGeneration
        let item = DispatchWorkItem { [weak self] in self?.timeoutFired(generation: generation) }
        timeoutItem?.cancel()
        timeoutItem = item
        lock.unlock()

        let clamped = max(0, timeout)
        if clamped <= 0 {
            fire(timedOut: true)
        } else {
            mainQueue.asyncAfter(deadline: .now() + clamped, execute: item)
        }
    }

    func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
        fire(timedOut: true)
    }

    private func timeoutFired(generation: UInt64) {
        lock.lock()
        let stillCurrent = generation == waiterGeneration && !waiters.isEmpty
        lock.unlock()
        if stillCurrent { fire(timedOut: true) }
    }

    private func fire(timedOut: Bool) {
        lock.lock()
        let pendingWaiters = waiters
        waiters.removeAll()
        waiterGeneration &+= 1
        timeoutItem?.cancel()
        timeoutItem = nil
        lock.unlock()
        guard !pendingWaiters.isEmpty else { return }
        for waiter in pendingWaiters {
            mainQueue.async { waiter(timedOut) }
        }
    }
}

/// 渐进式截图采集回调：截图就绪 / 窗口文字（AX 或最终 OCR 合并）更新 / 全部结束。
typealias AppShotStreamHandler = (
    _ pid: pid_t?,
    _ cancellation: ReadCancellationToken,
    _ screenFallbackCancellation: ReadCancellationToken,
    _ onScreenshotReady: @escaping (AppShotResult) -> Void,
    _ onWindowTextUpdate: @escaping (AppShotResult) -> Void,
    _ onFinished: @escaping () -> Void
) -> Void

/// 单次唤起的运行态（只在 `mainQueue` 上读写）。
private final class TriggerRunState {
    let generation: UInt64
    let ticketId: UInt64
    let cancellation: ReadCancellationToken
    /// 面板提前上屏（选字先到）后立即取消整屏回退，仅保留窗口 `-l` 截图。
    let screenFallbackCancellation = ReadCancellationToken()
    let session: TriggerContextSession
    let source: TextTriggerSource
    let shouldRestoreFocus: Bool
    let accessibilityTrusted: Bool
    let screenCaptureGranted: Bool
    let autoAppShot: Bool
    let shortcutDisplay: String
    var selectionDone = false
    var selectionText: String?
    var shotDone = false
    var currentShot: AppShotResult?
    var lastDeliveredShot: AppShotResult?
    var panelOpened = false
    var decided = false
    var timedOut = false
    var deliveredScreenshotURL: URL?
    var cancelled = false

    init(
        generation: UInt64,
        ticketId: UInt64,
        cancellation: ReadCancellationToken,
        session: TriggerContextSession,
        source: TextTriggerSource,
        shouldRestoreFocus: Bool,
        accessibilityTrusted: Bool,
        screenCaptureGranted: Bool,
        autoAppShot: Bool,
        shortcutDisplay: String
    ) {
        self.generation = generation
        self.ticketId = ticketId
        self.cancellation = cancellation
        self.session = session
        self.source = source
        self.shouldRestoreFocus = shouldRestoreFocus
        self.accessibilityTrusted = accessibilityTrusted
        self.screenCaptureGranted = screenCaptureGranted
        self.autoAppShot = autoAppShot
        self.shortcutDisplay = shortcutDisplay
    }
}

/// 编排「唤起快捷键（默认双击 ⌥，默认并行 AppShot + 选字强调）」与手动派活流程（依赖全部可注入，供离屏测试无副作用验证）。
/// 3.5.2 起采用流式上下文：截图或有效选字任一先就绪就立即开面板，AX / OCR / ⌘C 选字回退在面板显示后继续补齐。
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
    private let captureAppShotProgress: AppShotStreamHandler?
    private let openPanel: (_ text: String, _ screenshot: AppShotResult?, _ notice: String?, _ shouldRestoreFocus: Bool) -> Void
    private let onContextUpdate: ((_ text: String?, _ screenshot: AppShotResult?, _ notice: String?) -> Void)?
    private let startScreenshot: (_ notice: String?) -> Void
    private let notify: (_ title: String, _ message: String) -> Void
    private let readQueue: DispatchQueue
    private let mainQueue: DispatchQueue
    private let readTimeout: TimeInterval

    private var activeGeneration: UInt64 = 0
    private var activeState: TriggerRunState?
    private var activeSession: TriggerContextSession?
    private var activeCancellation: ReadCancellationToken?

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
        captureAppShotProgress: AppShotStreamHandler? = nil,
        openPanel: @escaping (_ text: String, _ screenshot: AppShotResult?, _ notice: String?, _ shouldRestoreFocus: Bool) -> Void,
        onContextUpdate: ((_ text: String?, _ screenshot: AppShotResult?, _ notice: String?) -> Void)? = nil,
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
        self.captureAppShotProgress = captureAppShotProgress
        self.openPanel = openPanel
        self.onContextUpdate = onContextUpdate
        self.startScreenshot = startScreenshot
        self.notify = notify
        self.readQueue = readQueue
        self.mainQueue = mainQueue
        self.readTimeout = readTimeout
    }

    /// 取消当前唤起的后台上下文（关闭/发送/框选/新一轮唤起）：取消令牌并使迟到回调失效。
    func cancelActiveContext() {
        guard Thread.isMainThread else {
            mainQueue.async { [weak self] in self?.cancelActiveContext() }
            return
        }
        _ = beginNewContextGeneration()
    }

    /// 面板发送前查询：本轮后台是否仍有未完成的选字 / AX / OCR 任务（用于决定是否显示「正在补齐窗口上下文…」）。
    var hasPendingContextForSend: Bool {
        guard Thread.isMainThread else { return false }
        guard let session = activeSession,
              let state = activeState,
              state.panelOpened,
              !state.cancelled
        else { return false }
        return session.hasPendingJobs
    }

    /// 面板发送前调用：若本轮后台上下文仍在补齐，最多等待 `timeout`；完成或到点后回调（恰好一次）。
    func waitForPendingContext(
        timeout: TimeInterval = TriggerContextSession.defaultSendWait,
        completion: @escaping (Bool) -> Void
    ) {
        let work: () -> Void = { [weak self] in
            guard let self else { completion(false); return }
            guard let session = self.activeSession,
                  let state = self.activeState,
                  state.panelOpened,
                  !state.cancelled
            else {
                self.mainQueue.async { completion(false) }
                return
            }
            session.wait(timeout: timeout, completion: completion)
        }
        if Thread.isMainThread {
            work()
        } else {
            mainQueue.async(execute: work)
        }
    }

    @discardableResult
    private func beginNewContextGeneration() -> UInt64 {
        activeGeneration &+= 1
        activeCancellation?.cancel()
        activeCancellation = nil
        activeSession?.cancel()
        activeSession = nil
        if let old = activeState {
            old.cancelled = true
            old.session.cancel()
        }
        activeState = nil
        return activeGeneration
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

        let generation = beginNewContextGeneration()
        var stateRef: TriggerRunState?
        guard let ticket = gate.begin(timeout: readTimeout, onTimeout: { [weak self] in
            guard let self, let state = stateRef else { return }
            self.handleTimeout(state)
        }) else {
            return
        }

        let session = TriggerContextSession(mainQueue: mainQueue)
        let state = TriggerRunState(
            generation: generation,
            ticketId: ticket.id,
            cancellation: ticket.cancellation,
            session: session,
            source: source,
            shouldRestoreFocus: !isFrontmostSelf,
            accessibilityTrusted: trusted,
            screenCaptureGranted: screenGranted,
            autoAppShot: autoShot,
            shortcutDisplay: shortcutDisplay
        )
        stateRef = state
        activeState = state
        activeSession = session
        activeCancellation = ticket.cancellation

        let shouldReadSelection = trusted
        let shouldCaptureShot = (source == .doubleTapOption || source == .hotKey) && autoShot && screenGranted
        // 未调度的那一路视为已完成，避免「只剩单路」时永远等不到终态。
        state.selectionDone = !shouldReadSelection
        state.shotDone = !shouldCaptureShot

        if shouldReadSelection {
            session.beginJob()
            readQueue.async { [weak self] in
                let text = self?.readSelection(source, sourcePID, ticket.cancellation)
                guard let self else {
                    session.endJob()
                    return
                }
                self.mainQueue.async {
                    self.handleSelectionFinished(state: state, text: text)
                    session.endJob()
                }
            }
        }

        if shouldCaptureShot {
            session.beginJob()
            if let progressive = captureAppShotProgress {
                let cancellation = ticket.cancellation
                let fallbackCancellation = state.screenFallbackCancellation
                readQueue.async { [weak self] in
                    let lock = NSLock()
                    var finishSent = false
                    let finishOnce: () -> Void = { [weak self] in
                        lock.lock()
                        let first = !finishSent
                        finishSent = true
                        lock.unlock()
                        guard first else { return }
                        guard let self else {
                            session.endJob()
                            return
                        }
                        self.mainQueue.async {
                            self.handleShotFinished(state: state)
                            session.endJob()
                        }
                    }
                    progressive(
                        sourcePID,
                        cancellation,
                        fallbackCancellation,
                        { seed in
                            self?.mainQueue.async { self?.handleShotScreenshot(state: state, shot: seed) }
                        },
                        { update in
                            self?.mainQueue.async { self?.handleShotEnriched(state: state, shot: update) }
                        },
                        finishOnce
                    )
                }
            } else {
                let legacyCapture = captureAppShot
                let cancellation = ticket.cancellation
                readQueue.async { [weak self] in
                    let shot = legacyCapture(sourcePID, cancellation)
                    guard let self else {
                        session.endJob()
                        return
                    }
                    self.mainQueue.async {
                        if let shot {
                            self.handleShotScreenshot(state: state, shot: shot)
                            self.handleShotEnriched(state: state, shot: shot)
                        }
                        self.handleShotFinished(state: state)
                        session.endJob()
                    }
                }
            }
        }

        if !shouldReadSelection && !shouldCaptureShot {
            mainQueue.async { [weak self] in
                self?.evaluateOpenOrFinish(state)
            }
        }
    }

    private func isCurrent(_ state: TriggerRunState) -> Bool {
        activeGeneration == state.generation && activeState === state && !state.cancelled
    }

    private func handleSelectionFinished(state: TriggerRunState, text: String?) {
        guard isCurrent(state) else { return }
        state.selectionDone = true
        state.selectionText = text
        guard !state.timedOut else { return }
        if !state.panelOpened && !state.decided {
            evaluateOpenOrFinish(state)
        } else if state.panelOpened {
            if let text, SelectionReader.isValidSelection(text) {
                onContextUpdate?(text, nil, nil)
            }
        }
    }

    private func handleShotScreenshot(state: TriggerRunState, shot: AppShotResult) {
        guard isCurrent(state) else {
            Screenshot.remove(shot.url)
            return
        }
        if state.timedOut || (state.decided && !state.panelOpened) {
            Screenshot.remove(shot.url)
            return
        }
        if let existing = state.currentShot {
            guard existing.url == shot.url else {
                Screenshot.remove(shot.url)
                return
            }
            state.currentShot = shot
        } else {
            state.currentShot = shot
        }
        if !state.panelOpened && !state.decided {
            evaluateOpenOrFinish(state)
        } else if state.panelOpened {
            if state.lastDeliveredShot == shot { return }
            state.lastDeliveredShot = shot
            state.deliveredScreenshotURL = shot.url
            onContextUpdate?(nil, shot, nil)
        }
    }

    private func handleShotEnriched(state: TriggerRunState, shot: AppShotResult) {
        guard isCurrent(state), !state.timedOut else { return }
        if state.decided && !state.panelOpened { return }
        if let existing = state.currentShot, existing.url != shot.url { return }
        state.currentShot = shot
        if !state.panelOpened && !state.decided {
            evaluateOpenOrFinish(state)
        } else if state.panelOpened {
            if state.lastDeliveredShot == shot { return }
            state.lastDeliveredShot = shot
            state.deliveredScreenshotURL = shot.url
            onContextUpdate?(nil, shot, nil)
        }
    }

    private func handleShotFinished(state: TriggerRunState) {
        guard isCurrent(state) else { return }
        state.shotDone = true
        guard !state.timedOut else { return }
        if !state.panelOpened && !state.decided {
            evaluateOpenOrFinish(state)
        }
    }

    private func evaluateOpenOrFinish(_ state: TriggerRunState) {
        guard isCurrent(state), !state.timedOut, !state.panelOpened, !state.decided else { return }
        let validText = (state.selectionText != nil && SelectionReader.isValidSelection(state.selectionText!))
            ? state.selectionText!
            : ""
        let hasText = !validText.isEmpty
        let shot = state.currentShot

        if hasText || shot != nil {
            let action = TextTriggerPolicy.decideAfterCapture(
                source: state.source,
                text: hasText ? validText : nil,
                appShot: shot,
                autoAppShot: state.autoAppShot,
                screenCaptureGranted: state.screenCaptureGranted,
                accessibilityTrusted: state.accessibilityTrusted,
                shortcutDisplay: state.shortcutDisplay
            )
            guard case .openPanel = action else { return }
            state.panelOpened = true
            // 面板马上要上屏：禁止后台整屏回退截图，避免把 A2Orca 面板自己截进 AppShot。
            state.screenFallbackCancellation.cancel()
            state.lastDeliveredShot = shot
            if let shot { state.deliveredScreenshotURL = shot.url }
            _ = gate.finish(token: state.ticketId)
            apply(action, shouldRestoreFocus: state.shouldRestoreFocus)
            return
        }

        guard state.selectionDone && state.shotDone else { return }
        state.decided = true
        _ = gate.finish(token: state.ticketId)
        let action = TextTriggerPolicy.decideAfterCapture(
            source: state.source,
            text: nil,
            appShot: nil,
            autoAppShot: state.autoAppShot,
            screenCaptureGranted: state.screenCaptureGranted,
            accessibilityTrusted: state.accessibilityTrusted,
            shortcutDisplay: state.shortcutDisplay
        )
        apply(action, shouldRestoreFocus: state.shouldRestoreFocus)
    }

    private func handleTimeout(_ state: TriggerRunState) {
        guard isCurrent(state), !state.panelOpened, !state.decided else { return }
        state.timedOut = true
        state.decided = true
        state.cancellation.cancel()
        NSLog("A2Orca capture/selection timed out after %.2fs; cancellation signaled & reading gate reset", readTimeout)
        switch state.source {
        case .doubleTapOption, .hotKey:
            notify("A2Orca 抓取上下文超时", "目标应用响应过慢，请重试或稍后再按\(state.shortcutDisplay)。")
        case .manual:
            openPanel("", nil, "读取选中文字超时，可以直接手输内容发送。", state.shouldRestoreFocus)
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
