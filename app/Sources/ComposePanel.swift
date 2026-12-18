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
    var initialBot: String
    var notice: String?
    /// 面板关掉后要把焦点还给的外部 App。
    var restoreApp: NSRunningApplication?
    /// AppShot 窗口上下文（App/bundle id/窗口标题/AX 状态与文本）；无 AppShot 或框选截图为 nil。
    var appshot: AppShotContext? = nil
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

protocol ComposePanelDelegate: AnyObject {
    func composePanelDidSend(_ controller: ComposePanelController, bot: String)
    func composePanelDidCancel(_ controller: ComposePanelController)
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

/// 浮动派活面板：来源 App、选中文字、截图、目标 bot、指令、状态行。
/// Enter 发送、⇧Enter 换行、Esc 取消（IME 组字态交给输入法，发送中防误关丢草稿）；发送失败时面板和草稿都留着。
final class ComposePanelController: NSObject, NSTextViewDelegate, NSWindowDelegate {
    typealias SendHandler = (_ request: SendRequest, _ completion: @escaping (SendOutcome) -> Void) -> Void

    weak var delegate: ComposePanelDelegate?
    /// 每次发送桥返回结果（成功或失败）时回调，用于自动刷新控制台「历史记录」标签页。
    var onSendFinished: (() -> Void)?
    /// 点击截图条上的「框选」按钮时回调，由宿主切入框选遮罩并在完成后保留草稿重新打开面板。
    var onRequestRegionCapture: ((ComposeDraftSnapshot) -> Void)?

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
    private let contentSection = NSStackView()
    private let contentCaptionLabel = NSTextField(labelWithString: "选中文字")
    private let botPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let statusLabel = NSTextField(labelWithString: "")
    private let sendButton = NSButton(title: "发送", target: nil, action: nil)
    private let cancelButton = NSButton(title: "取消", target: nil, action: nil)
    private var keyMonitor: Any?
    private var offscreenMonitorActive = false
    private var sending = false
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

    private static let width: CGFloat = 480
    private static let horizontalPadding: CGFloat = 16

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
    var testBotPopup: NSPopUpButton { botPopup }
    var testSendButton: NSButton { sendButton }
    var testStatusText: String { statusLabel.stringValue }
    var hasActiveEscapeMonitor: Bool { keyMonitor != nil }
    var testScreenshotSectionVisible: Bool { !screenshotSection.isHidden }
    var testScreenshotPreviewVisible: Bool { !screenshotSection.isHidden && screenshotPreviewRow?.isHidden == false }
    var testRegionCaptureButtonVisible: Bool { !screenshotSection.isHidden && !regionCaptureButton.isHidden && regionCaptureButton.isEnabled }
    var testRemoveScreenshotButtonVisible: Bool { !screenshotSection.isHidden && !removeScreenshotButton.isHidden }
    var testContentSectionVisible: Bool { !contentSection.isHidden }
    var testContentCaptionText: String { contentCaptionLabel.stringValue }
    var testScreenshotBadgeText: String { screenshotBadgeLabel.stringValue }
    var testRegionCaptureButton: NSButton { regionCaptureButton }
    var testRemoveScreenshotButton: NSButton { removeScreenshotButton }
    var testCurrentScreenshotURL: URL? { currentScreenshot }

    init(context: ComposeContext, sendHandler: SendHandler? = nil) {
        self.context = context
        self.selectedBot = context.initialBot
        self.currentScreenshot = context.screenshot
        self.currentScreenshotKind = context.screenshotKind
        self.currentWindowTitle = context.windowTitle
        // 框选截图（regionSelection）绝不携带原窗口 AX 文本；无截图时也不保留上下文。
        if context.screenshot != nil, context.screenshotKind != .regionSelection {
            self.currentAppshot = context.appshot
        } else {
            self.currentAppshot = nil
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
            height: TextMetrics.height(context.text, width: innerWidth - 20, font: previewFont, maxLines: 8),
            font: previewFont
        )
        contentScroll = preview.scroll
        contentTextView = preview.textView
        let instruction = ComposePanelController.makeTextView(
            height: 72,
            font: NSFont.systemFont(ofSize: 12.5)
        )
        instructionScroll = instruction.scroll
        instructionTextView = instruction.textView

        super.init()
        panel.escTarget = self
        panel.delegate = self
        buildUI()
        contentTextView.string = context.text
        instructionTextView.string = context.initialInstruction
        statusLabel.stringValue = context.notice ?? Self.shortcutHintText()
        statusLabel.textColor = context.notice == nil ? .secondaryLabelColor : .systemOrange
    }

