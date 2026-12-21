import AppKit
import Carbon.HIToolbox

struct ComposeContext {
    var sourceAppName: String
    var sourceAppIcon: NSImage?
    var text: String
    var screenshot: URL?
    var screenshotKind: AppShotKind = .regionSelection
    var windowTitle: String = ""
    var initialInstruction: String = ""
    /// 当用户点「×」移除截图后再点「框选」并在遮罩中按 Esc 取消返回时，
    /// 保留「未附截图」与「框选」按钮行（缩略图与「×」保持隐藏）。
    var keepScreenshotHeaderWhenEmpty: Bool = false
    var bots: [BotInfo]
    /// 历史兼容字段（旧版 Bot 下拉的初值）。3.2.0 起面板不再展示 Bot 下拉，
    /// 派活面板以当前 Bot 列表 + 配置解析出的默认 Bot 进入自动路由入口，
    /// 目标 Bot 也可由正文/指令里的 `@Bot` 覆盖决定。
    var initialBot: String
    var notice: String?
    /// 面板关掉后要把焦点还给的外部 App。
    var restoreApp: NSRunningApplication?
    /// AppShot 窗口上下文（App/bundle id/窗口标题/AX 状态与文本）；无 AppShot 或框选截图为 nil。
    var appshot: AppShotContext? = nil
    /// 3.5.2：appshot 只是截图阶段种子（AX/OCR 仍在后台补齐）。为 true 时保留元数据但不显示窗口文字/降级标签。
    var appshotPending: Bool = false
    /// 配置里的 targetBot（自动路由兜底 Bot 的候选；由 main 注入，测试可显式传入）。
    var configuredTargetBot: String? = nil
    /// 可选本机视觉模型补充通道（测试可注入；生产用 WindowVisionClient）。
    var visionEnricher: ((URL, TimeInterval, @escaping (WindowVisionResult) -> Void) -> Void)? = nil
}

/// 从面板点击「框选」替换默认 AppShot 时保留的用户草稿快照。
struct ComposeDraftSnapshot: Equatable {
    let text: String
    let instruction: String
    let selectedBot: String
    let oldScreenshot: URL?
    let oldScreenshotKind: AppShotKind
    let oldWindowTitle: String
    let oldAppshot: AppShotContext?
    let keepScreenshotHeaderWhenEmpty: Bool
}

/// 带占位符的指令输入框：内容为空且不在 IME 组字态时绘制浅色提示。
final class PlaceholderTextView: NSTextView {
    var placeholderText: String = "" {
        didSet { needsDisplay = true }
    }

    /// 仅供离屏测试断言绘制顺序：占位符必须在 super.draw（正文/光标）之前绘制，不能盖住光标。
    private(set) var testPlaceholderDrawnBeforeSuperDraw = false

    override var string: String {
        didSet { needsDisplay = true }
    }

    override func draw(_ dirtyRect: NSRect) {
        let drawsPlaceholder = string.isEmpty && !hasMarkedText() && !placeholderText.isEmpty
        testPlaceholderDrawnBeforeSuperDraw = drawsPlaceholder
        // 先画占位符，再交给 super 画正文、选区与插入光标，避免空态聚焦时光标被占位符覆盖。
        if drawsPlaceholder {
            let paddingX = textContainerInset.width + (textContainer?.lineFragmentPadding ?? 0)
            let attributes: [NSAttributedString.Key: Any] = [
                .font: font ?? NSFont.systemFont(ofSize: 13),
                .foregroundColor: NSColor.placeholderTextColor,
            ]
            (placeholderText as NSString).draw(
                at: NSPoint(x: paddingX, y: textContainerInset.height),
                withAttributes: attributes
            )
        }
        super.draw(dirtyRect)
    }

    override func didChangeText() {
        super.didChangeText()
        needsDisplay = true
    }

    /// IME 组字/取消组字不一定经过 didChangeText；这里显式整视图失效，
    /// 避免旧的占位符碎片残留或组字取消后占位符不恢复。
    override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
        needsDisplay = true
    }

    override func unmarkText() {
        super.unmarkText()
        needsDisplay = true
    }
}

protocol ComposePanelDelegate: AnyObject {
    func composePanelDidSend(_ controller: ComposePanelController, bot: String)
    func composePanelDidCancel(_ controller: ComposePanelController)
    func composePanelDidMinimize(_ controller: ComposePanelController)
}

extension ComposePanelDelegate {
    func composePanelDidMinimize(_ controller: ComposePanelController) {}
}

/// 按 Esc 时的动作决策（纯枚举，便于单测）。
enum EscAction: Equatable {
    /// 中文/日文等输入法正在组字或选词：把 Esc 交还给输入法取消候选，绝不关闭面板。
    case passToInputMethod
    /// 正在发送中：拦截按键（防误关丢草稿），保留面板与草稿并提示状态。
    case blockedWhileSending
    /// 正常关闭面板并归还焦点。
    case closePanel
}

/// 回车发送意图：默认 Enter 新建独立会话，⌘Enter 复用固定入口会话。
enum SendShortcutIntent: Equatable {
    case newChat
    case reuseEntry
}

final class ComposePanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    /// 焦点可能在下拉、按钮、输入框或空白区，窗口层与 delegate / monitor 共同形成 Esc 闭环。
    weak var escTarget: ComposePanelController?

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if ComposePanelController.isPlainEscapeEvent(event), let escTarget {
            switch escTarget.handleEscapeKeyEvent() {
            case .passToInputMethod:
                // 组字态：绝不继续走 super.performKeyEquivalent，避免按钮快捷键抢走 Esc。
                return false
            case .blockedWhileSending, .closePanel:
                return true
            }
        }
        if ComposePanelController.isReturnKeyEvent(event), let escTarget {
            // 输入法组字中：无论普通 Enter / ⇧Enter / ⌘Enter，一律交还输入法上屏，绝不误发。
            if escTarget.hasMarkedTextInFirstResponder() {
                return false
            }
            let mods = event.modifierFlags.intersection([.command, .shift, .option, .control])
            if mods == [.command] {
                escTarget.triggerSend(newChat: ComposePanelController.resolvedNewChat(isCommandModifier: true))
                return true
            }
            if mods.isEmpty {
                // 普通 Enter：焦点在 NSTextView 时交由 doCommandBy 处理；非文本焦点直接按默认投递方式发送。
                if !(firstResponder is NSTextView) {
                    escTarget.triggerSend(newChat: ComposePanelController.resolvedNewChat(isCommandModifier: false))
                    return true
                }
                return false
            }
            // ⇧Enter（换行）或带 Option/Control 的回车：绝不落到任何按钮快捷键，直接交回输入框。
            return false
        }
        if AppMainMenu.performEditKeyEquivalent(event, in: self) {
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func cancelOperation(_ sender: Any?) {
        if let escTarget {
            switch escTarget.handleEscapeCommand(from: nil) {
            case .passToInputMethod:
                break
            case .blockedWhileSending, .closePanel:
                return
            }
        }
        super.cancelOperation(sender)
    }

    override func keyDown(with event: NSEvent) {
        if ComposePanelController.isPlainEscapeEvent(event), let escTarget {
            switch escTarget.handleEscapeKeyEvent() {
            case .passToInputMethod:
                super.keyDown(with: event)
            case .blockedWhileSending, .closePanel:
                return
            }
            return
        }
        super.keyDown(with: event)
    }
}

/// 面板顶部自绘交通灯窗口控制按钮：无标题栏的 borderless NSPanel 没有系统窗口按钮，
/// 这里用 22×22 热区的圆形按钮提供关闭 / 最小化 / 最大化·还原，禁用态明确变灰。
final class WindowControlButton: NSButton {
    enum Kind { case close, minimize, zoom }

    let kind: Kind
    var isZoomedState = false {
        didSet { needsDisplay = true }
    }
    private(set) var isHovered = false
    private(set) var isPressed = false
    private var trackingArea: NSTrackingArea?

