import AppKit
import CoreGraphics

/// 框选截图：全屏透明遮罩 → 拖拽选区 → `screencapture -x -R x,y,w,h`。
final class SelectionOverlayController {
    private var windows: [OverlayPanel] = []
    private var completion: ((CGRect?) -> Void)?
    private var finished = false

    /// 开始一次框选。松手时回调 AppKit 全局选区；Esc 或选区太小回调 nil。
    func begin(completion: @escaping (CGRect?) -> Void) {
        self.completion = completion
        finished = false

        let screens = NSScreen.screens
        guard !screens.isEmpty else {
            cancel()
            return
        }

        // 遮罩要盖住全屏 App，鼠标事件也要稳稳落到我们身上，所以这一次主动
        // 激活本 App；结束后调用方负责把焦点还给来源 App。
        AppActivation.activateCurrentApp()

        for screen in screens {
            let panel = OverlayPanel(
                contentRect: screen.frame,
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.hasShadow = false
            panel.level = .screenSaver
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            panel.ignoresMouseEvents = false
            panel.acceptsMouseMovedEvents = true
            panel.isReleasedWhenClosed = false
            panel.cancelTarget = self

            let view = SelectionView(frame: CGRect(origin: .zero, size: screen.frame.size))
            view.controller = self
            view.screenFrame = screen.frame
            panel.contentView = view

            windows.append(panel)
            panel.makeKeyAndOrderFront(nil)
            panel.orderFrontRegardless()
        }

        windows.first?.makeKey()
        if let first = windows.first, let view = first.contentView { first.makeFirstResponder(view) }
    }

    fileprivate func finish(rectInView: CGRect, screenFrame: CGRect) {
        guard !finished else { return }
        finished = true
        let global = CGRect(
            x: screenFrame.minX + rectInView.minX,
            y: screenFrame.minY + rectInView.minY,
            width: rectInView.width,
            height: rectInView.height
        )
        close()
        let callback = completion
        completion = nil
        // WindowServer 把遮罩窗口从合成里移出去约需一帧；立刻 screencapture
        // 有概率把 28% 半透明黑遮罩和选区蓝框截进 PNG。等 60ms 再交回调用方。
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) {
            callback?(global)
        }
    }

    fileprivate func cancel() {
        guard !finished else { return }
        finished = true
        close()
        let callback = completion
        completion = nil
        callback?(nil)
    }

    private func close() {
        // close() 而不是 orderOut()：遮罩是每屏一个，只 orderOut 会让窗口对象一直挂在 NSApp 上。
        for panel in windows { panel.close() }
        windows.removeAll()
    }
}

final class OverlayPanel: NSPanel {
    weak var cancelTarget: SelectionOverlayController?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func cancelOperation(_ sender: Any?) {
        if let cancelTarget {
            cancelTarget.cancel()
            return
        }
        super.cancelOperation(sender)
    }
}

final class SelectionView: NSView {
    weak var controller: SelectionOverlayController?
    var screenFrame: CGRect = .zero
    private var startPoint: CGPoint?
    private var currentPoint: CGPoint?

    override var acceptsFirstResponder: Bool { true }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .crosshair)
    }

    // MARK: 拖拽

    override func mouseDown(with event: NSEvent) {
        startPoint = convert(event.locationInWindow, from: nil)
        currentPoint = startPoint
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        currentPoint = convert(event.locationInWindow, from: nil)
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        currentPoint = convert(event.locationInWindow, from: nil)
        needsDisplay = true
        let rect = selectionRect
        guard rect.width >= 3, rect.height >= 3 else {
            controller?.cancel()
            return
        }
        controller?.finish(rectInView: rect, screenFrame: screenFrame)
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { // Esc
            controller?.cancel()
        } else {
            super.keyDown(with: event)
        }
    }

    private var selectionRect: CGRect {
        guard let startPoint, let currentPoint else { return .zero }
        return CGRect(
            x: min(startPoint.x, currentPoint.x),
            y: min(startPoint.y, currentPoint.y),
            width: abs(currentPoint.x - startPoint.x),
            height: abs(currentPoint.y - startPoint.y)
        )
    }

    // MARK: 绘制

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        context.setFillColor(NSColor.black.withAlphaComponent(0.28).cgColor)
        context.fill(bounds)

        let rect = selectionRect
        guard rect.width > 0, rect.height > 0 else {
            drawHint()
            return
        }

        context.setBlendMode(.clear)
        context.fill(rect)
        context.setBlendMode(.normal)

        NSColor.controlAccentColor.setStroke()
        let border = NSBezierPath(rect: rect)
        border.lineWidth = 1.5
        border.stroke()

        // 尺寸标签
        let label = "\(Int(rect.width.rounded())) × \(Int(rect.height.rounded()))"
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium),
            .foregroundColor: NSColor.white,
        ]
        let size = (label as NSString).size(withAttributes: attributes)
        var origin = CGPoint(x: rect.minX, y: rect.minY - size.height - 6)
        if origin.y < 4 { origin.y = rect.maxY + 6 }
        let background = CGRect(x: origin.x - 4, y: origin.y - 2, width: size.width + 8, height: size.height + 4)
        NSColor.black.withAlphaComponent(0.6).setFill()
        NSBezierPath(roundedRect: background, xRadius: 4, yRadius: 4).fill()
        (label as NSString).draw(at: origin, withAttributes: attributes)
    }

    private func drawHint() {
        let text = "拖拽框选，Esc 取消"
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 15, weight: .medium),
            .foregroundColor: NSColor.white.withAlphaComponent(0.85),
        ]
        let size = (text as NSString).size(withAttributes: attributes)
        let origin = CGPoint(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2)
        NSColor.black.withAlphaComponent(0.55).setFill()
        NSBezierPath(
            roundedRect: CGRect(x: origin.x - 14, y: origin.y - 8, width: size.width + 28, height: size.height + 16),
            xRadius: 8,
            yRadius: 8
        ).fill()
        (text as NSString).draw(at: origin, withAttributes: attributes)
    }
}

