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

/// 一次 AppShot 截图产物。
struct AppShotResult: Equatable {
    let url: URL
    let kind: AppShotKind
    let windowTitle: String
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

    static func capture(
        frontmostPID: pid_t?,
        mouseLocation: CGPoint,
        cancellation: ReadCancellationToken = ReadCancellationToken(),
        totalTimeout: TimeInterval = defaultTotalTimeout
    ) -> AppShotResult? {
        guard !cancellation.isCancelled else { return nil }
        guard !AppProcessGuard.isProhibited else { return nil }
        guard Permissions.screenCaptureGranted else { return nil }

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
                      ),
                      let url = Screenshot.captureWindow(
                          windowID: target.windowID,
                          timeout: windowBudget,
                          cancellation: cancellation
                      )
                else { return nil }
                return AppShotResult(
                    url: url,
                    kind: .window(title: target.title),
                    windowTitle: target.title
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
                return AppShotResult(url: url, kind: .screenFallback, windowTitle: "")
            }
        )
    }
}
