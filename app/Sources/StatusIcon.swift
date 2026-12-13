import AppKit

/// 菜单栏图标：一个圆角框 + 一支斜箭头，模板图随深浅色自动反色。
/// 按目标边长等比缩放：菜单栏越满越要把状态项收窄，16pt 时不能把边框画到框外。
enum StatusIcon {
    /// 原始设计稿按 18×18 画，引用时按 size/18 缩放。
    static let designSize: CGFloat = 18

    static func make(size: CGFloat = 16) -> NSImage {
        let side = max(8, size)
        let image = NSImage(size: NSSize(width: side, height: side), flipped: false) { rect in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            context.saveGState()
            let scale = rect.width / designSize
            context.scaleBy(x: scale, y: scale)

            NSColor.black.setStroke()
            let frame = NSBezierPath(
                roundedRect: NSRect(x: 2, y: 5.5, width: 14, height: 10.5),
                xRadius: 3,
                yRadius: 3
            )
            frame.lineWidth = 1.4
            frame.stroke()

            let arrow = NSBezierPath()
            arrow.move(to: NSPoint(x: 6.2, y: 12.2))
            arrow.line(to: NSPoint(x: 12.4, y: 7.0))
            arrow.lineWidth = 1.4
            arrow.stroke()

            let head = NSBezierPath()
            head.move(to: NSPoint(x: 9.2, y: 7.0))
            head.line(to: NSPoint(x: 12.4, y: 7.0))
            head.line(to: NSPoint(x: 12.4, y: 10.0))
            head.lineWidth = 1.4
            head.stroke()

            context.restoreGState()
            return true
        }
        image.isTemplate = true
        return image
    }
}
