import AppKit

/// 一块屏的坐标信息。`frame` 是 AppKit 全局坐标（原点在主屏左下、y 向上）。
struct DisplayInfo: Equatable {
    let id: UInt32
    let frame: CGRect     // AppKit points
    let scale: CGFloat    // 1 或 2
}

/// 选区（AppKit points）→ `screencapture -R` 参数的换算。
///
/// 换算规则（已在本机实测）：
/// - `screencapture -R x,y,w,h` 吃的是**点**，不是像素。实测抓 `0,0,100,100` 在 2x 屏上
///   得到 200×200 的 PNG，所以 `-R` 里的宽高保持点值，Retina 缩放由 screencapture 自己处理。
/// - `-R` 的原点是**主屏左上角**、y 向下（CoreGraphics 全局坐标）；AppKit 的原点是主屏
///   左下角、y 向上。翻转公式：`cgY = 主屏上边界 − (appKitY + h)`。主屏 origin 是 (0,0)，
///   所以主屏上边界就是主屏高度。
/// - 副屏可以有负数坐标（主屏左侧/上方），公式照样成立，不需要按屏平移。
enum ScreenGeometry {
    /// 主屏在 AppKit 里的上边界（主屏 origin 是 0,0，所以等于它的高度）。
    static func mainScreenTop(screens: [CGRect]) -> CGFloat {
        screens.first?.maxY ?? 0
    }

    static func flipToCG(appKitRect: CGRect, mainTop: CGFloat) -> CGRect {
        CGRect(
            x: appKitRect.minX,
            y: mainTop - appKitRect.maxY,
            width: appKitRect.width,
            height: appKitRect.height
        )
    }

    /// 把选区夹到这一块屏里，再给 `-R` 用的字符串。空选区返回 nil。
    static func regionArgument(
        selection: CGRect,
        screenFrame: CGRect,
        mainTop: CGFloat,
        minimumSide: CGFloat = 3
    ) -> String? {
        let clipped = selection.intersection(screenFrame)
        guard !clipped.isNull, clipped.width >= minimumSide, clipped.height >= minimumSide else {
            return nil
        }
        let cg = flipToCG(appKitRect: clipped, mainTop: mainTop)
        let x = Int(cg.minX.rounded())
        let y = Int(cg.minY.rounded())
        let w = max(1, Int(cg.width.rounded()))
        let h = max(1, Int(cg.height.rounded()))
        return "\(x),\(y),\(w),\(h)"
    }

    /// 抓图落盘的像素尺寸，只用来在文档和自检里把 Retina 换算讲清楚。
    static func expectedPixelSize(selection: CGRect, scale: CGFloat) -> CGSize {
        CGSize(width: selection.width * scale, height: selection.height * scale)
    }

    /// 运行时用：NSScreen ↔ CG 显示器 id 对上，拿到 AppKit 全局 frame 与缩放。
    static func currentDisplays() -> [DisplayInfo] {
        let screens = NSScreen.screens
        var displays: [DisplayInfo] = []
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else {
            return screens.map { screen in
                DisplayInfo(id: 0, frame: screen.frame, scale: screen.backingScaleFactor)
            }
        }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetActiveDisplayList(count, &ids, &count) == .success else { return displays }
        for id in ids.prefix(Int(count)) {
            let bounds = CGDisplayBounds(id)
            let screen = screens.first {
                ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == id
            }
            let scale = screen?.backingScaleFactor ?? (CGFloat(CGDisplayPixelsWide(id)) / max(1, bounds.width))
            displays.append(DisplayInfo(id: id, frame: screen?.frame ?? bounds, scale: scale))
        }
        return displays
    }

    /// 根据光标点找所在屏幕索引：
    /// 1) 精确命中 `frame.contains(point)`；
    /// 2) 含右/上边界的闭区间命中（解决光标贴在副屏最右/最上沿时 half-open contains 返回 false 错回主屏）；
    /// 3) 最近的一块屏。
    static func screenIndexContaining(point: CGPoint, screenFrames: [CGRect]) -> Int? {
        guard !screenFrames.isEmpty else { return nil }
        if let exact = screenFrames.firstIndex(where: { $0.contains(point) }) {
            return exact
        }
        if let inclusive = screenFrames.firstIndex(where: {
            point.x >= $0.minX && point.x <= $0.maxX && point.y >= $0.minY && point.y <= $0.maxY
        }) {
            return inclusive
        }
        var bestIndex = 0
        var bestDist = CGFloat.greatestFiniteMagnitude
        for (idx, frame) in screenFrames.enumerated() {
            let cx = min(max(point.x, frame.minX), frame.maxX)
            let cy = min(max(point.y, frame.minY), frame.maxY)
            let dx = point.x - cx
            let dy = point.y - cy
            let d2 = dx * dx + dy * dy
            if d2 < bestDist {
                bestDist = d2
                bestIndex = idx
            }
        }
        return bestIndex
    }