    init(kind: Kind) {
        self.kind = kind
        super.init(frame: NSRect(x: 0, y: 0, width: 22, height: 22))
        isBordered = false
        title = ""
        image = nil
        imagePosition = .noImage
        setButtonType(.momentaryChange)
        refusesFirstResponder = true
        focusRingType = .none
        translatesAutoresizingMaskIntoConstraints = false
        widthAnchor.constraint(equalToConstant: 22).isActive = true
        heightAnchor.constraint(equalToConstant: 22).isActive = true
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        toolTip = ComposePanelController.windowControlToolTip(kind: kind, isZoomed: false, isSending: false)
        setAccessibilityLabel(ComposePanelController.windowControlLabel(kind: kind, isZoomed: false))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var intrinsicContentSize: NSSize { NSSize(width: 22, height: 22) }

    private var darkAppearance: Bool {
        effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    }

    override var isEnabled: Bool {
        didSet {
            if !isEnabled {
                updateHoverState(false)
                updatePressedState(false)
            }
            needsDisplay = true
        }
    }

    /// 悬停/按下状态显式更新，便于鼠标事件与离屏测试共用。
    func updateHoverState(_ hovering: Bool) {
        let next = hovering && isEnabled
        guard next != isHovered else { return }
        isHovered = next
        needsDisplay = true
    }

    func updatePressedState(_ pressed: Bool) {
        let next = pressed && isEnabled
        guard next != isPressed else { return }
        isPressed = next
        needsDisplay = true
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        updateHoverState(true)
        super.mouseEntered(with: event)
    }

    override func mouseExited(with event: NSEvent) {
        updateHoverState(false)
        super.mouseExited(with: event)
    }

    override func highlight(_ flag: Bool) {
        super.highlight(flag)
        updatePressedState(flag)
    }

    private func blend(_ color: NSColor, with fraction: CGFloat, of other: NSColor) -> NSColor {
        color.blended(withFraction: fraction, of: other) ?? color
    }

    private var baseFillColor: NSColor {
        switch kind {
        case .close:
            return NSColor(srgbRed: 1.0, green: 0.373, blue: 0.341, alpha: 1.0)
        case .minimize:
            return NSColor(srgbRed: 0.996, green: 0.737, blue: 0.180, alpha: 1.0)
        case .zoom:
            return NSColor(srgbRed: 0.157, green: 0.784, blue: 0.251, alpha: 1.0)
        }
    }

    private var fillColor: NSColor {
        guard isEnabled else {
            return darkAppearance
                ? NSColor(calibratedWhite: 0.42, alpha: 0.55)
                : NSColor(calibratedWhite: 0.78, alpha: 0.72)
        }
        let base = baseFillColor
        if isPressed {
            return blend(base, with: darkAppearance ? 0.24 : 0.20, of: .black)
        }
        if isHovered {
            return blend(base, with: darkAppearance ? 0.16 : 0.24, of: .white)
        }
        return base
    }

    private var borderColor: NSColor {
        guard isEnabled else {
            return NSColor.labelColor.withAlphaComponent(darkAppearance ? 0.14 : 0.10)
        }
        let base: NSColor
        switch kind {
        case .close: base = NSColor(srgbRed: 0.88, green: 0.27, blue: 0.24, alpha: 1.0)
        case .minimize: base = NSColor(srgbRed: 0.87, green: 0.62, blue: 0.14, alpha: 1.0)
        case .zoom: base = NSColor(srgbRed: 0.10, green: 0.68, blue: 0.18, alpha: 1.0)
        }
        if isPressed { return blend(base, with: 0.28, of: .black) }
        if isHovered { return blend(base, with: 0.28, of: .white) }
        return base
    }

    private var glyphColor: NSColor {
        guard isEnabled else { return NSColor.secondaryLabelColor.withAlphaComponent(0.55) }
        return NSColor(calibratedWhite: 0.08, alpha: isPressed ? 0.92 : 0.78)
    }

    var testFillColor: NSColor { fillColor }
    var testBorderColor: NSColor { borderColor }
    var testGlyphColor: NSColor { glyphColor }

    override func draw(_ dirtyRect: NSRect) {
        let diameter: CGFloat = 13
        let circleRect = NSRect(
            x: (bounds.width - diameter) / 2,
            y: (bounds.height - diameter) / 2,
            width: diameter,
            height: diameter
        )
        // 悬停/按下时先画一圈对比色光晕，保持红黄绿本体配色不变，深浅色外观都可读。
        if isEnabled && (isHovered || isPressed) {
            let haloRect = circleRect.insetBy(dx: isPressed ? -3 : -2.5, dy: isPressed ? -3 : -2.5)
            let halo = NSBezierPath(ovalIn: haloRect)
            if isPressed {
                NSColor.black.withAlphaComponent(darkAppearance ? 0.22 : 0.12).setFill()
            } else {
                NSColor.labelColor.withAlphaComponent(darkAppearance ? 0.28 : 0.18).setFill()
            }
            halo.fill()
        }
        let circle = NSBezierPath(ovalIn: circleRect)
        fillColor.setFill()
        circle.fill()
        borderColor.setStroke()
        circle.lineWidth = isPressed ? 1.2 : (isHovered ? 1.0 : 0.75)
        circle.stroke()
        drawGlyph(in: circleRect)
    }

    private func drawGlyph(in circleRect: NSRect) {
        glyphColor.setStroke()
        let path = NSBezierPath()
        path.lineWidth = 1.25
        path.lineCapStyle = .round
        path.lineJoinStyle = .round
        let d = circleRect.width * 0.21
        let cx = circleRect.midX
        let cy = circleRect.midY
        switch kind {
        case .close:
            path.move(to: CGPoint(x: cx - d, y: cy - d))
            path.line(to: CGPoint(x: cx + d, y: cy + d))
            path.move(to: CGPoint(x: cx - d, y: cy + d))
            path.line(to: CGPoint(x: cx + d, y: cy - d))
        case .minimize:
            path.move(to: CGPoint(x: cx - d, y: cy))
            path.line(to: CGPoint(x: cx + d, y: cy))
        case .zoom:
            let inset = circleRect.width * 0.27
            let r = circleRect.insetBy(dx: inset, dy: inset)
            let bl = CGPoint(x: r.minX, y: r.minY)
            let tr = CGPoint(x: r.maxX, y: r.maxY)
            let head = circleRect.width * 0.18
            if !isZoomedState {
                // 最大化：对角线两端向外箭头
                path.move(to: bl)
                path.line(to: tr)
                path.move(to: CGPoint(x: tr.x - head, y: tr.y)); path.line(to: tr)
                path.move(to: CGPoint(x: tr.x, y: tr.y - head)); path.line(to: tr)
                path.move(to: CGPoint(x: bl.x + head, y: bl.y)); path.line(to: bl)
                path.move(to: CGPoint(x: bl.x, y: bl.y + head)); path.line(to: bl)
            } else {
                // 还原：四角向内箭头
                let innerBL = CGPoint(x: circleRect.midX - head * 0.25, y: circleRect.midY - head * 0.25)
                let innerTR = CGPoint(x: circleRect.midX + head * 0.25, y: circleRect.midY + head * 0.25)
                path.move(to: bl)
                path.line(to: innerBL)
                path.move(to: CGPoint(x: innerBL.x - 0, y: innerBL.y + head)); path.line(to: innerBL)
                path.move(to: CGPoint(x: innerBL.x + head, y: innerBL.y)); path.line(to: innerBL)
                path.move(to: tr)
                path.line(to: innerTR)
                path.move(to: CGPoint(x: innerTR.x - head, y: innerTR.y)); path.line(to: innerTR)
                path.move(to: CGPoint(x: innerTR.x, y: innerTR.y - head)); path.line(to: innerTR)
            }
        }
        path.stroke()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
}

/// 浮动派活面板：顶部来源/上下文卡片、中部指令输入与自动路由提示、底部状态与操作按钮。
/// Enter 发送、⇧Enter 换行、Esc 取消（IME 组字态交给输入法，发送中防误关丢草稿）；发送失败时面板和草稿都留着。
final class ComposePanelController: NSObject, NSTextViewDelegate, NSWindowDelegate {
    typealias SendHandler = (_ request: SendRequest, _ completion: @escaping (SendOutcome) -> Void) -> Void

    weak var delegate: ComposePanelDelegate?
    /// 每次发送桥返回结果（成功或失败）时回调，用于自动刷新控制台「历史记录」标签页。
    var onSendFinished: (() -> Void)?
    /// 点击截图条上的「框选」按钮时回调，由宿主切入框选遮罩并在完成后保留草稿重新打开面板。
    var onRequestRegionCapture: ((ComposeDraftSnapshot) -> Void)?
    /// 3.5.2 流式上下文：发送时如果后台 AX/OCR/选字还没补齐，由宿主注入等待器（最多等到预算上限）。
    /// 默认 nil 保持旧同步发送路径（离屏单测/手动面板没有后台任务）。
    var contextWaitHandler: ((TimeInterval, @escaping (Bool) -> Void) -> Void)?
    /// 供宿主判断是否真的有后台任务在跑：false 时直接发送，不显示「正在补齐窗口上下文…」也不走异步等待。
    /// nil 视为可能等待（兼容只注入 contextWaitHandler 的测试/调用方）。
    var hasPendingContextForSend: (() -> Bool)?
    /// 发送前等待后台上下文补齐的上限（秒），默认 0.9s（≤1.0s）。
    var contextWaitTimeout: TimeInterval = ComposePanelController.defaultContextWaitTimeout

    private let context: ComposeContext
    private let sendHandler: SendHandler
    private let panel: ComposePanel
    private let effectView = NSVisualEffectView()
    private let contentTextView: NSTextView
    private let instructionTextView: NSTextView
    private let contentScroll: NSScrollView
    private let instructionScroll: NSScrollView
    private let screenshotSection = NSStackView()
    private let screenshotBadgeLabel = NSTextField(labelWithString: "")
    private let regionCaptureButton = NSButton(title: "框选", target: nil, action: nil)
    private let removeScreenshotButton = NSButton(title: "×", target: nil, action: nil)
    private var screenshotPreviewRow: NSView?
    private let windowTextSection = NSStackView()
    private let windowTextCaptionLabel = NSTextField(labelWithString: "")
    private let removeWindowTextButton = NSButton(title: "移除窗口文字", target: nil, action: nil)
    private var windowTextPreviewScroll: NSScrollView?
    private var windowTextPreviewTextView: NSTextView?
    private var visionGeneration = 0
    private let contentSection = NSStackView()
    private let contentCaptionLabel = NSTextField(labelWithString: "选中文字")
    private let sourceNameLabel = NSTextField(labelWithString: "")
    private let sourceTitleLabel = NSTextField(labelWithString: "")
    private let routingHintLabel = NSTextField(labelWithString: "")
    private let shortcutHintLabel = NSTextField(labelWithString: "")
    private let statusLabel = NSTextField(labelWithString: "")
    private let sendButton = NSButton(title: "发送", target: nil, action: nil)
    private let cancelButton = NSButton(title: "取消", target: nil, action: nil)
    private let closeWindowButton = WindowControlButton(kind: .close)
    private let minimizeWindowButton = WindowControlButton(kind: .minimize)
    private let zoomWindowButton = WindowControlButton(kind: .zoom)
    private var keyMonitor: Any?
    private var offscreenMonitorActive = false
    private var sending = false
    /// 发送请求已按当时的上下文构造完毕并交给桥：之后到达的流式上下文回填必须丢弃，防止改写已发内容。
    private var contextFrozenForSend = false
    /// 用户主动移除过窗口文字/截图：迟到的 AX/OCR/截图回填不得把它们复活。
    private var windowTextDismissed = false
    private var removedScreenshot = false
    private var contentEditedByUser = false
    /// 桥返回 exit 2＝已经写进 outbox。这时再发一次就是重复条目，所以禁掉发送。
    private var queued = false
    private var cancelled = false
    /// 首次成为 Key 窗口时自动把光标落进「指令」输入框的一次性标志（聚焦完成后清零，避免用户主动点进上方选字框时被抢回焦点）。
    private var needsInitialInstructionFocus = true
    private var selectedBot: String
    private var currentScreenshot: URL?
    private var currentScreenshotKind: AppShotKind
    private var currentWindowTitle: String
    private var currentAppshot: AppShotContext?
    /// 窗口文字仍在后台补齐（种子元数据已保留，但不展示降级标签/写入假文字）。
    private var windowTextPending = false
    private let previewFont = NSFont.systemFont(ofSize: 12.5)
    private var isZoomed = false
    private(set) var isMinimized = false
    private var normalFrameBeforeZoom: CGRect?
    private var isClampingWindowFrame = false
    private var stackView: NSStackView?
    private var headerWidthConstraint: NSLayoutConstraint?
    private var footerInfoWidthConstraint: NSLayoutConstraint?
    private var stackWidthCapConstraints: [NSLayoutConstraint] = []
    private var widthEqualityConstraints: [(constraint: NSLayoutConstraint, offset: CGFloat)] = []
    private var contentScrollHeightConstraint: NSLayoutConstraint?
    private var instructionScrollHeightConstraint: NSLayoutConstraint?
    private var windowTextPreviewHeightConstraint: NSLayoutConstraint?
    private var screenshotThumbView: NSImageView?
    private var screenshotThumbWidthConstraint: NSLayoutConstraint?
    private var screenshotThumbHeightConstraint: NSLayoutConstraint?
    private var screenshotFileLabel: NSTextField?
    private var screenshotImageSize: CGSize = .zero

    /// 3.5.2 发送前等待后台上下文补齐的默认上限（秒）；需求约束 ≤0.8–1.0s。
    static let defaultContextWaitTimeout: TimeInterval = 0.9
    private static let width: CGFloat = 460
    private static let horizontalPadding: CGFloat = 16
    private static let zoomMargin: CGFloat = 12

    /// 纯函数：最大化目标 frame——在当前屏 visibleFrame 内留出 zoomMargin，绝不盖菜单栏/程序坞。
    static func zoomedFrame(in visibleFrame: CGRect, margin: CGFloat = ComposePanelController.zoomMargin) -> CGRect {
        let m = max(0, min(margin, min(visibleFrame.width, visibleFrame.height) / 2))
        return CGRect(
            x: visibleFrame.minX + m,
            y: visibleFrame.minY + m,
            width: max(1, visibleFrame.width - m * 2),
            height: max(1, visibleFrame.height - m * 2)
        )
    }

    /// 纯函数：窗口控制按钮 tooltip；发送中明确提示暂不可用，最大化后变为「还原」。
    static func windowControlToolTip(kind: WindowControlButton.Kind, isZoomed: Bool, isSending: Bool) -> String {
        if isSending {
            switch kind {
            case .close: return "关闭（发送中暂不可用）"
            case .minimize: return "最小化（发送中暂不可用）"
            case .zoom: return isZoomed ? "还原窗口（发送中暂不可用）" : "最大化（发送中暂不可用）"
            }
        }
        switch kind {
        case .close: return "关闭（Esc）"
        case .minimize: return "最小化（可从菜单栏、唤起快捷键或 Orca 插件再次唤起恢复）"
        case .zoom: return isZoomed ? "还原窗口" : "最大化到当前屏幕"
        }
    }

    static func windowControlLabel(kind: WindowControlButton.Kind, isZoomed: Bool) -> String {
        switch kind {
        case .close: return "关闭"
        case .minimize: return "最小化"
        case .zoom: return isZoomed ? "还原窗口" : "最大化窗口"
        }
    }

    /// 指令输入框占位文案；Bot 路由由桥自动完成，面板不再展示固定目标 Bot。
    static let instructionPlaceholder = "要它做什么…"
    /// router.parseOverrides 只匹配指令开头的连续 @ token，提示必须写清「指令开头写」。
    static let routingHintText = "自动路由 · 指令开头写 @Bot名 / @新会话 可指定"
    /// 自动路由面板发送的默认 Bot：按当前 Bot 列表 + 配置动态解析（共享规则见 BotCatalog）。
    /// 发送解析出的默认 Bot 时，router 会把它视为自动路由基线而不是手动定向。
    static func autoRouteBot(bots: [BotInfo], configured: String? = nil) -> String {
        BotCatalog.resolveDefaultBot(bots: bots, configured: configured)
    }

    var isVisible: Bool { panel.isVisible }
    var screenshotURL: URL? { currentScreenshot }
    var restoreApp: NSRunningApplication? { context.restoreApp }
    /// 发送中保护（M5/M6）：正在发送时按 Esc / 取消不关面板、不丢草稿。
    var isSending: Bool { sending }
    var isCancelled: Bool { cancelled }

    // 仅供离屏测试检查状态与派发合成事件使用。
    var testPanel: ComposePanel { panel }
    var testInstructionTextView: NSTextView { instructionTextView }
    var testContentTextView: NSTextView { contentTextView }
    var testSendButton: NSButton { sendButton }
    var testCancelButton: NSButton { cancelButton }
    var testCloseWindowButton: NSButton { closeWindowButton }
    var testMinimizeWindowButton: NSButton { minimizeWindowButton }
    var testZoomWindowButton: NSButton { zoomWindowButton }
    var testWindowControlButtons: [NSButton] { [closeWindowButton, minimizeWindowButton, zoomWindowButton] }
    var testIsZoomed: Bool { isZoomed }
    var testIsMinimized: Bool { isMinimized }
    var testInstructionScrollHeight: CGFloat {
        layoutForTesting()
        return instructionScroll.frame.height
    }
    var testInstructionScrollWidth: CGFloat {
        layoutForTesting()
        return instructionScroll.frame.width
    }
    var testContentScrollHeight: CGFloat {
        layoutForTesting()
        return contentScroll.frame.height
    }
    var testContentScrollWidth: CGFloat {
        layoutForTesting()
        return contentScroll.frame.width
    }
    var testWindowTextPreviewHeight: CGFloat {
        layoutForTesting()
        return windowTextPreviewScroll?.frame.height ?? 0
    }
    var testWindowTextPreviewWidth: CGFloat {
        layoutForTesting()
        return windowTextPreviewScroll?.frame.width ?? 0
    }
    var testScreenshotThumbView: NSImageView? { screenshotThumbView }
    var testScreenshotPreviewRow: NSView? { screenshotPreviewRow }
    var testCloseButtonFrameInPanel: CGRect {
        layoutForTesting()
        return closeWindowButton.convert(closeWindowButton.bounds, to: panel.contentView)
    }
    var testMinimizeButtonFrameInPanel: CGRect {
        layoutForTesting()
        return minimizeWindowButton.convert(minimizeWindowButton.bounds, to: panel.contentView)
    }
    var testZoomButtonFrameInPanel: CGRect {
        layoutForTesting()
        return zoomWindowButton.convert(zoomWindowButton.bounds, to: panel.contentView)
    }
    var testStatusText: String { statusLabel.stringValue }
    var testStatusVisible: Bool { !statusLabel.isHidden }
    var testStatusFrameInScreen: CGRect {
        layoutForTesting()
        return panel.convertToScreen(statusLabel.convert(statusLabel.bounds, to: nil))
    }
    var testSendButtonFrameInScreen: CGRect {
        layoutForTesting()
        return panel.convertToScreen(sendButton.convert(sendButton.bounds, to: nil))
    }
    var testCancelButtonFrameInScreen: CGRect {
        layoutForTesting()
        return panel.convertToScreen(cancelButton.convert(cancelButton.bounds, to: nil))
    }
    /// 仅离屏测试用：显式注入面板所在屏的 visibleFrame，保证底部展开回归不依赖真实显示器布局。
    var testVisibleFrameOverride: CGRect?
    var testShortcutHintText: String { shortcutHintLabel.stringValue }
    var testRoutingHintText: String { routingHintLabel.stringValue }
    var testRoutingHintFits: Bool {
        layoutForTesting()
        let font = routingHintLabel.font ?? NSFont.systemFont(ofSize: 11)
        let required = ceil((routingHintLabel.stringValue as NSString).size(withAttributes: [.font: font]).width)
        return routingHintLabel.frame.width + 0.5 >= required
    }
    var testRoutingHintLabelWidth: CGFloat {
        layoutForTesting()
        return routingHintLabel.frame.width
    }
    var testRoutingHintRequiredWidth: CGFloat {
        ceil((routingHintLabel.stringValue as NSString).size(withAttributes: [.font: routingHintLabel.font ?? NSFont.systemFont(ofSize: 11)]).width)
    }
    var testInstructionPlaceholderText: String { (instructionTextView as? PlaceholderTextView)?.placeholderText ?? "" }
    var testInstructionPlaceholderVisible: Bool { instructionTextView.string.isEmpty && !instructionTextView.hasMarkedText() }
    var testSourceNameText: String { sourceNameLabel.stringValue }
    var testSourceTitleText: String { sourceTitleLabel.stringValue }
    var testSourceNameFrameWidth: CGFloat {
        layoutForTesting()
        return sourceNameLabel.frame.width
    }
    var testSourceNameRequiredWidth: CGFloat {
        ceil((sourceNameLabel.stringValue as NSString).size(withAttributes: [.font: sourceNameLabel.font ?? NSFont.systemFont(ofSize: 13)]).width)
    }
    var testSourceTitleFrameWidth: CGFloat {
        layoutForTesting()
        return sourceTitleLabel.frame.width
    }
    var testSourceTitleRequiredWidth: CGFloat {
        ceil((sourceTitleLabel.stringValue as NSString).size(withAttributes: [.font: sourceTitleLabel.font ?? NSFont.systemFont(ofSize: 12)]).width)
    }
    var testShortcutHintFits: Bool {
        layoutForTesting()
        let font = shortcutHintLabel.font ?? NSFont.systemFont(ofSize: 10)
        let required = ceil((shortcutHintLabel.stringValue as NSString).size(withAttributes: [.font: font]).width)
        return shortcutHintLabel.frame.width + 0.5 >= required
    }
    var testShortcutHintLabelWidth: CGFloat {
        layoutForTesting()
        return shortcutHintLabel.frame.width
    }
    var testShortcutHintRequiredWidth: CGFloat {
        ceil((shortcutHintLabel.stringValue as NSString).size(withAttributes: [.font: shortcutHintLabel.font ?? NSFont.systemFont(ofSize: 10)]).width)
    }
    var testFooterInfoMaxWidth: CGFloat {
        layoutForTesting()
        return ComposePanelController.width - ComposePanelController.horizontalPadding * 2 - 146
    }
    var testStatusPreferredMaxLayoutWidth: CGFloat { statusLabel.preferredMaxLayoutWidth }
    var testHasBotPicker: Bool { ComposePanelController.containsPopUpButton(in: panel.contentView) }
    var hasActiveEscapeMonitor: Bool { keyMonitor != nil }
    var testScreenshotSectionVisible: Bool { !screenshotSection.isHidden }
    var testScreenshotPreviewVisible: Bool { !screenshotSection.isHidden && screenshotPreviewRow?.isHidden == false }
    var testRegionCaptureButtonVisible: Bool { !screenshotSection.isHidden && !regionCaptureButton.isHidden && regionCaptureButton.isEnabled }
    var testRemoveScreenshotButtonVisible: Bool { !screenshotSection.isHidden && !removeScreenshotButton.isHidden }
    var testWindowTextSectionVisible: Bool { !windowTextSection.isHidden }
    var testWindowTextPreviewText: String { windowTextPreviewTextView?.string ?? "" }
    var testWindowTextCaptionText: String { windowTextCaptionLabel.stringValue }
    var testRemoveWindowTextButton: NSButton { removeWindowTextButton }
    var testContentSectionVisible: Bool { !contentSection.isHidden }
    var testContentCaptionText: String { contentCaptionLabel.stringValue }
    var testScreenshotBadgeText: String { screenshotBadgeLabel.stringValue }
    var testRegionCaptureButton: NSButton { regionCaptureButton }
    var testRemoveScreenshotButton: NSButton { removeScreenshotButton }
    var testCurrentScreenshotURL: URL? { currentScreenshot }

    init(context: ComposeContext, sendHandler: SendHandler? = nil) {
        self.context = context
        // 面板已移除 Bot 下拉：发送按当前 Bot 列表 + 配置动态解析出的默认 Bot，
        // 让 router 把它视为自动路由基线；显式 @Bot 覆盖由 bridge/lib/router.js 解析。
        self.selectedBot = ComposePanelController.autoRouteBot(
            bots: context.bots,
            configured: context.configuredTargetBot
        )
        self.currentScreenshot = context.screenshot
        self.currentScreenshotKind = context.screenshotKind
        self.currentWindowTitle = context.windowTitle
        // 框选截图（regionSelection）绝不携带原窗口 AX 文本；无截图时也不保留上下文。
        if context.screenshot != nil,
           context.screenshotKind != .regionSelection,
           let appshot = context.appshot {
            self.currentAppshot = appshot
            self.windowTextPending = context.appshotPending
        } else {
            self.currentAppshot = nil
            self.windowTextPending = false
        }
        self.sendHandler = sendHandler ?? { request, completion in
            DispatchQueue.global(qos: .userInitiated).async {
                let outcome = Bridge.send(request)
                DispatchQueue.main.async { completion(outcome) }
            }
        }

        // 不使用 .nonactivatingPanel：accessory App 弹浮动面板时若不激活，WindowServer 会把
        // 键盘焦点留在原 App，导致用户按 Esc 根本到不了 A2Orca（关不掉）。
        // 激活仅发生在真实交互显示时，面板关闭时由 restoreApp 立即把焦点还回来源 App。
        let panel = ComposePanel(
            contentRect: NSRect(x: 0, y: 0, width: ComposePanelController.width, height: 320),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        panel.isFloatingPanel = true
        panel.becomesKeyOnlyIfNeeded = false
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.isMovableByWindowBackground = true
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        self.panel = panel

        let innerWidth = ComposePanelController.width - ComposePanelController.horizontalPadding * 2
        let previewFont = NSFont.systemFont(ofSize: 12.5)
        let preview = ComposePanelController.makeTextView(
            height: TextMetrics.height(context.text, width: innerWidth - 36, font: previewFont, maxLines: 4),
            font: previewFont
        )
        contentScroll = preview.scroll
        contentTextView = preview.textView
        let instruction = ComposePanelController.makeTextView(
            height: 78,
            font: NSFont.systemFont(ofSize: 13)
        )
        instruction.textView.placeholderText = Self.instructionPlaceholder
        instructionScroll = instruction.scroll
        instructionTextView = instruction.textView
        contentScrollHeightConstraint = preview.heightConstraint
        instructionScrollHeightConstraint = instruction.heightConstraint

        super.init()
        panel.escTarget = self
        panel.delegate = self
        contentTextView.string = context.text
        instructionTextView.string = context.initialInstruction
        // 先把初显 notice 写入 statusLabel，让 buildUI 计算 fittingSize 时就把提示行/多行高度算进去；
        // 随后 refitPanelSize 再按完整尺寸与当前屏 visibleFrame 确保初始布局不越界。
        if let notice = context.notice, !notice.isEmpty {
            statusLabel.stringValue = notice
            statusLabel.textColor = .systemOrange
            statusLabel.isHidden = false
        } else {
            statusLabel.isHidden = true
        }
        buildUI()
        contentTextView.delegate = self
        instructionTextView.delegate = self
        refreshWindowTextPreview(refit: false)
        refitPanelSize()
        startVisionEnrichmentIfNeeded()
    }

    deinit {
        removeEscapeMonitor()
    }

    // MARK: 界面

    private static func containsPopUpButton(in view: NSView?) -> Bool {
        guard let view else { return false }
        if view is NSPopUpButton { return true }
        return view.subviews.contains { containsPopUpButton(in: $0) }
    }

    private func styleCard(_ stack: NSStackView) {
        stack.wantsLayer = true
        stack.layer?.cornerRadius = 8
        stack.layer?.backgroundColor = NSColor.controlBackgroundColor.withAlphaComponent(0.55).cgColor
        stack.layer?.borderWidth = 1
        stack.layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.55).cgColor
        stack.edgeInsets = NSEdgeInsets(top: 8, left: 10, bottom: 8, right: 10)
    }

    private func updateWindowTitleLabel() {
        let title = currentWindowTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        sourceTitleLabel.stringValue = title.isEmpty ? "" : "· \(title)"
        sourceTitleLabel.isHidden = title.isEmpty
    }

    private func makeFixedWidthConstraint(_ view: NSView, offset: CGFloat = 0) -> NSLayoutConstraint {
        let inner = ComposePanelController.width - ComposePanelController.horizontalPadding * 2
        let constraint = view.widthAnchor.constraint(equalToConstant: inner + offset)
        constraint.isActive = true
        widthEqualityConstraints.append((constraint, offset))
        return constraint
    }

    private func updateWindowControlState() {
        closeWindowButton.isEnabled = !sending
        minimizeWindowButton.isEnabled = !sending
        zoomWindowButton.isEnabled = !sending
        closeWindowButton.toolTip = ComposePanelController.windowControlToolTip(kind: .close, isZoomed: isZoomed, isSending: sending)
        minimizeWindowButton.toolTip = ComposePanelController.windowControlToolTip(kind: .minimize, isZoomed: isZoomed, isSending: sending)
        zoomWindowButton.toolTip = ComposePanelController.windowControlToolTip(kind: .zoom, isZoomed: isZoomed, isSending: sending)
        zoomWindowButton.isZoomedState = isZoomed
        closeWindowButton.setAccessibilityLabel(ComposePanelController.windowControlLabel(kind: .close, isZoomed: isZoomed))
        minimizeWindowButton.setAccessibilityLabel(ComposePanelController.windowControlLabel(kind: .minimize, isZoomed: isZoomed))
        zoomWindowButton.setAccessibilityLabel(ComposePanelController.windowControlLabel(kind: .zoom, isZoomed: isZoomed))
        closeWindowButton.setAccessibilityHelp(closeWindowButton.toolTip)
        minimizeWindowButton.setAccessibilityHelp(minimizeWindowButton.toolTip)
        zoomWindowButton.setAccessibilityHelp(zoomWindowButton.toolTip)
        closeWindowButton.needsDisplay = true
        minimizeWindowButton.needsDisplay = true
        zoomWindowButton.needsDisplay = true
    }

    private func updateContentCardPresentation() {
        let hasText = !contentTextView.string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let emphasized = currentScreenshot != nil && hasText
        contentCaptionLabel.stringValue = emphasized ? "选中内容 · 重点强调" : "选中文字"
        contentCaptionLabel.font = NSFont.systemFont(ofSize: 11, weight: emphasized ? .semibold : .regular)
        contentCaptionLabel.textColor = emphasized ? .controlAccentColor : .secondaryLabelColor
        contentSection.isHidden = !hasText
    }

    private func buildUI() {
        let effect = effectView
        effect.material = .popover
        effect.blendingMode = .behindWindow
        effect.state = .active
        effect.wantsLayer = true
        effect.layer?.cornerRadius = 14
        effect.layer?.masksToBounds = true
        effect.layer?.borderWidth = 1
        effect.layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.35).cgColor

        let innerWidth = ComposePanelController.width - ComposePanelController.horizontalPadding * 2

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false
        stackView = stack
        effect.addSubview(stack)

        // 顶部：窗口控制按钮（关闭 / 最小化 / 最大化·还原）+ 来源 App 图标 + 名称 + 可选窗口标题
        closeWindowButton.target = self
        closeWindowButton.action = #selector(closeWindowClicked)
        minimizeWindowButton.target = self
        minimizeWindowButton.action = #selector(minimizeWindowClicked)
        zoomWindowButton.target = self
        zoomWindowButton.action = #selector(zoomWindowClicked)
        updateWindowControlState()
        let windowControls = NSStackView(views: [closeWindowButton, minimizeWindowButton, zoomWindowButton])
        windowControls.orientation = .horizontal
        windowControls.spacing = 4
        windowControls.alignment = .centerY
        windowControls.translatesAutoresizingMaskIntoConstraints = false

        let icon = NSImageView()
        if let appIcon = context.sourceAppIcon {
            icon.image = appIcon
        } else if let fallback = NSImage(systemSymbolName: "app.fill", accessibilityDescription: nil) {
            icon.image = fallback
            icon.contentTintColor = .secondaryLabelColor
        }
        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.widthAnchor.constraint(equalToConstant: 18).isActive = true
        icon.heightAnchor.constraint(equalToConstant: 18).isActive = true

        sourceNameLabel.stringValue = context.sourceAppName.isEmpty ? "未知来源 App" : context.sourceAppName
        sourceNameLabel.font = NSFont.systemFont(ofSize: 13, weight: .semibold)
        sourceNameLabel.textColor = .labelColor
        sourceNameLabel.lineBreakMode = .byTruncatingTail
        // 来源 App 名优先保留，超长窗口标题先截断。
        sourceNameLabel.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)

        sourceTitleLabel.font = NSFont.systemFont(ofSize: 12, weight: .regular)
        sourceTitleLabel.textColor = .secondaryLabelColor
        sourceTitleLabel.lineBreakMode = .byTruncatingTail
        sourceTitleLabel.setContentHuggingPriority(.init(1), for: .horizontal)
        sourceTitleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        updateWindowTitleLabel()

        let header = NSStackView(views: [windowControls, icon, sourceNameLabel, sourceTitleLabel])
        header.orientation = .horizontal
        header.spacing = 7
        header.alignment = .centerY
        header.translatesAutoresizingMaskIntoConstraints = false
        let headerLimit = header.widthAnchor.constraint(lessThanOrEqualToConstant: innerWidth)
        headerLimit.isActive = true
        headerWidthConstraint = headerLimit
        stack.addArrangedSubview(header)

        // 截图上下文卡片（仅在有截图或框选取消返回保留「未附截图」条时出现）
        screenshotSection.orientation = .vertical
        screenshotSection.alignment = .leading
        screenshotSection.spacing = 6
        screenshotSection.translatesAutoresizingMaskIntoConstraints = false
        styleCard(screenshotSection)

        screenshotBadgeLabel.font = NSFont.systemFont(ofSize: 11, weight: .medium)
        screenshotBadgeLabel.textColor = .secondaryLabelColor
        screenshotBadgeLabel.lineBreakMode = .byTruncatingTail
        screenshotBadgeLabel.stringValue = ComposePanelController.screenshotBadgeText(
            kind: currentScreenshotKind,
            sourceAppName: context.sourceAppName,
            appshot: windowTextPending ? nil : currentAppshot,
            hasScreenshot: currentScreenshot != nil
        )
        screenshotBadgeLabel.setContentHuggingPriority(.init(1), for: .horizontal)
        screenshotBadgeLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        regionCaptureButton.target = self
        regionCaptureButton.action = #selector(regionCaptureClicked)
        regionCaptureButton.bezelStyle = .rounded
        regionCaptureButton.controlSize = .small
        regionCaptureButton.font = NSFont.systemFont(ofSize: 10.5)
        updateRegionCaptureButtonToolTip()

        removeScreenshotButton.target = self
        removeScreenshotButton.action = #selector(removeScreenshotClicked)
        removeScreenshotButton.bezelStyle = .rounded
        removeScreenshotButton.controlSize = .small
        removeScreenshotButton.font = NSFont.systemFont(ofSize: 11, weight: .semibold)
        removeScreenshotButton.toolTip = "移除本次附带的截图"

        let shotSpacer = NSView()
        shotSpacer.setContentHuggingPriority(.init(1), for: .horizontal)
        shotSpacer.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        let shotHeader = NSStackView(views: [screenshotBadgeLabel, shotSpacer, regionCaptureButton, removeScreenshotButton])
        shotHeader.orientation = .horizontal
        shotHeader.spacing = 6
        shotHeader.alignment = .centerY
        shotHeader.translatesAutoresizingMaskIntoConstraints = false
        _ = makeFixedWidthConstraint(shotHeader, offset: -20)
        screenshotSection.addArrangedSubview(shotHeader)

        if let screenshot = currentScreenshot {
            installOrUpdateScreenshotPreview(for: screenshot)
        } else if context.keepScreenshotHeaderWhenEmpty {
            screenshotBadgeLabel.stringValue = "未附截图"
            removeScreenshotButton.isHidden = true
            screenshotSection.isHidden = false
        } else {
            screenshotSection.isHidden = true
        }
        _ = makeFixedWidthConstraint(screenshotSection, offset: 0)
        stack.addArrangedSubview(screenshotSection)

        // 窗口文字预览卡片：展示本次将附带的窗口文字，可一键移除（只发截图）。
        windowTextSection.orientation = .vertical
        windowTextSection.alignment = .leading
        windowTextSection.spacing = 4
        windowTextSection.translatesAutoresizingMaskIntoConstraints = false
        styleCard(windowTextSection)
        windowTextCaptionLabel.font = NSFont.systemFont(ofSize: 11, weight: .semibold)
        windowTextCaptionLabel.textColor = .secondaryLabelColor
        windowTextCaptionLabel.lineBreakMode = .byTruncatingTail
        windowTextCaptionLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        removeWindowTextButton.bezelStyle = .rounded
        removeWindowTextButton.controlSize = .small
        removeWindowTextButton.font = NSFont.systemFont(ofSize: 10.5)
        removeWindowTextButton.target = self
        removeWindowTextButton.action = #selector(removeWindowTextClicked)
        removeWindowTextButton.toolTip = "移除本次附带的窗口文字，只发送窗口截图"
        let windowTextSpacer = NSView()
        windowTextSpacer.setContentHuggingPriority(.init(1), for: .horizontal)
        windowTextSpacer.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        let windowTextHeader = NSStackView(views: [windowTextCaptionLabel, windowTextSpacer, removeWindowTextButton])
        windowTextHeader.orientation = .horizontal
        windowTextHeader.spacing = 6
        windowTextHeader.alignment = .centerY
        windowTextHeader.translatesAutoresizingMaskIntoConstraints = false
        _ = makeFixedWidthConstraint(windowTextHeader, offset: -20)
        windowTextSection.addArrangedSubview(windowTextHeader)
        let windowPreview = ComposePanelController.makeTextView(
            height: 72,
            font: NSFont.systemFont(ofSize: 11.5)
        )
        windowPreview.textView.isEditable = false
        windowPreview.textView.isSelectable = true
        _ = makeFixedWidthConstraint(windowPreview.scroll, offset: -20)
        windowTextPreviewScroll = windowPreview.scroll
        windowTextPreviewTextView = windowPreview.textView
        windowTextPreviewHeightConstraint = windowPreview.heightConstraint
        windowTextSection.addArrangedSubview(windowPreview.scroll)
        _ = makeFixedWidthConstraint(windowTextSection, offset: 0)
        windowTextSection.isHidden = true
        stack.addArrangedSubview(windowTextSection)

        // 选中文字卡片：有选字时才出现（有截图且有选字时标为「重点强调」）
        contentSection.orientation = .vertical
        contentSection.alignment = .leading
        contentSection.spacing = 4
        contentSection.translatesAutoresizingMaskIntoConstraints = false
        styleCard(contentSection)
        contentSection.addArrangedSubview(contentCaptionLabel)
        contentSection.addArrangedSubview(contentScroll)
        _ = makeFixedWidthConstraint(contentScroll, offset: -20)
        _ = makeFixedWidthConstraint(contentSection, offset: 0)
        updateContentCardPresentation()
        stack.addArrangedSubview(contentSection)

        // 主指令输入框（自动聚焦，空态显示占位提示）
        _ = makeFixedWidthConstraint(instructionScroll, offset: 0)
        instructionScroll.layer?.cornerRadius = 8
        instructionScroll.layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.75).cgColor
        if let placeholderView = instructionTextView as? PlaceholderTextView {
            placeholderView.placeholderText = Self.instructionPlaceholder
        }