enum Screenshot {
    static func temporaryDirectory() -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("A2Orca", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// 用 `screencapture -x -R` 抓 AppKit 全局选区。返回临时 PNG 路径。
    /// 会同步等 `screencapture`（默认最多 5 秒），**不要在主线程调**。
    static func capture(
        appKitRect: CGRect,
        timeout: TimeInterval = 5.0,
        cancellation: ReadCancellationToken? = nil
    ) -> URL? {
        if cancellation?.isCancelled == true { return nil }
        let screens = NSScreen.screens
        let mainTop = ScreenGeometry.mainScreenTop(screens: screens.map { $0.frame })
        let screenFrame = ScreenGeometry.screenContaining(point: CGPoint(x: appKitRect.midX, y: appKitRect.midY), in: screens)?.frame
            ?? appKitRect
        guard let region = ScreenGeometry.regionArgument(
            selection: appKitRect,
            screenFrame: screenFrame,
            mainTop: mainTop
        ) else { return nil }

        return runScreenCapture(
            prefix: "shot",
            arguments: ["-x", "-R", region],
            timeout: timeout,
            cancellation: cancellation
        )
    }

    /// 用 `screencapture -x -o -l <windowID>` 静默截取指定窗口（去多余阴影）。
    /// **不要在主线程调**。
    static func captureWindow(
        windowID: CGWindowID,
        timeout: TimeInterval = 3.0,
        cancellation: ReadCancellationToken? = nil
    ) -> URL? {
        if cancellation?.isCancelled == true { return nil }
        return runScreenCapture(
            prefix: "appshot",
            arguments: ["-x", "-o", "-l", "\(windowID)"],
            timeout: timeout,
            cancellation: cancellation
        )
    }

    private static func runScreenCapture(
        prefix: String,
        arguments: [String],
        timeout: TimeInterval,
        cancellation: ReadCancellationToken?
    ) -> URL? {
        guard !AppProcessGuard.isProhibited else { return nil }
        let output = temporaryDirectory()
            .appendingPathComponent("\(prefix)-\(Int(Date().timeIntervalSince1970))-\(UInt32.random(in: 1000...9999)).png")

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        process.arguments = arguments + [output.path]
        process.standardError = Pipe()
        process.standardOutput = Pipe()

        do {
            try process.run()
        } catch {
            return nil
        }

        let deadline = Date().addingTimeInterval(max(0.2, timeout))
        while process.isRunning && Date() < deadline {
            if cancellation?.isCancelled == true {
                terminateProcess(process)
                try? FileManager.default.removeItem(at: output)
                return nil
            }
            usleep(30_000)
        }
        if process.isRunning {
            terminateProcess(process)
            try? FileManager.default.removeItem(at: output)
            return nil
        }
        process.waitUntilExit()
        if cancellation?.isCancelled == true {
            try? FileManager.default.removeItem(at: output)
            return nil
        }
        guard process.terminationStatus == 0 else {
            try? FileManager.default.removeItem(at: output)
            return nil
        }
        let size = (try? output.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
        guard size > 0, NSImage(contentsOf: output) != nil else {
            try? FileManager.default.removeItem(at: output)
            return nil
        }
        return output
    }

    private static func terminateProcess(_ process: Process) {
        if process.isRunning {
            process.terminate()
            let termDeadline = Date().addingTimeInterval(0.15)
            while process.isRunning && Date() < termDeadline {
                usleep(15_000)
            }
            if process.isRunning {
                kill(process.processIdentifier, SIGKILL)
            }
        }
        // SIGKILL / SIGTERM 后同步收割子进程，避免残留 zombie（defunct）进程。
        process.waitUntilExit()
    }

    /// 清掉自己留下的临时图（发送成功、取消、启动时清理一天前的）。
    static func remove(_ url: URL?) {
        guard let url else { return }
        try? FileManager.default.removeItem(at: url)
    }

    static func sweepStale() {
        sweepStale(directory: temporaryDirectory())
    }

    /// 启动清理：`appshot-context-*.json` 无条件清掉（进程刚起不可能有在途发送）；
    /// 截图仍按一天前清理。
    static func sweepStale(directory: URL, now: Date = Date()) {
        let cutoff = now.addingTimeInterval(-86400)
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return }
        for file in files {
            let name = file.lastPathComponent
            if name.hasPrefix("appshot-context-") && name.hasSuffix(".json") {
                try? FileManager.default.removeItem(at: file)
                continue
            }
            let modified = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            if let modified, modified < cutoff { try? FileManager.default.removeItem(at: file) }
        }
    }
}