    static func screenContaining(point: CGPoint, in screens: [NSScreen]) -> NSScreen? {
        guard let index = screenIndexContaining(point: point, screenFrames: screens.map { $0.frame }) else {
            return nil
        }
        return screens[index]
    }

    /// 按矩形（面板 frame）找所在屏幕：取重叠面积最大的屏幕；完全不与任何屏幕相交时返回 nil。
    /// 动态 refit 必须用面板当前所在屏，而不是鼠标所在屏。
    static func screenIndexContaining(rect: CGRect, screenFrames: [CGRect]) -> Int? {
        guard !screenFrames.isEmpty else { return nil }
        var bestIndex: Int?
        var bestArea: CGFloat = 0
        for (index, frame) in screenFrames.enumerated() {
            let hit = frame.intersection(rect)
            guard !hit.isNull else { continue }
            let area = hit.width * hit.height
            if bestIndex == nil || area > bestArea {
                bestIndex = index
                bestArea = area
            }
        }
        return bestIndex
    }

    static func screenContaining(rect: CGRect, in screens: [NSScreen]) -> NSScreen? {
        guard let index = screenIndexContaining(rect: rect, screenFrames: screens.map { $0.frame }) else {
            return nil
        }
        return screens[index]
    }

    /// 计算派活面板的安全显示原点，确保在多屏与刘海屏下始终完整落在 `visibleFrame` 内，
    /// 不会压到刘海/菜单栏，也不会因屏幕过小出现 min > max 倒置而被推出屏外。
    static func panelOrigin(
        near point: CGPoint,
        panelSize: CGSize,
        visibleFrame: CGRect,
        margin: CGFloat = 8,
        cursorOffset: CGFloat = 10
    ) -> CGPoint {
        let desiredX = point.x + cursorOffset
        let desiredY = point.y - panelSize.height - cursorOffset

        let x: CGFloat
        if panelSize.width + margin * 2 <= visibleFrame.width {
            let minX = visibleFrame.minX + margin
            let maxX = visibleFrame.maxX - panelSize.width - margin
            x = min(max(desiredX, minX), maxX)
        } else {
            x = visibleFrame.minX
        }

        let y: CGFloat
        if panelSize.height + margin * 2 <= visibleFrame.height {
            let minY = visibleFrame.minY + margin
            let maxY = visibleFrame.maxY - panelSize.height - margin
            y = min(max(desiredY, minY), maxY)
        } else {
            // 屏幕比面板矮时把顶部对齐 visibleFrame.maxY，保证面板顶不钻进刘海/菜单栏。
            y = visibleFrame.maxY - panelSize.height
        }

        return CGPoint(x: x, y: y)
    }

    /// 面板动态改尺寸（状态/错误/提示展开或收起）后的原点：
    /// - 默认保持顶边不动、向下展开；
    /// - 底部空间不足（靠屏幕下沿打开）时改为保持底边不动、向上展开；
    /// - 最后统一夹进 visibleFrame 的 `margin` 安全区，避免按钮/状态被裁到屏外。
    static func panelRefitOrigin(
        currentFrame: CGRect,
        newSize: CGSize,
        visibleFrame: CGRect,
        margin: CGFloat = 8
    ) -> CGPoint {
        let x: CGFloat
        if newSize.width + margin * 2 <= visibleFrame.width {
            let minX = visibleFrame.minX + margin
            let maxX = visibleFrame.maxX - newSize.width - margin
            x = min(max(currentFrame.minX, minX), maxX)
        } else {
            x = visibleFrame.minX
        }

        let y: CGFloat
        if newSize.height + margin * 2 <= visibleFrame.height {
            let minY = visibleFrame.minY + margin
            let maxY = visibleFrame.maxY - newSize.height - margin
            let topAnchored = currentFrame.maxY - newSize.height
            let preferred = topAnchored >= minY ? topAnchored : currentFrame.minY
            y = min(max(preferred, minY), maxY)
        } else {
            // 屏幕比面板矮时与 panelOrigin 一致：顶部对齐 visibleFrame.maxY，保证不钻进刘海/菜单栏。
            y = visibleFrame.maxY - newSize.height
        }

        return CGPoint(x: x, y: y)
    }
}