        routingHintLabel.stringValue = Self.routingHintText
        routingHintLabel.font = NSFont.systemFont(ofSize: 11, weight: .regular)
        routingHintLabel.textColor = NSColor.secondaryLabelColor.withAlphaComponent(0.85)
        routingHintLabel.lineBreakMode = .byTruncatingTail
        routingHintLabel.toolTip = Self.routingHintText
        routingHintLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let instructionSection = NSStackView(views: [instructionScroll, routingHintLabel])
        instructionSection.orientation = .vertical
        instructionSection.alignment = .leading
        instructionSection.spacing = 6
        instructionSection.translatesAutoresizingMaskIntoConstraints = false
        _ = makeFixedWidthConstraint(instructionSection, offset: 0)
        stack.addArrangedSubview(instructionSection)

        sendButton.target = self
        sendButton.action = #selector(sendNow)
        sendButton.bezelStyle = .rounded
        sendButton.controlSize = .regular
        sendButton.font = NSFont.systemFont(ofSize: 13, weight: .medium)
        sendButton.bezelColor = .controlAccentColor
        sendButton.contentTintColor = .white
        // 不设 keyEquivalent = "\r"：避免 ⇧Enter 或 IME 组字态下回车落入 super.performKeyEquivalent 被按钮劫持误发；
        // 所有 Return/Enter（含非文本焦点 Enter 与 ⌘Enter）均由 ComposePanel.performKeyEquivalent + doCommandBy 精确路由。
        sendButton.toolTip = Self.sendButtonToolTip()
        sendButton.translatesAutoresizingMaskIntoConstraints = false
        sendButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 68).isActive = true

        cancelButton.target = self
        cancelButton.action = #selector(cancelClicked)
        cancelButton.bezelStyle = .rounded
        cancelButton.controlSize = .regular
        cancelButton.font = NSFont.systemFont(ofSize: 13)
        cancelButton.translatesAutoresizingMaskIntoConstraints = false
        cancelButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 54).isActive = true
        // 不设 keyEquivalent = "\u{1b}"：Esc 统一走含 IME 组字保护与发送中保护的闭环，
        // 避免按钮在 super.performKeyEquivalent 里绕过 hasMarkedText() 检查直接关面板。

        // 底部：状态（仅错误/提示/发送中时显示）+ 取消 / 发送；快捷键提示独立占一行整宽
        let footerButtonsReserve: CGFloat = 146
        let footerInfoMaxWidth = innerWidth - footerButtonsReserve
        statusLabel.font = NSFont.systemFont(ofSize: 11.5)
        statusLabel.lineBreakMode = .byWordWrapping
        statusLabel.maximumNumberOfLines = 3
        statusLabel.preferredMaxLayoutWidth = footerInfoMaxWidth
        statusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        shortcutHintLabel.stringValue = Self.shortcutHintText()
        shortcutHintLabel.font = NSFont.systemFont(ofSize: 10)
        shortcutHintLabel.textColor = NSColor.secondaryLabelColor.withAlphaComponent(0.75)
        shortcutHintLabel.lineBreakMode = .byTruncatingTail
        shortcutHintLabel.maximumNumberOfLines = 1
        shortcutHintLabel.preferredMaxLayoutWidth = innerWidth
        shortcutHintLabel.toolTip = Self.shortcutHintText()
        shortcutHintLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let footerInfo = NSStackView(views: [statusLabel])
        footerInfo.orientation = .vertical
        footerInfo.alignment = .leading
        footerInfo.spacing = 3
        footerInfo.translatesAutoresizingMaskIntoConstraints = false
        let footerInfoLimit = footerInfo.widthAnchor.constraint(lessThanOrEqualToConstant: footerInfoMaxWidth)
        footerInfoLimit.isActive = true
        footerInfoWidthConstraint = footerInfoLimit

        let footerSpacer = NSView()
        footerSpacer.setContentHuggingPriority(.init(1), for: .horizontal)
        footerSpacer.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        let footerRow = NSStackView(views: [footerInfo, footerSpacer, cancelButton, sendButton])
        footerRow.orientation = .horizontal
        footerRow.spacing = 6
        footerRow.alignment = .centerY
        footerRow.translatesAutoresizingMaskIntoConstraints = false
        _ = makeFixedWidthConstraint(footerRow, offset: 0)

        // 快捷键提示独立占一行整宽，460pt 最小宽度下也不会被按钮挤压截断。
        _ = makeFixedWidthConstraint(shortcutHintLabel, offset: 0)
        let footerContainer = NSStackView(views: [footerRow, shortcutHintLabel])
        footerContainer.orientation = .vertical
        footerContainer.alignment = .leading
        footerContainer.spacing = 3
        footerContainer.translatesAutoresizingMaskIntoConstraints = false
        _ = makeFixedWidthConstraint(footerContainer, offset: 0)
        stack.addArrangedSubview(footerContainer)

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: effect.leadingAnchor, constant: ComposePanelController.horizontalPadding),
            stack.trailingAnchor.constraint(equalTo: effect.trailingAnchor, constant: -ComposePanelController.horizontalPadding),
            stack.topAnchor.constraint(equalTo: effect.topAnchor, constant: ComposePanelController.horizontalPadding),
            stack.bottomAnchor.constraint(equalTo: effect.bottomAnchor, constant: -ComposePanelController.horizontalPadding),
        ])
        stackWidthCapConstraints = stack.arrangedSubviews.map { view in
            let constraint = view.widthAnchor.constraint(lessThanOrEqualToConstant: innerWidth)
            constraint.isActive = true
            return constraint
        }

        panel.contentView = effect
        panel.initialFirstResponder = instructionTextView
        updateWindowControlState()
        effect.layoutSubtreeIfNeeded()
        panel.setContentSize(effect.fittingSize)
    }

    /// 面板截图 badge：有 AX 文本加「含窗口文字」，降级显示短标，框选/无截图不加。
    static func screenshotBadgeText(
        kind: AppShotKind,
        sourceAppName: String,
        appshot: AppShotContext?,
        hasScreenshot: Bool
    ) -> String {
        guard hasScreenshot else { return "未附截图" }
        let base = kind.badgeText(sourceAppName: sourceAppName)
        guard let appshot, kind != .regionSelection else { return base }
        let hasText = !appshot.axText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if hasText {
            let label = windowTextSourceLabel(appshot.windowTextSource)
            return label == "AX" ? "\(base) · 含窗口文字" : "\(base) · 含窗口文字（\(label)）"
        }
        if appshot.axStatus == .ok {
            return "\(base) · 无窗口文字 · 空"
        }
        if let hint = appshot.axStatus.degradedBadgeHint {
            return "\(base) · \(hint)"
        }
        return base
    }

    /// 窗口文字来源短标签（面板 caption / badge 与消息标题共用同一套命名）。
    static func windowTextSourceLabel(_ source: String) -> String {
        switch source.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "", "ax":
            return "AX"
        case "ax+ocr":
            return "AX + OCR"
        case "ocr":
            return "截图 OCR"
        case "ax+vision":
            return "AX + 视觉模型"
        case "ocr+vision":
            return "截图 OCR + 视觉模型"
        case "ax+ocr+vision":
            return "AX + OCR + 视觉模型"
        case "vision":
            return "视觉模型"
        default:
            return source
        }
    }

    static func windowTextCaption(appshot: AppShotContext?) -> String {
        guard let appshot else { return "" }
        let text = appshot.axText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return "" }
        return "窗口文字 · \(windowTextSourceLabel(appshot.windowTextSource)) · \(text.count) 字"
    }

    private func refreshWindowTextPreview(refit: Bool = true) {
        let hasScreenshot = currentScreenshot != nil && currentScreenshotKind != .regionSelection
        let text = currentAppshot?.axText.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let hasText = hasScreenshot && !windowTextPending && !text.isEmpty
        windowTextSection.isHidden = !hasText
        if hasText, let appshot = currentAppshot {
            windowTextCaptionLabel.stringValue = ComposePanelController.windowTextCaption(appshot: appshot)
            windowTextPreviewTextView?.string = appshot.axText
        } else {
            windowTextCaptionLabel.stringValue = ""
            windowTextPreviewTextView?.string = ""
        }
        screenshotBadgeLabel.stringValue = ComposePanelController.screenshotBadgeText(
            kind: currentScreenshotKind,
            sourceAppName: context.sourceAppName,
            appshot: windowTextPending ? nil : currentAppshot,
            hasScreenshot: currentScreenshot != nil
        )
        if refit { refitPanelSize() }
    }

    private func startVisionEnrichmentIfNeeded() {
        guard let url = currentScreenshot, currentScreenshotKind != .regionSelection,
              !windowTextPending,
              let appshot = currentAppshot else { return }
        let text = appshot.axText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !appshot.windowTextSource.contains("vision") else { return }
        let enricher = context.visionEnricher
        guard enricher != nil || Settings.useVisionWindowText else { return }
        visionGeneration &+= 1
        let generation = visionGeneration
        let baseText = appshot.axText
        let baseSource = appshot.windowTextSource
        let baseShot = url
        let run: (URL, TimeInterval, @escaping (WindowVisionResult) -> Void) -> Void = { imageURL, timeout, completion in
            if let enricher {
                enricher(imageURL, timeout, completion)
            } else {
                WindowVisionClient.recognizeAsync(imageURL: imageURL, timeout: timeout, completion: completion)
            }
        }
        run(url, WindowVisionClient.defaultTimeout) { [weak self] result in
            DispatchQueue.main.async {
                guard let self, self.visionGeneration == generation,
                      !self.contextFrozenForSend, !self.cancelled,
                      self.currentScreenshot == baseShot,
                      let current = self.currentAppshot,
                      current.axText == baseText, current.windowTextSource == baseSource,
                      !result.text.isEmpty else { return }
                let merged = WindowTextMerger.appendSupplement(
                    baseText: baseText,
                    baseSource: baseSource,
                    supplementText: result.text,
                    label: "视觉模型补充",
                    token: "vision"
                )
                guard merged.addedLineCount > 0 else { return }
                var updated = current
                updated.axText = merged.text
                updated.windowTextSource = merged.source
                self.currentAppshot = updated
                self.refreshWindowTextPreview(refit: true)
            }
        }
    }

    private static func makeTextView(height: CGFloat, font: NSFont) -> (scroll: NSScrollView, textView: PlaceholderTextView, heightConstraint: NSLayoutConstraint) {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        scroll.drawsBackground = true
        scroll.backgroundColor = NSColor.textBackgroundColor.withAlphaComponent(0.45)
        scroll.wantsLayer = true
        scroll.layer?.cornerRadius = 7
        scroll.layer?.borderWidth = 1
        scroll.layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.8).cgColor
        scroll.translatesAutoresizingMaskIntoConstraints = false
        let heightConstraint = scroll.heightAnchor.constraint(equalToConstant: max(44, height))
        heightConstraint.isActive = true

        let textView = PlaceholderTextView()
        textView.isRichText = false
        textView.isEditable = true
        textView.isSelectable = true
        textView.allowsUndo = true
        textView.drawsBackground = false
        textView.font = font
        textView.textColor = .labelColor
        textView.textContainerInset = NSSize(width: 4, height: 4)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.minSize = NSSize(width: 0, height: 0)
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.textContainer?.widthTracksTextView = true
        textView.textContainer?.containerSize = NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude)
        scroll.documentView = textView
        return (scroll, textView, heightConstraint)
    }

    // MARK: 显示

    func show(near point: CGPoint) {
        panel.layoutIfNeeded()
        let size = panel.frame.size
        let screens = NSScreen.screens
        let screen = ScreenGeometry.screenContaining(point: point, in: screens) ?? NSScreen.main
        let visible = screen?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        let origin = ScreenGeometry.panelOrigin(near: point, panelSize: size, visibleFrame: visible)
        panel.setFrameOrigin(origin)

        needsInitialInstructionFocus = true
        AppActivation.activateCurrentApp()
        panel.makeKeyAndOrderFront(nil)
        panel.orderFrontRegardless()
        // 立即把焦点先放进指令输入框（光标落末尾），同时保留 needsInitialInstructionFocus=true，
        // 待 WindowServer 完成跨应用激活触发 windowDidBecomeKey 与下一轮主线程 runloop 时再次兜底确认。
        placeCursorInInstructionInput()
        DispatchQueue.main.async { [weak self] in
            guard let self, self.panel.isVisible else { return }
            self.focusInstructionInputIfNeeded()
        }
        installEscapeMonitor()
    }

    /// 仅供离屏测试使用：不激活 App、不上屏、不调 orderFront，仅把面板摆到离屏坐标并设好 firstResponder。
    /// `installMonitor: true` 用于单测真实验证 local Esc monitor 拦截与卸载。
    func prepareOffscreenForTesting(origin: CGPoint = CGPoint(x: -10000, y: -10000), installMonitor: Bool = false) {
        panel.layoutIfNeeded()
        panel.setFrameOrigin(origin)
        needsInitialInstructionFocus = true
        placeCursorInInstructionInput()
        if installMonitor {
            installEscapeMonitor(offscreen: true)
        }
    }

    /// 关掉并从 NSApp 的窗口列表里摘掉，别让每次派活都留下一个空窗口对象。
    func close() {
        isMinimized = false
        removeEscapeMonitor()
        panel.close()
    }

    // MARK: 窗口按钮：关闭 / 最小化 / 最大化·还原

    /// 关闭按钮与 Esc/取消同语义：发送中返回 .blockedWhileSending 并提示，正常关闭走 cancel() 清理与焦点归还路径。
    @discardableResult
    func requestWindowClose() -> EscAction {
        if sending {
            showSendingEscapeNotice()
            return .blockedWhileSending
        }
        cancel()
        return .closePanel
    }

    /// 收起面板但保留草稿与截图。accessory App（默认无 Dock 图标）无法依赖系统最小化到 Dock 再恢复，
    /// 这里用显式的可恢复收起态（orderOut + isMinimized），由 AppDelegate 从菜单栏/唤起快捷键/Orca 插件再次唤起时还原。
    @discardableResult
    func minimize(activate: Bool = true) -> Bool {
        if sending {
            showSendingEscapeNotice()
            return false
        }
        guard !cancelled else { return false }
        if isMinimized { return true }
        isMinimized = true
        removeEscapeMonitor()
        panel.orderOut(nil)
        updateWindowControlState()
        if activate && !AppProcessGuard.isProhibited {
            delegate?.composePanelDidMinimize(self)
        }
        return true
    }

    /// 从收起态恢复：重新夹进当前屏 visibleFrame，保持原缩放态/草稿，并可在真实运行时重新激活、聚焦指令框、装回 Esc 监听。
    @discardableResult
    func restoreFromMinimize(activate: Bool = true) -> Bool {
        guard isMinimized, !cancelled else { return false }
        isMinimized = false
        if panel.isMiniaturized { panel.deminiaturize(nil) }
        panel.isMovableByWindowBackground = !isZoomed
        panel.isMovable = !isZoomed
        let visible = zoomVisibleFrame()
        if isZoomed {
            let target = ComposePanelController.zoomedFrame(in: visible)
            layoutForZoomedFrame(target.size)
            panel.setFrame(target, display: false)
        } else {
            let defaultInner = ComposePanelController.width - ComposePanelController.horizontalPadding * 2
            applyWidthConstraints(forPanelWidth: ComposePanelController.width)
            resetBaseScrollHeights(zoomed: false, innerWidth: defaultInner)
            effectView.layoutSubtreeIfNeeded()
            let fitted = effectView.fittingSize
            if fitted.height >= 120 {
                let newSize = CGSize(width: ComposePanelController.width, height: fitted.height)
                panel.setContentSize(newSize)
                let referenceFrame = normalFrameBeforeZoom ?? panel.frame
                let origin = ScreenGeometry.panelRefitOrigin(
                    currentFrame: referenceFrame,
                    newSize: newSize,
                    visibleFrame: visible,
                    margin: 8
                )
                panel.setFrameOrigin(origin)
            } else {
                let origin = ScreenGeometry.panelRefitOrigin(
                    currentFrame: panel.frame,
                    newSize: panel.frame.size,
                    visibleFrame: visible,
                    margin: 8
                )
                panel.setFrameOrigin(origin)
            }
        }
        panel.layoutIfNeeded()
        effectView.layoutSubtreeIfNeeded()
        updateWindowControlState()
        if activate {
            needsInitialInstructionFocus = true
            if !AppProcessGuard.isProhibited {
                AppActivation.activateCurrentApp()
                panel.makeKeyAndOrderFront(nil)
                panel.orderFrontRegardless()
            }
            placeCursorInInstructionInput()
            if !AppProcessGuard.isProhibited {
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.panel.isVisible, !self.isMinimized else { return }
                    self.focusInstructionInputIfNeeded()
                }
            }
            installEscapeMonitor()
        }
        return true
    }

    /// 复用同一面板回收框选截图：替换截图并清掉原窗口上下文，保留草稿、缩放态与面板身份。
    func applyRegionCaptureScreenshot(_ url: URL) {
        let old = currentScreenshot
        currentScreenshot = url
        currentScreenshotKind = .regionSelection
        currentWindowTitle = ""
        currentAppshot = nil
        windowTextPending = false
        windowTextDismissed = true
        removedScreenshot = false
        visionGeneration &+= 1
        installOrUpdateScreenshotPreview(for: url)
        updateWindowTitleLabel()
        refreshWindowTextPreview(refit: false)
        updateRegionCaptureButtonToolTip()
        updateContentCardPresentation()
        if !isMinimized { refitPanelSize() }
        if old != url { Screenshot.remove(old) }
    }

    /// 框选返回时更新提示行；nil 清空旧状态，保持与新建面板返回一致。
    func showRegionCaptureNotice(_ notice: String?) {
        if let notice, !notice.isEmpty {
            setNotice(notice)
        } else {
            statusLabel.stringValue = ""
            statusLabel.textColor = .secondaryLabelColor
            statusLabel.isHidden = true
            if !isMinimized { refitPanelSize() }
        }
    }

    private func installOrUpdateScreenshotPreview(for screenshot: URL) {
        let image = NSImage(contentsOf: screenshot)
        let rawSize = image?.size ?? CGSize(width: 16, height: 9)
        let imageSize = rawSize.width > 0 && rawSize.height > 0 ? rawSize : CGSize(width: 16, height: 9)
        screenshotImageSize = imageSize
        let maxWidth: CGFloat = 112
        let maxHeight: CGFloat = 64
        let scale = min(maxWidth / imageSize.width, maxHeight / imageSize.height)
        let thumbWidthValue = max(40, (imageSize.width * scale).rounded())
        let thumbHeightValue = max(24, (imageSize.height * scale).rounded())

        if let thumb = screenshotThumbView,
           let thumbWidth = screenshotThumbWidthConstraint,
           let thumbHeight = screenshotThumbHeightConstraint,
           let row = screenshotPreviewRow {
            thumb.image = image
            thumbWidth.constant = thumbWidthValue
            thumbHeight.constant = thumbHeightValue
            thumb.needsDisplay = true
            screenshotFileLabel?.stringValue = screenshot.lastPathComponent
            row.isHidden = false
        } else {
            let thumb = NSImageView()
            thumb.image = image
            thumb.imageScaling = .scaleProportionallyUpOrDown
            thumb.wantsLayer = true
            thumb.layer?.cornerRadius = 5
            thumb.layer?.borderWidth = 1
            thumb.layer?.borderColor = NSColor.separatorColor.cgColor
            thumb.translatesAutoresizingMaskIntoConstraints = false
            let thumbWidth = thumb.widthAnchor.constraint(equalToConstant: thumbWidthValue)
            let thumbHeight = thumb.heightAnchor.constraint(equalToConstant: thumbHeightValue)
            thumbWidth.isActive = true
            thumbHeight.isActive = true
            screenshotThumbView = thumb
            screenshotThumbWidthConstraint = thumbWidth
            screenshotThumbHeightConstraint = thumbHeight

            let fileLabel = NSTextField(labelWithString: screenshot.lastPathComponent)
            fileLabel.font = NSFont.monospacedSystemFont(ofSize: 10.5, weight: .regular)
            fileLabel.textColor = .secondaryLabelColor
            fileLabel.lineBreakMode = .byTruncatingMiddle
            fileLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            screenshotFileLabel = fileLabel

            let shotRow = NSStackView(views: [thumb, fileLabel])
            shotRow.orientation = .horizontal
            shotRow.spacing = 10
            shotRow.alignment = .centerY
            shotRow.translatesAutoresizingMaskIntoConstraints = false
            _ = makeFixedWidthConstraint(shotRow, offset: -20)
            screenshotPreviewRow = shotRow
            let insertIndex = min(1, screenshotSection.arrangedSubviews.count)
            screenshotSection.insertArrangedSubview(shotRow, at: insertIndex)
        }
        screenshotPreviewRow?.isHidden = false
        screenshotSection.isHidden = false
        removeScreenshotButton.isHidden = false
    }

    /// 最大化到当前屏 visibleFrame（留 12pt 边距）或还原为默认 460 宽自适应高度。
    @discardableResult
    func toggleZoom() -> Bool {
        if sending {
            showSendingEscapeNotice()
            return false
        }
        guard !cancelled, !isMinimized else { return false }
        if isZoomed {
            exitZoomedMode()
        } else {
            enterZoomedMode()
        }
        updateWindowControlState()
        return true
    }

    private func zoomVisibleFrame() -> CGRect {
        if let override = testVisibleFrameOverride { return override }
        if let screen = ScreenGeometry.screenContaining(rect: panel.frame, in: NSScreen.screens) {
            return screen.visibleFrame
        }
        if let screen = ScreenGeometry.screenContaining(point: NSEvent.mouseLocation, in: NSScreen.screens) {
            return screen.visibleFrame
        }
        if let screen = NSScreen.main { return screen.visibleFrame }
        if let screen = NSScreen.screens.first { return screen.visibleFrame }
        return CGRect(x: 0, y: 0, width: 1440, height: 900)
    }

    private func applyWidthConstraints(forPanelWidth width: CGFloat) {
        let inner = max(1, width - ComposePanelController.horizontalPadding * 2)
        for item in widthEqualityConstraints {
            item.constraint.constant = max(1, inner + item.offset)
        }
        for constraint in stackWidthCapConstraints {
            constraint.constant = inner
        }
        headerWidthConstraint?.constant = inner
        let footerInfoMaxWidth = max(80, inner - 146)
        footerInfoWidthConstraint?.constant = footerInfoMaxWidth
        statusLabel.preferredMaxLayoutWidth = footerInfoMaxWidth
        shortcutHintLabel.preferredMaxLayoutWidth = inner
    }

    private func updateScreenshotThumb(zoomed: Bool, cardInnerWidth: CGFloat) {
        guard let thumb = screenshotThumbView,
              let widthConstraint = screenshotThumbWidthConstraint,
              let heightConstraint = screenshotThumbHeightConstraint else { return }
        let size = screenshotImageSize.width > 0 && screenshotImageSize.height > 0
            ? screenshotImageSize
            : CGSize(width: 16, height: 9)
        let maxWidth: CGFloat = zoomed ? min(max(240, cardInnerWidth * 0.42), 520) : 112
        let maxHeight: CGFloat = zoomed ? 220 : 64
        let scale = min(maxWidth / size.width, maxHeight / size.height)
        let minWidth: CGFloat = zoomed ? 64 : 40
        let minHeight: CGFloat = zoomed ? 48 : 24
        widthConstraint.constant = max(minWidth, (size.width * scale).rounded())
        heightConstraint.constant = max(minHeight, (size.height * scale).rounded())
        thumb.needsDisplay = true
    }

    private func resetBaseScrollHeights(zoomed: Bool, innerWidth: CGFloat) {
        let cardInnerWidth = max(1, innerWidth - 20)
        let contentWidth = max(1, cardInnerWidth - 16)
        contentScrollHeightConstraint?.constant = max(
            44,
            TextMetrics.height(contentTextView.string, width: contentWidth, font: previewFont, maxLines: 4)
        )
        instructionScrollHeightConstraint?.constant = 78
        windowTextPreviewHeightConstraint?.constant = 72
        updateScreenshotThumb(zoomed: zoomed, cardInnerWidth: cardInnerWidth)
    }

    private func allocateFlexibleHeights(extra: CGFloat) {
        var flex: [(constraint: NSLayoutConstraint, weight: CGFloat)] = []
        if let c = instructionScrollHeightConstraint { flex.append((c, 3)) }
        if !windowTextSection.isHidden, let c = windowTextPreviewHeightConstraint { flex.append((c, 2.5)) }
        if !contentSection.isHidden, let c = contentScrollHeightConstraint { flex.append((c, 2.5)) }
        guard !flex.isEmpty else { return }
        if extra >= 0 {
            let totalWeight = flex.reduce(CGFloat(0)) { $0 + $1.weight }
            var remaining = extra
            for (index, item) in flex.enumerated() {
                let share = index == flex.count - 1 ? remaining : extra * item.weight / totalWeight
                item.constraint.constant += share
                remaining -= share
            }
        } else {
            var deficit = -extra
            for item in flex.reversed() {
                let minimumHeight: CGFloat = 44
                let reducible = max(0, item.constraint.constant - minimumHeight)
                let cut = min(reducible, deficit)
                item.constraint.constant -= cut
                deficit -= cut
                if deficit <= 0.01 { break }
            }
        }
    }

    private func layoutForZoomedFrame(_ size: CGSize) {
        applyWidthConstraints(forPanelWidth: size.width)
        resetBaseScrollHeights(zoomed: true, innerWidth: size.width - ComposePanelController.horizontalPadding * 2)
        effectView.layoutSubtreeIfNeeded()
        let naturalHeight = effectView.fittingSize.height
        allocateFlexibleHeights(extra: size.height - naturalHeight)
        effectView.layoutSubtreeIfNeeded()
        let fittedHeight = effectView.fittingSize.height
        let delta = size.height - fittedHeight
        if abs(delta) > 0.05, let instructionHeight = instructionScrollHeightConstraint {
            instructionHeight.constant = max(44, instructionHeight.constant + delta)
            effectView.layoutSubtreeIfNeeded()
        }
    }

    private func enterZoomedMode() {
        let target = ComposePanelController.zoomedFrame(in: zoomVisibleFrame())
        normalFrameBeforeZoom = panel.frame
        isZoomed = true
        // 最大化后禁用用户拖动（含背景拖动），窗口几何只由当前屏 visibleFrame 决定。
        panel.isMovableByWindowBackground = false
        panel.isMovable = false
        layoutForZoomedFrame(target.size)
        panel.setFrame(target, display: true)
        panel.layoutIfNeeded()
        effectView.layoutSubtreeIfNeeded()
    }

    private func exitZoomedMode() {
        let referenceFrame = normalFrameBeforeZoom ?? panel.frame
        isZoomed = false
        panel.isMovableByWindowBackground = true
        panel.isMovable = true
        let defaultInner = ComposePanelController.width - ComposePanelController.horizontalPadding * 2
        applyWidthConstraints(forPanelWidth: ComposePanelController.width)
        resetBaseScrollHeights(zoomed: false, innerWidth: defaultInner)
        effectView.layoutSubtreeIfNeeded()
        let fitted = effectView.fittingSize
        let newSize = CGSize(width: ComposePanelController.width, height: max(120, fitted.height))
        panel.setContentSize(newSize)
        let visible = zoomVisibleFrame()
        let origin = ScreenGeometry.panelRefitOrigin(
            currentFrame: referenceFrame,
            newSize: newSize,
            visibleFrame: visible,
            margin: 8
        )
        panel.setFrameOrigin(origin)
        normalFrameBeforeZoom = nil
        panel.layoutIfNeeded()
        effectView.layoutSubtreeIfNeeded()
    }

    func windowDidBecomeKey(_ notification: Notification) {
        focusInstructionInputIfNeeded()
    }

    /// 拖动/移动结束后兜底夹回当前屏：最大化态保持 zoomedFrame，普通态完整落在 visibleFrame 安全区内。
    /// 窗口始终不能出屏，即使 AppKit 的背景拖动绕过了 isMovable 限制。
    func windowDidMove(_ notification: Notification) {
        guard !isMinimized, !isClampingWindowFrame else { return }
        guard let visible = visibleFrameContainingPanel(panel.frame) else { return }
        let current = panel.frame
        if isZoomed {
            let target = ComposePanelController.zoomedFrame(in: visible)
            let moved = abs(current.minX - target.minX) > 0.5
                || abs(current.minY - target.minY) > 0.5
                || abs(current.width - target.width) > 0.5
                || abs(current.height - target.height) > 0.5
            guard moved else { return }
            isClampingWindowFrame = true
            panel.setFrame(target, display: true)
            isClampingWindowFrame = false
            return
        }
        let origin = ScreenGeometry.panelRefitOrigin(
            currentFrame: current,
            newSize: current.size,
            visibleFrame: visible,
            margin: 8
        )
        guard abs(origin.x - current.minX) > 0.5 || abs(origin.y - current.minY) > 0.5 else { return }
        isClampingWindowFrame = true
        panel.setFrameOrigin(origin)
        isClampingWindowFrame = false
    }

    func windowWillClose(_ notification: Notification) {
        removeEscapeMonitor()
    }

    private func placeCursorInInstructionInput() {
        _ = panel.makeFirstResponder(instructionTextView)
        let end = (instructionTextView.string as NSString).length
        instructionTextView.setSelectedRange(NSRange(location: end, length: 0))
    }

    private func focusInstructionInputIfNeeded() {
        guard needsInitialInstructionFocus else { return }
        needsInitialInstructionFocus = false
        placeCursorInInstructionInput()
    }

    // MARK: Esc 闭环与判定

    static func evaluateEscAction(hasMarkedText: Bool, isSending: Bool) -> EscAction {
        if hasMarkedText { return .passToInputMethod }
        if isSending { return .blockedWhileSending }
        return .closePanel
    }

    static func isPlainEscapeEvent(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown, event.keyCode == 53 else { return false }
        return event.modifierFlags.intersection([.command, .control, .option]).isEmpty
    }

    static func isReturnKeyEvent(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown else { return false }
        return event.keyCode == UInt16(kVK_Return) || event.keyCode == UInt16(kVK_ANSI_KeypadEnter)
    }

    static func resolvedNewChat(
        isCommandModifier: Bool,
        defaultNewChat: Bool = Settings.defaultNewChat
    ) -> Bool {
        isCommandModifier ? !defaultNewChat : defaultNewChat
    }

    static func shortcutHintText(defaultNewChat: Bool = Settings.defaultNewChat) -> String {
        if defaultNewChat {
            return "Enter 新建（自动路由）· ⌘Enter 入口（固定入口）· ⇧Enter 换行 · Esc 取消"
        }
        return "Enter 入口（固定入口）· ⌘Enter 新建（自动路由）· ⇧Enter 换行 · Esc 取消"
    }

    static func sendButtonToolTip(defaultNewChat: Bool = Settings.defaultNewChat) -> String {
        if defaultNewChat {
            return "Enter 新建会话（自动路由）· ⌘Enter 复用固定入口（跳过自动路由）"
        }
        return "Enter 复用固定入口（跳过自动路由）· ⌘Enter 新建会话（自动路由）"
    }

    static func sendIntent(for event: NSEvent, defaultNewChat: Bool = Settings.defaultNewChat) -> SendShortcutIntent? {
        guard isReturnKeyEvent(event) else { return nil }
        let mods = event.modifierFlags.intersection([.command, .shift, .option, .control])
        if mods == [.command] { return resolvedNewChat(isCommandModifier: true, defaultNewChat: defaultNewChat) ? .newChat : .reuseEntry }
        if mods.isEmpty { return resolvedNewChat(isCommandModifier: false, defaultNewChat: defaultNewChat) ? .newChat : .reuseEntry }
        return nil
    }

    func hasMarkedTextInFirstResponder() -> Bool {
        firstResponderHasMarkedText(explicitTextView: nil)
    }

    func triggerSend(newChat: Bool) {
        attemptSend(newChat: newChat)
    }

    /// 决定 NSTextViewDelegate 的 commandSelector 是否应视作 Esc 关闭请求。
    /// - `cancelOperation:` 视为取消；
    /// - `complete:` 仅在当前事件确为无修饰键纯 Esc 时才视为取消，避免 F5 / ⌥Esc 误关面板丢草稿。
    static func shouldTreatCommandAsEscape(_ commandSelector: Selector, currentEvent: NSEvent?) -> Bool {
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            return true
        }
        if commandSelector == #selector(NSResponder.complete(_:)) {
            guard let currentEvent else { return false }
            return isPlainEscapeEvent(currentEvent)
        }
        return false
    }

    private func firstResponderHasMarkedText(explicitTextView: NSTextView? = nil) -> Bool {
        if let explicitTextView, explicitTextView.hasMarkedText() {
            return true
        }
        if let textClient = panel.firstResponder as? NSTextInputClient, textClient.hasMarkedText() {
            return true
        }
        if let textView = panel.firstResponder as? NSTextView, textView.hasMarkedText() {
            return true
        }
        return false
    }

    private func installEscapeMonitor(offscreen: Bool = false) {
        removeEscapeMonitor()
        offscreenMonitorActive = offscreen
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            return self.processLocalMonitorEvent(event)
        }
    }

    /// local Esc monitor 的核心过滤与消费逻辑（供 real local monitor 与离屏测试共用）。
    func processLocalMonitorEvent(_ event: NSEvent) -> NSEvent? {
        guard panel.isVisible || offscreenMonitorActive else { return event }
        guard ComposePanelController.isPlainEscapeEvent(event) else { return event }
        guard event.window === panel || panel.isKeyWindow || offscreenMonitorActive else { return event }
        switch handleEscapeKeyEvent() {
        case .passToInputMethod:
            return event
        case .blockedWhileSending, .closePanel:
            return nil
        }
    }

    private func removeEscapeMonitor() {
        offscreenMonitorActive = false
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
            self.keyMonitor = nil
        }
    }

    @discardableResult
    func handleEscapeKeyEvent() -> EscAction {
        handleEscapeCommand(from: nil)
    }

    @discardableResult
    func handleEscapeCommand(from textView: NSTextView?) -> EscAction {
        let action = ComposePanelController.evaluateEscAction(
            hasMarkedText: firstResponderHasMarkedText(explicitTextView: textView),
            isSending: sending
        )
        switch action {
        case .passToInputMethod:
            return .passToInputMethod
        case .blockedWhileSending:
            showSendingEscapeNotice()
            return .blockedWhileSending
        case .closePanel:
            cancel()
            return .closePanel
        }
    }

    private func showSendingEscapeNotice() {
        setNotice("正在发送中，请稍候（为免丢草稿暂不关闭）")
    }

    // MARK: 动作

    private func setStatus(_ text: String, error: Bool) {
        statusLabel.stringValue = text
        statusLabel.textColor = error ? .systemRed : .secondaryLabelColor
        statusLabel.isHidden = text.isEmpty
        refitPanelSize()
    }

    /// 需要人看一眼、但不算失败（已入队 / 只读提示）。
    private func setNotice(_ text: String) {
        statusLabel.stringValue = text
        statusLabel.textColor = .systemOrange
        statusLabel.isHidden = text.isEmpty
        refitPanelSize()
    }

    @objc private func closeWindowClicked() {
        _ = requestWindowClose()
    }

    @objc private func minimizeWindowClicked() {
        _ = minimize()
    }

    @objc private func zoomWindowClicked() {
        _ = toggleZoom()
    }

    @objc private func regionCaptureClicked() {
        guard !sending, !queued else { return }
        let snapshot = ComposeDraftSnapshot(
            text: contentTextView.string,
            instruction: instructionTextView.string,
            selectedBot: selectedBot,
            oldScreenshot: currentScreenshot,
            oldScreenshotKind: currentScreenshotKind,
            oldWindowTitle: currentWindowTitle,
            oldAppshot: currentAppshot,
            keepScreenshotHeaderWhenEmpty: !screenshotSection.isHidden
        )
        onRequestRegionCapture?(snapshot)
    }

    @objc private func removeScreenshotClicked() {
        guard !sending, !queued else { return }
        let removed = currentScreenshot
        currentScreenshot = nil
        currentWindowTitle = ""
        currentAppshot = nil
        windowTextPending = false
        removedScreenshot = true
        windowTextDismissed = true
        Screenshot.remove(removed)
        // 只隐藏缩略图与「×」按钮，保留「框选」按钮方便用户移掉整窗 AppShot 后继续框选局部区域。
        screenshotPreviewRow?.isHidden = true
        removeScreenshotButton.isHidden = true
        visionGeneration &+= 1
        refreshWindowTextPreview(refit: false)
        screenshotBadgeLabel.stringValue = "未附截图"
        updateRegionCaptureButtonToolTip()
        updateWindowTitleLabel()
        updateContentCardPresentation()
        refitPanelSize()
        // 移除截图后光标顺手回到指令输入框，方便用户直接输入指令发送。
        placeCursorInInstructionInput()
    }

    @objc private func removeWindowTextClicked() {
        guard !sending, !queued else { return }
        guard currentAppshot != nil else { return }
        visionGeneration &+= 1
        windowTextDismissed = true
        windowTextPending = false
        currentAppshot = nil
        refreshWindowTextPreview(refit: true)
        setStatus("已移除窗口文字，本次只发送截图。", error: false)
        placeCursorInInstructionInput()
    }

    private func updateRegionCaptureButtonToolTip() {
        regionCaptureButton.toolTip = currentScreenshot != nil
            ? "改用局部框选截图替换当前整窗截图（保留已输指令与选中文字）"
            : "框选局部区域截图"
    }

    private func layoutForTesting() {
        panel.layoutIfNeeded()
        panel.contentView?.layoutSubtreeIfNeeded()
    }

    /// 返回包含该面板 frame 的屏幕 visibleFrame（不用鼠标位置；离屏测试可注入 override）。
    private func visibleFrameContainingPanel(_ frame: CGRect) -> CGRect? {
        if let override = testVisibleFrameOverride { return override }
        if let screen = ScreenGeometry.screenContaining(rect: frame, in: NSScreen.screens) {
            return screen.visibleFrame
        }
        if AppProcessGuard.isProhibited { return nil }
        return NSScreen.main?.visibleFrame ?? NSScreen.screens.first?.visibleFrame
    }

    private func refitPanelSize() {
        if isMinimized { return }
        if isZoomed {
            let currentSize = panel.frame.size
            layoutForZoomedFrame(currentSize)
            panel.layoutIfNeeded()
            effectView.layoutSubtreeIfNeeded()
            return
        }
        let oldFrame = panel.frame
        effectView.layoutSubtreeIfNeeded()
        let size = effectView.fittingSize
        guard size.height >= 120 else { return }
        panel.setContentSize(size)
        if let visible = visibleFrameContainingPanel(oldFrame) {
            let origin = ScreenGeometry.panelRefitOrigin(
                currentFrame: oldFrame,
                newSize: panel.frame.size,
                visibleFrame: visible,
                margin: 8
            )
            panel.setFrameOrigin(origin)
        } else {
            // 无屏信息（极端离屏环境）：保持顶边不动，与原行为一致。
            panel.setFrameOrigin(NSPoint(x: panel.frame.minX, y: oldFrame.maxY - panel.frame.height))
        }
    }

    @objc private func sendNow() {
        attemptSend(newChat: Self.resolvedNewChat(isCommandModifier: false))
    }

    @objc private func cancelClicked() {
        cancel()
    }

    private func attemptSend(newChat: Bool) {
        guard !sending, !queued else { return }
        let text = contentTextView.string
        let instruction = instructionTextView.string
        let hasContent = !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let hasInstruction = !instruction.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let hasScreenshot = currentScreenshot != nil
        guard hasContent || hasInstruction || hasScreenshot else {
            setStatus("没有可发的内容：输入指令，或先框选/保留截图后再发。", error: true)
            panel.makeFirstResponder(instructionTextView)
            return
        }

        sending = true
        sendButton.isEnabled = false
        cancelButton.isEnabled = false
        regionCaptureButton.isEnabled = false
        removeScreenshotButton.isEnabled = false
        updateWindowControlState()
        let sendingText = newChat ? "正在新建会话发送…" : "正在发送到入口会话…"
        setStatus(sendingText, error: false)

        guard let waitHandler = contextWaitHandler,
              hasPendingContextForSend?() ?? true
        else {
            dispatchSend(newChat: newChat)
            return
        }
        setStatus("正在补齐窗口上下文…", error: false)
        waitHandler(contextWaitTimeout) { [weak self] _ in
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.cancelled, self.sending else { return }
                self.setStatus(sendingText, error: false)
                self.dispatchSend(newChat: newChat)
            }
        }
    }

    private func sidecarContextForSend() -> AppShotContext? {
        guard let currentAppshot else { return nil }
        if windowTextPending {
            var degraded = currentAppshot
            degraded.axStatus = .timeout
            degraded.axText = ""
            degraded.windowTextSource = "ax"
            return degraded
        }
        return currentAppshot
    }

    private func dispatchSend(newChat: Bool) {
        guard !cancelled, !contextFrozenForSend else { return }
        let text = contentTextView.string
        let instruction = instructionTextView.string
        contextFrozenForSend = true

        // 只把 AppShot 上下文写进临时 JSON sidecar（不把大段 AX 文本塞 argv）；写入失败则优雅降级成纯截图。
        // pending 种子发送超时时也写 sidecar：保留 App/bundle/窗口标题元数据，并用 ax_timeout 明确标降级，
        // bridge 看到空 axText + ax_timeout 不会误当真实窗口文字，会按原逻辑回退 OCR/路由。
        var contextSidecarURL: URL?
        if currentScreenshot != nil,
           currentScreenshotKind != .regionSelection,
           let sidecarContext = sidecarContextForSend() {
            contextSidecarURL = sidecarContext.writeTemporarySidecar()
        }
        let request = SendRequest(
            bot: selectedBot,
            text: text,
            images: currentScreenshot.map { [$0.path] } ?? [],
            files: [],
            title: currentScreenshot != nil ? currentWindowTitle : "",
            instruction: instruction,
            sourceApp: context.sourceAppName,
            newChat: newChat,
            from: Bridge.defaultFrom,
            appshotContextPath: contextSidecarURL?.path ?? ""
        )

        sendHandler(request) { [weak self] outcome in
            if let contextSidecarURL {
                try? FileManager.default.removeItem(at: contextSidecarURL)
            }
            DispatchQueue.main.async { self?.finish(outcome) }
        }
    }

    private func finish(_ outcome: SendOutcome) {
        sending = false
        if outcome.code != 0 && outcome.code != 2 {
            // 发送失败：面板留着、草稿留着，解除发送冻结，允许后台上下文继续回填或重试。
            contextFrozenForSend = false
        }
        cancelButton.isEnabled = true
        regionCaptureButton.isEnabled = !queued
        removeScreenshotButton.isEnabled = !queued
        updateWindowControlState()
        onSendFinished?()
        // 若已通过其他路径关闭，不再回写界面，也不要把面板弹回来。
        guard !cancelled else { return }
        if outcome.code == 0 {
            sendButton.isEnabled = true
            delegate?.composePanelDidSend(self, bot: selectedBot)
            return
        }
        // 失败：面板留着、草稿留着，状态行给出桥的原因。
        if outcome.code == 2 {
            // 桥已经把内容写进 outbox：再按 Enter 会多一条重复，禁掉发送，只留「关闭」。
            queued = true
            sendButton.isEnabled = false
            regionCaptureButton.isEnabled = false
            removeScreenshotButton.isEnabled = false
            sendButton.title = "已入队"
            cancelButton.title = "关闭"
            setNotice(outcome.message)
        } else {
            sendButton.isEnabled = true
            regionCaptureButton.isEnabled = true
            removeScreenshotButton.isEnabled = true
            setStatus(outcome.message, error: true)
        }
        if panel.isVisible {
            panel.makeKeyAndOrderFront(nil)
            panel.makeFirstResponder(instructionTextView)
        }
    }

    func textView(_ textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            // 输入法组字中：回车用于上屏，不发送。
            if textView.hasMarkedText() { return false }
            let mods = NSApp.currentEvent?.modifierFlags.intersection([.command, .shift, .option, .control]) ?? []
            // ⇧Enter 交回默认行为（换行）；普通 Enter 按 Settings.defaultNewChat，⌘Enter 走另一种方式。
            if mods.contains(.shift) { return false }
            attemptSend(newChat: Self.resolvedNewChat(isCommandModifier: mods.contains(.command)))
            return true
        }
        if ComposePanelController.shouldTreatCommandAsEscape(commandSelector, currentEvent: NSApp.currentEvent) {
            switch handleEscapeCommand(from: textView) {
            case .passToInputMethod:
                return false
            case .blockedWhileSending, .closePanel:
                return true
            }
        }
        return false
    }

    // MARK: 3.5.2 流式上下文回填

    /// 选字在面板显示后才读完（如 ⌘C 回退）时回填内容卡片；不覆盖用户已编辑/已有的内容。
    func applyLateSelectionText(_ text: String) {
        guard !cancelled, !queued, !contextFrozenForSend else { return }
        guard SelectionReader.isValidSelection(text) else { return }
        if contentTextView.string == text { return }
        guard contentTextView.string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !contentEditedByUser
        else { return }
        contentTextView.string = text
        let innerWidth = ComposePanelController.width - ComposePanelController.horizontalPadding * 2
        contentScrollHeightConstraint?.constant = max(
            44,
            TextMetrics.height(text, width: innerWidth - 36, font: previewFont, maxLines: 4)
        )
        updateContentCardPresentation()
        if !isMinimized { refitPanelSize() }
    }

    /// 截图（面板从选字先弹时）或 AX/OCR 补齐后的 AppShot 回填；按截图 URL/类型与用户移除操作防串轮。
    func applyLateAppshot(_ shot: AppShotResult) {
        guard !cancelled, !queued, !contextFrozenForSend else { return }
        if let existing = currentScreenshot {
            guard existing == shot.url, currentScreenshotKind != .regionSelection else { return }
            var needsRefit = false
            if currentWindowTitle.isEmpty, !shot.windowTitle.isEmpty {
                currentWindowTitle = shot.windowTitle
                updateWindowTitleLabel()
                needsRefit = true
            }
            // 中间 AX 更新与最终 OCR 更新都走这里；pending 种子只保留 App/bundle/标题元数据，不展示假窗口文字/降级标签。
            if !windowTextDismissed {
                currentAppshot = shot.appshotContext
                windowTextPending = shot.windowTextPending
                refreshWindowTextPreview(refit: false)
                updateContentCardPresentation()
                updateRegionCaptureButtonToolTip()
                if !shot.windowTextPending {
                    startVisionEnrichmentIfNeeded()
                }
                needsRefit = true
            }
            if needsRefit && !isMinimized { refitPanelSize() }
            return
        }
        // 面板由选字先弹、截图随后到达：挂上截图并保留 AppShot 元数据（窗口文字待 AX/OCR 后续回填）。
        guard !removedScreenshot else { return }
        currentScreenshot = shot.url
        currentScreenshotKind = shot.kind
        if !shot.windowTitle.isEmpty { currentWindowTitle = shot.windowTitle }
        if !windowTextDismissed {
            currentAppshot = shot.appshotContext
            windowTextPending = shot.windowTextPending
        }
        visionGeneration &+= 1
        installOrUpdateScreenshotPreview(for: shot.url)
        updateWindowTitleLabel()
        refreshWindowTextPreview(refit: false)
        updateRegionCaptureButtonToolTip()
        updateContentCardPresentation()
        if !shot.windowTextPending {
            startVisionEnrichmentIfNeeded()
        }
        if !isMinimized { refitPanelSize() }
    }

    // MARK: NSTextViewDelegate

    func textDidChange(_ notification: Notification) {
        if let textView = notification.object as? NSTextView, textView === contentTextView {
            contentEditedByUser = true
        }
    }

    func cancel() {
        guard !cancelled else { return }
        if sending {
            showSendingEscapeNotice()
            return
        }
        cancelled = true
        removeEscapeMonitor()
        delegate?.composePanelDidCancel(self)
    }
}