    deinit {
        removeEscapeMonitor()
    }

    // MARK: 界面

    private func buildUI() {
        let effect = effectView
        effect.material = .popover
        effect.blendingMode = .behindWindow
        effect.state = .active
        effect.wantsLayer = true
        effect.layer?.cornerRadius = 12
        effect.layer?.masksToBounds = true

        let innerWidth = ComposePanelController.width - ComposePanelController.horizontalPadding * 2

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false
        effect.addSubview(stack)

        // 顶部：来源 App 图标 + 名字
        let icon = NSImageView()
        icon.image = context.sourceAppIcon
        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.widthAnchor.constraint(equalToConstant: 20).isActive = true
        icon.heightAnchor.constraint(equalToConstant: 20).isActive = true

        let nameLabel = NSTextField(labelWithString: context.sourceAppName.isEmpty ? "未知来源 App" : context.sourceAppName)
        nameLabel.font = NSFont.systemFont(ofSize: 13, weight: .semibold)
        nameLabel.lineBreakMode = .byTruncatingTail

        let header = NSStackView(views: [icon, nameLabel])
        header.orientation = .horizontal
        header.spacing = 8
        header.alignment = .centerY
        stack.addArrangedSubview(header)

        // 截图预览区（带「框选」替换与「×」移除两个快捷按钮）
        screenshotSection.orientation = .vertical
        screenshotSection.alignment = .leading
        screenshotSection.spacing = 6
        screenshotSection.translatesAutoresizingMaskIntoConstraints = false

        screenshotBadgeLabel.font = NSFont.systemFont(ofSize: 11, weight: .medium)
        screenshotBadgeLabel.textColor = .secondaryLabelColor
        screenshotBadgeLabel.lineBreakMode = .byTruncatingTail
        screenshotBadgeLabel.stringValue = ComposePanelController.screenshotBadgeText(
            kind: currentScreenshotKind,
            sourceAppName: context.sourceAppName,
            appshot: currentAppshot,
            hasScreenshot: currentScreenshot != nil
        )
        screenshotBadgeLabel.setContentHuggingPriority(.init(1), for: .horizontal)
        screenshotBadgeLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        regionCaptureButton.target = self
        regionCaptureButton.action = #selector(regionCaptureClicked)
        regionCaptureButton.bezelStyle = .rounded
        regionCaptureButton.controlSize = .small
        regionCaptureButton.font = NSFont.systemFont(ofSize: 11)
        updateRegionCaptureButtonToolTip()

        removeScreenshotButton.target = self
        removeScreenshotButton.action = #selector(removeScreenshotClicked)
        removeScreenshotButton.bezelStyle = .rounded
        removeScreenshotButton.controlSize = .small
        removeScreenshotButton.font = NSFont.systemFont(ofSize: 11, weight: .semibold)
        removeScreenshotButton.toolTip = "移除本次附带的截图"

        let shotHeader = NSStackView(views: [screenshotBadgeLabel, regionCaptureButton, removeScreenshotButton])
        shotHeader.orientation = .horizontal
        shotHeader.spacing = 6
        shotHeader.alignment = .centerY
        shotHeader.translatesAutoresizingMaskIntoConstraints = false
        screenshotSection.addArrangedSubview(shotHeader)
        shotHeader.widthAnchor.constraint(equalToConstant: innerWidth).isActive = true

        if let screenshot = currentScreenshot {
            let maxWidth: CGFloat = 240
            let maxHeight: CGFloat = 120
            let image = NSImage(contentsOf: screenshot)
            let rawSize = image?.size ?? CGSize(width: 16, height: 9)
            let imageSize = rawSize.width > 0 && rawSize.height > 0 ? rawSize : CGSize(width: 16, height: 9)
            let scale = min(maxWidth / imageSize.width, maxHeight / imageSize.height)
            let thumb = NSImageView()
            thumb.image = image
            thumb.imageScaling = .scaleProportionallyUpOrDown
            thumb.wantsLayer = true
            thumb.layer?.cornerRadius = 6
            thumb.layer?.borderWidth = 1
            thumb.layer?.borderColor = NSColor.separatorColor.cgColor
            thumb.translatesAutoresizingMaskIntoConstraints = false
            thumb.widthAnchor.constraint(equalToConstant: max(40, (imageSize.width * scale).rounded())).isActive = true
            thumb.heightAnchor.constraint(equalToConstant: max(24, (imageSize.height * scale).rounded())).isActive = true

            let fileLabel = NSTextField(labelWithString: screenshot.lastPathComponent)
            fileLabel.font = NSFont.monospacedSystemFont(ofSize: 10.5, weight: .regular)
            fileLabel.textColor = .secondaryLabelColor
            fileLabel.lineBreakMode = .byTruncatingMiddle

            let shotRow = NSStackView(views: [thumb, fileLabel])
            shotRow.orientation = .horizontal
            shotRow.spacing = 10
            shotRow.alignment = .centerY
            screenshotPreviewRow = shotRow
            screenshotSection.addArrangedSubview(shotRow)
        } else if context.keepScreenshotHeaderWhenEmpty {
            screenshotBadgeLabel.stringValue = "未附截图"
            removeScreenshotButton.isHidden = true
            screenshotSection.isHidden = false
        } else {
            screenshotSection.isHidden = true
        }
        stack.addArrangedSubview(screenshotSection)

        // 选中文字区（有截图且有文字时标明「选中内容 · 重点强调」；仅有截图且无选字时隐藏保持紧凑）
        let hasInitialText = !context.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        contentCaptionLabel.font = NSFont.systemFont(ofSize: 11, weight: (currentScreenshot != nil && hasInitialText) ? .semibold : .regular)
        contentCaptionLabel.textColor = (currentScreenshot != nil && hasInitialText) ? .controlAccentColor : .secondaryLabelColor
        contentCaptionLabel.stringValue = (currentScreenshot != nil && hasInitialText) ? "选中内容 · 重点强调" : "选中文字"

        contentSection.orientation = .vertical
        contentSection.alignment = .leading
        contentSection.spacing = 4
        contentSection.translatesAutoresizingMaskIntoConstraints = false
        contentSection.addArrangedSubview(contentCaptionLabel)
        contentSection.addArrangedSubview(contentScroll)
        contentScroll.widthAnchor.constraint(equalToConstant: innerWidth).isActive = true
        contentSection.isHidden = (currentScreenshot != nil && !hasInitialText)
        stack.addArrangedSubview(contentSection)

        // 发给
        botPopup.target = self
        botPopup.action = #selector(botChanged)
        for bot in context.bots { botPopup.addItem(withTitle: bot.name) }
        if botPopup.itemTitles.isEmpty { botPopup.addItem(withTitle: context.initialBot) }
        botPopup.selectItem(withTitle: context.initialBot)
        if botPopup.indexOfSelectedItem < 0 { botPopup.selectItem(at: 0) }
        botPopup.translatesAutoresizingMaskIntoConstraints = false
        botPopup.widthAnchor.constraint(equalToConstant: 240).isActive = true

        sendButton.target = self
        sendButton.action = #selector(sendNow)
        sendButton.bezelStyle = .rounded
        // 不设 keyEquivalent = "\r"：避免 ⇧Enter 或 IME 组字态下回车落入 super.performKeyEquivalent 被按钮劫持误发；
        // 所有 Return/Enter（含非文本焦点 Enter 与 ⌘Enter）均由 ComposePanel.performKeyEquivalent + doCommandBy 精确路由。
        sendButton.toolTip = Self.sendButtonToolTip()
        sendButton.translatesAutoresizingMaskIntoConstraints = false

        cancelButton.target = self
        cancelButton.action = #selector(cancelClicked)
        cancelButton.bezelStyle = .rounded
        // 不设 keyEquivalent = "\u{1b}"：Esc 统一走含 IME 组字保护与发送中保护的闭环，
        // 避免按钮在 super.performKeyEquivalent 里绕过 hasMarkedText() 检查直接关面板。
        cancelButton.translatesAutoresizingMaskIntoConstraints = false

        let botCaption = NSTextField(labelWithString: "发给")
        botCaption.font = NSFont.systemFont(ofSize: 11)
        botCaption.textColor = .secondaryLabelColor
        botCaption.translatesAutoresizingMaskIntoConstraints = false

        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        let botRow = NSStackView(views: [botCaption, botPopup, spacer, cancelButton, sendButton])
        botRow.orientation = .horizontal
        botRow.spacing = 8
        botRow.alignment = .centerY
        stack.addArrangedSubview(botRow)

        // 指令
        stack.addArrangedSubview(caption("指令"))
        stack.addArrangedSubview(instructionScroll)

        // 状态行
        statusLabel.font = NSFont.systemFont(ofSize: 11)
        statusLabel.lineBreakMode = .byWordWrapping
        statusLabel.maximumNumberOfLines = 3
        statusLabel.preferredMaxLayoutWidth = ComposePanelController.width - ComposePanelController.horizontalPadding * 2
        statusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        stack.addArrangedSubview(statusLabel)

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: effect.leadingAnchor, constant: ComposePanelController.horizontalPadding),
            stack.trailingAnchor.constraint(equalTo: effect.trailingAnchor, constant: -ComposePanelController.horizontalPadding),
            stack.topAnchor.constraint(equalTo: effect.topAnchor, constant: ComposePanelController.horizontalPadding),
            stack.bottomAnchor.constraint(equalTo: effect.bottomAnchor, constant: -ComposePanelController.horizontalPadding),
        ])
        for view in stack.arrangedSubviews where view is NSScrollView {
            view.widthAnchor.constraint(equalToConstant: ComposePanelController.width - ComposePanelController.horizontalPadding * 2).isActive = true
        }
        // 行容器跟着内容宽度走，避免拉出面板。
        for view in stack.arrangedSubviews {
            view.widthAnchor.constraint(lessThanOrEqualToConstant: ComposePanelController.width - ComposePanelController.horizontalPadding * 2).isActive = true
        }

        // 下拉里选中的那个才是实际要发出去的 bot（initialBot 可能不在列表里）。
        if let title = botPopup.titleOfSelectedItem { selectedBot = title }

        panel.contentView = effect
        panel.initialFirstResponder = instructionTextView
        effect.layoutSubtreeIfNeeded()
        panel.setContentSize(effect.fittingSize)

        contentTextView.delegate = self
        instructionTextView.delegate = self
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
        if appshot.axStatus == .ok {
            let hasText = !appshot.axText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            return hasText ? "\(base) · 含窗口文字" : "\(base) · 无窗口文字 · 空"
        }
        if let hint = appshot.axStatus.degradedBadgeHint {
            return "\(base) · \(hint)"
        }
        return base
    }

    private func caption(_ text: String) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.font = NSFont.systemFont(ofSize: 11)
        label.textColor = .secondaryLabelColor
        return label
    }

    private static func makeTextView(height: CGFloat, font: NSFont) -> (scroll: NSScrollView, textView: NSTextView) {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        scroll.drawsBackground = true
        scroll.backgroundColor = NSColor.textBackgroundColor.withAlphaComponent(0.55)
        scroll.wantsLayer = true
        scroll.layer?.cornerRadius = 6
        scroll.layer?.borderWidth = 1
        scroll.layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.8).cgColor
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.heightAnchor.constraint(equalToConstant: max(44, height)).isActive = true

        let textView = NSTextView()
        textView.isRichText = false
        textView.isEditable = true
        textView.isSelectable = true
        textView.allowsUndo = true
        textView.drawsBackground = false
        textView.font = font
        textView.textContainerInset = NSSize(width: 4, height: 4)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.minSize = NSSize(width: 0, height: 0)
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.textContainer?.widthTracksTextView = true
        textView.textContainer?.containerSize = NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude)
        scroll.documentView = textView
        return (scroll, textView)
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
        removeEscapeMonitor()
        panel.close()
    }

    func windowDidBecomeKey(_ notification: Notification) {
        focusInstructionInputIfNeeded()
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
            return "Enter 新建会话 · ⌘Enter 复用入口 · ⇧Enter 换行 · Esc 取消"
        }
        return "Enter 复用入口 · ⌘Enter 新建会话 · ⇧Enter 换行 · Esc 取消"
    }

    static func sendButtonToolTip(defaultNewChat: Bool = Settings.defaultNewChat) -> String {
        if defaultNewChat {
            return "Enter 新建独立会话 · ⌘Enter 复用固定入口会话"
        }
        return "Enter 复用固定入口会话 · ⌘Enter 新建独立会话"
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
    }

    /// 需要人看一眼、但不算失败（已入队 / 只读提示）。
    private func setNotice(_ text: String) {
        statusLabel.stringValue = text
        statusLabel.textColor = .systemOrange
    }

    @objc private func botChanged() {
        if let title = botPopup.titleOfSelectedItem { selectedBot = title }
    }

    @objc private func regionCaptureClicked() {
        guard !sending, !queued else { return }
        if let title = botPopup.titleOfSelectedItem { selectedBot = title }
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
        Screenshot.remove(removed)
        // 只隐藏缩略图与「×」按钮，保留「框选」按钮方便用户移掉整窗 AppShot 后继续框选局部区域。
        screenshotPreviewRow?.isHidden = true
        removeScreenshotButton.isHidden = true
        screenshotBadgeLabel.stringValue = "未附截图"
        updateRegionCaptureButtonToolTip()
        contentCaptionLabel.stringValue = "选中文字"
        contentCaptionLabel.font = NSFont.systemFont(ofSize: 11)
        contentCaptionLabel.textColor = .secondaryLabelColor
        contentSection.isHidden = false
        refitPanelSize()
        // 移除截图后光标顺手回到指令输入框，方便用户直接输入指令发送。
        placeCursorInInstructionInput()
    }

    private func updateRegionCaptureButtonToolTip() {
        regionCaptureButton.toolTip = currentScreenshot != nil
            ? "改用局部框选截图替换当前整窗截图（保留已输指令与选中文字）"
            : "框选局部区域截图"
    }

    private func refitPanelSize() {
        let top = panel.frame.maxY
        effectView.layoutSubtreeIfNeeded()
        let size = effectView.fittingSize
        guard size.height >= 120 else { return }
        panel.setContentSize(size)
        panel.setFrameOrigin(NSPoint(x: panel.frame.minX, y: top - panel.frame.height))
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
            contentSection.isHidden = false
            refitPanelSize()
            setStatus("没有可发的内容：请保留截图、点「框选」补图，或在上方填入内容/指令后再发。", error: true)
            panel.makeFirstResponder(instructionTextView)
            return
        }

        if let title = botPopup.titleOfSelectedItem { selectedBot = title }
        sending = true
        sendButton.isEnabled = false
        cancelButton.isEnabled = false
        regionCaptureButton.isEnabled = false
        removeScreenshotButton.isEnabled = false
        setStatus(newChat ? "正在新建会话发送…" : "正在发送到入口会话…", error: false)

        // 只把 AppShot 上下文写进临时 JSON sidecar（不把大段 AX 文本塞 argv）；写入失败则优雅降级成纯截图。
        var contextSidecarURL: URL?
        if currentScreenshot != nil,
           currentScreenshotKind != .regionSelection,
           let currentAppshot {
            contextSidecarURL = currentAppshot.writeTemporarySidecar()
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
        cancelButton.isEnabled = true
        regionCaptureButton.isEnabled = !queued
        removeScreenshotButton.isEnabled = !queued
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

    // MARK: NSTextViewDelegate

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
