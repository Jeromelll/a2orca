import AppKit
import CoreGraphics

/// 窗口列表快照（纯数据，便于 `WindowTargetSelector` 离屏全覆盖单测）。
struct WindowSnapshotInfo: Equatable {
    let windowID: CGWindowID
    let ownerPID: pid_t
    let layer: Int
    let alpha: Double
    let bounds: CGRect
    let title: String
    let ownerName: String
}

/// 筛选出的最顶层目标窗口。
struct WindowCaptureTarget: Equatable {
    let windowID: CGWindowID
    let title: String
    let ownerName: String
    let bounds: CGRect
}

/// 截图来源类型，用于在派活面板里准确标注。
enum AppShotKind: Equatable {
    /// 自动截取的前台 App 顶层窗口截图（`screencapture -x -o -l <windowID>`）。
    case window(title: String)
    /// 目标 App 无普通窗口（如 Finder 桌面）或 `-l` 失败时回退的当前屏幕截图。
    case screenFallback
    /// 用户手动框选的局部区域截图。
    case regionSelection

    func badgeText(sourceAppName: String) -> String {
        switch self {
        case .window(let title):
            let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return "窗口截图 · \(trimmed)" }
            let app = sourceAppName.trimmingCharacters(in: .whitespacesAndNewlines)
            return app.isEmpty ? "窗口截图" : "窗口截图 · \(app)"
        case .screenFallback:
            let app = sourceAppName.trimmingCharacters(in: .whitespacesAndNewlines)
            return app.isEmpty ? "窗口截图 · 当前屏幕" : "窗口截图 · \(app)（全屏回退）"
        case .regionSelection:
            return "框选截图"
        }
    }
}

/// App 名称与 bundle id（NSRunningApplication 失败时允许退回 CGWindow 的 ownerName）。
struct AppShotAppIdentity: Equatable {
    let appName: String
    let bundleId: String

    static func resolve(appName: String?, bundleId: String?, fallbackOwnerName: String = "") -> AppShotAppIdentity {
        let name = (appName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let owner = fallbackOwnerName.trimmingCharacters(in: .whitespacesAndNewlines)
        let bundle = (bundleId ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return AppShotAppIdentity(appName: name.isEmpty ? owner : name, bundleId: bundle)
    }
}

/// 随 AppShot 一起送进 bridge 的窗口上下文（临时 JSON sidecar / 面板上下文）。
struct AppShotContext: Equatable {
    var appName: String
    var bundleId: String
    var windowTitle: String
    var axStatus: AppShotAXStatus
    var axText: String
    /// 窗口文字来源：ax / ax+ocr / ocr / ax+vision / ax+ocr+vision / ocr+vision / vision。
    var windowTextSource: String

    init(
        appName: String = "",
        bundleId: String = "",
        windowTitle: String = "",
        axStatus: AppShotAXStatus = .unavailable,
        axText: String = "",
        windowTextSource: String = "ax"
    ) {
        self.appName = appName
        self.bundleId = bundleId
        self.windowTitle = windowTitle
        self.axStatus = axStatus
        self.axText = axText
        self.windowTextSource = windowTextSource
    }

    var jsonObject: [String: Any] {
        [
            "appName": appName,
            "bundleId": bundleId,
            "windowTitle": windowTitle,
            "axStatus": axStatus.rawValue,
            "axText": axText,
            "windowTextSource": windowTextSource,
        ]
    }

    func jsonData() -> Data? {
        try? JSONSerialization.data(withJSONObject: jsonObject, options: [.sortedKeys])
    }

    static func decode(from data: Data) -> AppShotContext? {
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        func text(_ key: String) -> String { (object[key] as? String) ?? "" }
        let statusRaw = text("axStatus")
        let status = AppShotAXStatus(rawValue: statusRaw) ?? .unavailable
        let source = text("windowTextSource")
        return AppShotContext(
            appName: text("appName"),
            bundleId: text("bundleId"),
            windowTitle: text("windowTitle"),
            axStatus: status,
            axText: text("axText"),
            windowTextSource: source.isEmpty ? "ax" : source
        )
    }

    /// 写到 App 临时目录（与 AppShot 截图同目录）：权限固定 0600，启动 sweepStale 无条件清理。
    func writeTemporarySidecar(directory: URL = Screenshot.temporaryDirectory(), now: Date = Date()) -> URL? {
        guard let data = jsonData() else { return nil }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let stamp = Int(now.timeIntervalSince1970 * 1000)
        let name = "appshot-context-\(stamp)-\(UUID().uuidString.prefix(8)).json"
        let url = directory.appendingPathComponent(name)
        do {
            try data.write(to: url, options: .atomic)
            // 原子写后显式收紧到 0600；设置失败则删掉文件，绝不留下可读的 AX 文本。
            try FileManager.default.setAttributes(
                [.posixPermissions: NSNumber(value: 0o600)],
                ofItemAtPath: url.path
            )
            return url
        } catch {
            try? FileManager.default.removeItem(at: url)
            return nil
        }
    }
}

/// 一次 AppShot 截图产物。
struct AppShotResult: Equatable {
    let url: URL
    let kind: AppShotKind
    let windowTitle: String
    var appName: String = ""
    var bundleId: String = ""
    var axStatus: AppShotAXStatus = .unavailable
    var axText: String = ""
    var windowTextSource: String = "ax"
    /// 截图阶段产物：截图已落盘可立即上屏，但 AX / OCR 还在后台补齐。
    /// true 时面板把它当作「纯截图」显示（不提前展示降级标签，也不写进 sidecar 的窗口文字）。
    var windowTextPending: Bool = false

    var appshotContext: AppShotContext {
        AppShotContext(
            appName: appName,
            bundleId: bundleId,
            windowTitle: windowTitle,
            axStatus: axStatus,
            axText: axText,
            windowTextSource: windowTextSource
        )
    }
}

private final class WindowOCRBox {
    private let lock = NSLock()
    private var value: WindowOCRResult?

    func set(_ result: WindowOCRResult) {
        lock.lock()
        value = result
        lock.unlock()
    }

    func get() -> WindowOCRResult? {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

/// 后台 AX 抓取的线程安全结果盒。
private final class AXResultBox {
    private let lock = NSLock()
    private var value: AXCaptureResult?

    func set(_ result: AXCaptureResult) {
        lock.lock()
        value = result
        lock.unlock()
    }

    func get() -> AXCaptureResult? {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

/// 纯函数窗口筛选器：按 z-order（CGWindowListCopyWindowInfo 返回顺序）选出目标 PID 的最顶层正常可见窗口。
enum WindowTargetSelector {
    static let defaultMinSize = CGSize(width: 80, height: 80)

    static func pickFrontmostWindow(
        forPID pid: pid_t,
        from windows: [WindowSnapshotInfo],
        minSize: CGSize = defaultMinSize
    ) -> WindowCaptureTarget? {
        for window in windows {
            guard window.ownerPID == pid else { continue }
            guard window.layer == 0 else { continue }
            guard window.alpha > 0 else { continue }
            guard window.bounds.width >= minSize.width, window.bounds.height >= minSize.height else { continue }
            return WindowCaptureTarget(
                windowID: window.windowID,
                title: window.title.trimmingCharacters(in: .whitespacesAndNewlines),
                ownerName: window.ownerName.trimmingCharacters(in: .whitespacesAndNewlines),
                bounds: window.bounds
            )
        }
        return nil
    }

    /// 枚举当前屏幕上（不含桌面元素）按 z-order 排列的窗口快照。
    static func listOnScreenWindows() -> [WindowSnapshotInfo] {
        guard let rawList = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return []
        }
        var results: [WindowSnapshotInfo] = []
        results.reserveCapacity(rawList.count)
        for item in rawList {
            guard let idNum = item[kCGWindowNumber as String] as? NSNumber,
                  let pidNum = item[kCGWindowOwnerPID as String] as? NSNumber
            else { continue }
            let layer = (item[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0
            let alpha = (item[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 0
            var bounds = CGRect.zero
            if let boundsDict = item[kCGWindowBounds as String] as? NSDictionary {
                _ = CGRectMakeWithDictionaryRepresentation(boundsDict, &bounds)
            }
            let title = (item[kCGWindowName as String] as? String) ?? ""
            let ownerName = (item[kCGWindowOwnerName as String] as? String) ?? ""
            results.append(WindowSnapshotInfo(
                windowID: CGWindowID(idNum.uint32Value),
                ownerPID: pid_t(pidNum.int32Value),
                layer: layer,
                alpha: alpha,
                bounds: bounds,
                title: title,
                ownerName: ownerName
            ))
        }
        return results
    }
}

/// 后台静默抓取前台 App 窗口截图（AppShot），失败时在剩余总预算内自动回退到鼠标所在屏幕。
/// **不要在主线程调用**：窗口与回退共享统一总预算（默认 3.0s），遵守 `ReadCancellationToken`，
/// 离屏测试（`.prohibited`）在任意线程均安全跳过，绝不调用真实 `screencapture`。
enum AppShotCapturer {
    static let defaultTotalTimeout: TimeInterval = 3.0
    static let defaultMaxWindowTimeout: TimeInterval = 2.0
    static let defaultMinFallbackTimeout: TimeInterval = 0.25

    /// 纯预算调度器：窗口 `-l` 最多占 `min(maxWindowTimeout, remaining)`；
    /// 失败时仅在剩余预算 `> minFallbackTimeout` 时执行回退并只使用剩余预算，保证总耗时不超过 `totalTimeout`。
    static func captureWithSharedBudget(
        totalTimeout: TimeInterval = defaultTotalTimeout,
        maxWindowTimeout: TimeInterval = defaultMaxWindowTimeout,
        minFallbackTimeout: TimeInterval = defaultMinFallbackTimeout,
        cancellation: ReadCancellationToken = ReadCancellationToken(),
        now: () -> Date = Date.init,
        captureWindow: (_ budget: TimeInterval) -> AppShotResult?,
        captureFallback: (_ budget: TimeInterval) -> AppShotResult?
    ) -> AppShotResult? {
        guard !cancellation.isCancelled, totalTimeout > 0 else { return nil }
        let deadline = now().addingTimeInterval(totalTimeout)

        let windowRemaining = deadline.timeIntervalSince(now())
        if windowRemaining > 0 {
            let windowBudget = min(maxWindowTimeout, windowRemaining)
            if let hit = captureWindow(windowBudget) {
                return hit
            }
        }

        guard !cancellation.isCancelled else { return nil }
        let fallbackRemaining = deadline.timeIntervalSince(now())
        guard fallbackRemaining > minFallbackTimeout else { return nil }
        return captureFallback(fallbackRemaining)
    }

    static func runningAppIdentity(forPID pid: pid_t?, fallbackOwnerName: String = "") -> AppShotAppIdentity {
        var name: String?
        var bundle: String?
        if let pid, let app = NSRunningApplication(processIdentifier: pid) {
            name = app.localizedName
            bundle = app.bundleIdentifier
        }
        return AppShotAppIdentity.resolve(appName: name, bundleId: bundle, fallbackOwnerName: fallbackOwnerName)
    }

    /// 纯结果拼装：窗口截图 + App 元信息 + AX 抓取结果（便于离屏断言字段透传）。
    static func makeWindowResult(
        url: URL,
        target: WindowCaptureTarget,
        identity: AppShotAppIdentity,
        ax: AXCaptureResult,
        windowTextSource: String = "ax"
    ) -> AppShotResult {
        let trimmed = ax.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let status: AppShotAXStatus = (ax.status == .ok && trimmed.isEmpty) ? .empty : ax.status
        // 即使 AX 未授权/超时，只要 OCR 兜底带回文字也保留（正文按 windowTextSource 标注来源）。
        let axText = trimmed.isEmpty ? "" : ax.text
        return AppShotResult(
            url: url,
            kind: .window(title: target.title),
            windowTitle: target.title,
            appName: identity.appName,
            bundleId: identity.bundleId,
            axStatus: status,
            axText: axText,
            windowTextSource: trimmed.isEmpty ? "ax" : windowTextSource
        )
    }

    /// 纯合并步骤：AX 文本 + 本机 Vision OCR，供真实采集与离屏单测共用。
    static func resolveWindowText(ax: AXCaptureResult, ocr: WindowOCRResult) -> (result: AXCaptureResult, source: String) {
        let axText = ax.status == .ok ? ax.text : ""
        let merged = WindowTextMerger.merge(axText: axText, ocrText: ocr.text)
        guard !merged.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return (ax, "ax")
        }
        let status: AppShotAXStatus = ax.status == .ok ? .ok : ax.status
        return (AXCaptureResult(status: status, text: merged.text), merged.source)
    }

    /// 屏幕回退时仍带 frontmost app 的 bundleId/appName，窗口标题为空，AX 标 ax_no_window。
    static func makeFallbackResult(url: URL, identity: AppShotAppIdentity) -> AppShotResult {
        AppShotResult(
            url: url,
            kind: .screenFallback,
            windowTitle: "",
            appName: identity.appName,
            bundleId: identity.bundleId,
            axStatus: .noWindow,
            axText: ""
        )
    }

    static func capture(
        frontmostPID: pid_t?,
        mouseLocation: CGPoint,
        cancellation: ReadCancellationToken = ReadCancellationToken(),
        totalTimeout: TimeInterval = defaultTotalTimeout
    ) -> AppShotResult? {
        guard !cancellation.isCancelled else { return nil }
        guard !AppProcessGuard.isProhibited else { return nil }
        guard Permissions.screenCaptureGranted else { return nil }
        let overallDeadline = Date().addingTimeInterval(totalTimeout)

        return captureWithSharedBudget(
            totalTimeout: totalTimeout,
            maxWindowTimeout: defaultMaxWindowTimeout,
            minFallbackTimeout: defaultMinFallbackTimeout,
            cancellation: cancellation,
            captureWindow: { windowBudget in
                guard let pid = frontmostPID,
                      let target = WindowTargetSelector.pickFrontmostWindow(
                          forPID: pid,
                          from: WindowTargetSelector.listOnScreenWindows()
                      )
                else { return nil }
                let identity = runningAppIdentity(forPID: pid, fallbackOwnerName: target.ownerName)
                let axTarget = AXCaptureTarget(
                    pid: pid,
                    windowTitle: target.title,
                    windowBounds: target.bounds,
                    appName: identity.appName,
                    bundleId: identity.bundleId
                )
                // AX 与窗口截图并行，不额外拉长总预算：AX 最多 0.8s，且不阻塞主线程。
                let axBudget = min(AXWindowTextCollector.defaultBudget, max(0, windowBudget))
                let started = Date()
                let axBox = AXResultBox()
                let axSemaphore = DispatchSemaphore(value: 0)
                DispatchQueue.global(qos: .utility).async {
                    let result = AXWindowTextCollector.collect(
                        target: axTarget,
                        cancellation: cancellation,
                        budget: axBudget
                    )
                    axBox.set(result)
                    axSemaphore.signal()
                }

                guard let url = Screenshot.captureWindow(
                    windowID: target.windowID,
                    timeout: windowBudget,
                    cancellation: cancellation
                ) else { return nil }

                // 本机 Vision OCR 兜底：截图一落盘就与 AX 并行，遵守总预算，超时/失败静默降级。
                let ocrBudget = min(WindowOCR.defaultTimeout, max(0, overallDeadline.timeIntervalSinceNow - 0.12))
                let ocrBox = WindowOCRBox()
                let ocrSemaphore = DispatchSemaphore(value: 0)
                if !cancellation.isCancelled, ocrBudget > 0.12 {
                    DispatchQueue.global(qos: .utility).async {
                        let result = WindowOCR.recognize(
                            imageURL: url,
                            timeout: ocrBudget,
                            cancellation: cancellation
                        )
                        ocrBox.set(result)
                        ocrSemaphore.signal()
                    }
                } else {
                    ocrBox.set(WindowOCRResult.empty(error: "no_budget", timedOut: true))
                    ocrSemaphore.signal()
                }

                let wait = started.addingTimeInterval(axBudget).timeIntervalSinceNow
                if wait > 0 {
                    _ = axSemaphore.wait(timeout: .now() + wait)
                }
                let ax = axBox.get() ?? AXCaptureResult(status: .timeout, text: "")

                let ocrWait = overallDeadline.addingTimeInterval(-0.08).timeIntervalSinceNow
                if ocrWait > 0 {
                    _ = ocrSemaphore.wait(timeout: .now() + ocrWait)
                }
                let ocr = ocrBox.get() ?? WindowOCRResult.empty(error: "ocr_timeout", timedOut: true)
                let resolved = resolveWindowText(ax: ax, ocr: ocr)
                return makeWindowResult(
                    url: url,
                    target: target,
                    identity: identity,
                    ax: resolved.result,
                    windowTextSource: resolved.source
                )
            },
            captureFallback: { fallbackBudget in
                let screenFrame = ScreenGeometry.screenContaining(point: mouseLocation, in: NSScreen.screens)?.frame
                    ?? NSScreen.main?.frame
                guard let screenFrame,
                      let url = Screenshot.capture(
                          appKitRect: screenFrame,
                          timeout: fallbackBudget,
                          cancellation: cancellation
                      )
                else { return nil }
                let identity = runningAppIdentity(forPID: frontmostPID)
                return makeFallbackResult(url: url, identity: identity)
            }
        )
    }
    /// 是否允许整屏回退截图：总任务已取消或面板已提前上屏（选字先到）时必须跳过，
    /// 否则全屏 `screencapture -R` 会把已经浮在屏幕上的 A2Orca 面板截进去。
    static func shouldRunScreenFallback(
        cancellation: ReadCancellationToken,
        screenFallbackCancellation: ReadCancellationToken
    ) -> Bool {
        !cancellation.isCancelled && !screenFallbackCancellation.isCancelled
    }

    /// 渐进式采集：截图一落盘就回调 onScreenshotReady（可立即开面板），
    /// 随后后台补齐 AX / Vision OCR，并把 AX 中间结果与最终合并结果通过 onWindowTextUpdate 回填；
    /// 无论成功、回退、取消还是失败，onFinished 恰好回调一次。回调可能来自任意线程。
    static func captureProgressive(
        frontmostPID: pid_t?,
        mouseLocation: CGPoint,
        cancellation: ReadCancellationToken = ReadCancellationToken(),
        screenFallbackCancellation: ReadCancellationToken = ReadCancellationToken(),
        totalTimeout: TimeInterval = defaultTotalTimeout,
        onScreenshotReady: @escaping (AppShotResult) -> Void,
        onWindowTextUpdate: @escaping (AppShotResult) -> Void,
        onFinished: @escaping () -> Void
    ) {
        DispatchQueue.global(qos: .userInitiated).async {
            var finishedSent = false
            func finishOnce() {
                guard !finishedSent else { return }
                finishedSent = true
                onFinished()
            }
            defer { finishOnce() }

            guard !cancellation.isCancelled else { return }
            guard !AppProcessGuard.isProhibited else { return }
            guard Permissions.screenCaptureGranted else { return }
            let overallDeadline = Date().addingTimeInterval(totalTimeout)

            if let pid = frontmostPID,
               let target = WindowTargetSelector.pickFrontmostWindow(
                   forPID: pid,
                   from: WindowTargetSelector.listOnScreenWindows()
               ) {
                let identity = runningAppIdentity(forPID: pid, fallbackOwnerName: target.ownerName)
                let axTarget = AXCaptureTarget(
                    pid: pid,
                    windowTitle: target.title,
                    windowBounds: target.bounds,
                    appName: identity.appName,
                    bundleId: identity.bundleId
                )
                let windowBudget = min(defaultMaxWindowTimeout, max(0, overallDeadline.timeIntervalSinceNow))
                if !cancellation.isCancelled, windowBudget > 0 {
                    // AX 与窗口截图并行，不额外拉长总预算：AX 最多 0.8s。
                    let axBudget = min(AXWindowTextCollector.defaultBudget, max(0, windowBudget))
                    let started = Date()
                    let axBox = AXResultBox()
                    let axSemaphore = DispatchSemaphore(value: 0)
                    DispatchQueue.global(qos: .utility).async {
                        let result = AXWindowTextCollector.collect(
                            target: axTarget,
                            cancellation: cancellation,
                            budget: axBudget
                        )
                        axBox.set(result)
                        axSemaphore.signal()
                    }

                    if let url = Screenshot.captureWindow(
                        windowID: target.windowID,
                        timeout: windowBudget,
                        cancellation: cancellation
                    ) {
                        guard !cancellation.isCancelled else {
                            Screenshot.remove(url)
                            return
                        }
                        // 1) 截图落盘：只带身份/窗口元信息，窗口文字标为 pending，先让面板上屏。
                        let seed = AppShotResult(
                            url: url,
                            kind: .window(title: target.title),
                            windowTitle: target.title,
                            appName: identity.appName,
                            bundleId: identity.bundleId,
                            axStatus: .unavailable,
                            axText: "",
                            windowTextSource: "ax",
                            windowTextPending: true
                        )
                        var lastEmitted = seed
                        onScreenshotReady(seed)

                        // 2) 截图落盘后立刻启动 Vision OCR，与剩余 AX 并行；不再挡住面板显示。
                        let ocrBudget = min(WindowOCR.defaultTimeout, max(0, overallDeadline.timeIntervalSinceNow - 0.12))
                        let ocrBox = WindowOCRBox()
                        let ocrSemaphore = DispatchSemaphore(value: 0)
                        if !cancellation.isCancelled, ocrBudget > 0.12 {
                            DispatchQueue.global(qos: .utility).async {
                                let result = WindowOCR.recognize(
                                    imageURL: url,
                                    timeout: ocrBudget,
                                    cancellation: cancellation
                                )
                                ocrBox.set(result)
                                ocrSemaphore.signal()
                            }
                        } else {
                            ocrBox.set(WindowOCRResult.empty(error: "no_budget", timedOut: true))
                            ocrSemaphore.signal()
                        }

                        let axWait = started.addingTimeInterval(axBudget).timeIntervalSinceNow
                        if axWait > 0 {
                            _ = axSemaphore.wait(timeout: .now() + axWait)
                        }
                        let ax = axBox.get() ?? AXCaptureResult(status: .timeout, text: "")
                        if !cancellation.isCancelled {
                            let axText = ax.status == .ok
                                ? ax.text.trimmingCharacters(in: .whitespacesAndNewlines)
                                : ""
                            if !axText.isEmpty {
                                // 3) AX 强窗口先回填 AX 文本，不等 OCR 完成。
                                let axOnly = makeWindowResult(
                                    url: url,
                                    target: target,
                                    identity: identity,
                                    ax: ax,
                                    windowTextSource: "ax"
                                )
                                if axOnly != lastEmitted {
                                    lastEmitted = axOnly
                                    onWindowTextUpdate(axOnly)
                                }
                            }
                        }

                        let ocrWait = overallDeadline.addingTimeInterval(-0.08).timeIntervalSinceNow
                        if ocrWait > 0 {
                            _ = ocrSemaphore.wait(timeout: .now() + ocrWait)
                        }
                        guard !cancellation.isCancelled else { return }
                        let ocr = ocrBox.get() ?? WindowOCRResult.empty(error: "ocr_timeout", timedOut: true)
                        let resolved = resolveWindowText(ax: ax, ocr: ocr)
                        let final = makeWindowResult(
                            url: url,
                            target: target,
                            identity: identity,
                            ax: resolved.result,
                            windowTextSource: resolved.source
                        )
                        // 4) 最终合并结果（含 OCR 补充或降级状态）回填；与上一条相同则跳过。
                        if final != lastEmitted {
                            lastEmitted = final
                            onWindowTextUpdate(final)
                        }
                        return
                    }
                }
            }

            // 窗口截图失败/无目标窗口：仅在面板尚未提前上屏（整屏回退未被禁止）时回退截当前屏。
            guard shouldRunScreenFallback(
                cancellation: cancellation,
                screenFallbackCancellation: screenFallbackCancellation
            ) else { return }
            let fallbackRemaining = overallDeadline.timeIntervalSinceNow
            guard fallbackRemaining > defaultMinFallbackTimeout else { return }
            let fallbackToken = ReadCancellationToken()
            fallbackToken.addParent(cancellation)
            fallbackToken.addParent(screenFallbackCancellation)
            let screenFrame = ScreenGeometry.screenContaining(point: mouseLocation, in: NSScreen.screens)?.frame
                ?? NSScreen.main?.frame
            guard let screenFrame,
                  let url = Screenshot.capture(
                      appKitRect: screenFrame,
                      timeout: fallbackRemaining,
                      cancellation: fallbackToken
                  )
            else { return }
            guard !fallbackToken.isCancelled else {
                Screenshot.remove(url)
                return
            }
            let identity = runningAppIdentity(forPID: frontmostPID)
            onScreenshotReady(makeFallbackResult(url: url, identity: identity))
        }
    }

}
