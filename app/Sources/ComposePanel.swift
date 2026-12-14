import AppKit

struct ComposeContext {
    var sourceAppName: String
    var sourceAppIcon: NSImage?
    var text: String
    var screenshot: URL?
    var bots: [BotInfo]
    var initialBot: String
    var notice: String?
    /// 截图模式会临时激活本 App，面板关掉后要把焦点还给它。
    var restoreApp: NSRunningApplication?
}

protocol ComposePanelDelegate: AnyObject {
    func composePanelDidSend(_ controller: ComposePanelController, bot: String)
    func composePanelDidCancel(_ controller: ComposePanelController)
}

final class ComposePanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    /// 焦点可能在下拉、按钮或空白区，Esc 不经过 NSTextView 的 doCommandBy；
    /// 最后一道在窗口这层接住，别让面板一直浮在最上层关不掉。
    weak var escTarget: ComposePanelController?

    override func cancelOperation(_ sender: Any?) {
        if let escTarget {
            escTarget.cancel()
            return
        }
        super.cancelOperation(sender)
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53, let escTarget { // Esc
            escTarget.cancel()
            return
        }
        super.keyDown(with: event)
    }
}

/// 非激活浮动面板：来源 App、选中文字、截图、目标 bot、指令、状态行。
/// Enter 发送、⇧Enter 换行、Esc 取消；发送失败时面板和草稿都留着。
final class ComposePanelController: NSObject, NSTextViewDelegate {
    weak var delegate: ComposePanelDelegate?

    private let context: ComposeContext
    private let panel: ComposePanel
    private let contentTextView: NSTextView
    private let instructionTextView: NSTextView
    private let contentScroll: NSScrollView
    private let instructionScroll: NSScrollView
    private let botPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let statusLabel = NSTextField(labelWithString: "")
    private let sendButton = NSButton(title: "发送", target: nil, action: nil)
    private let cancelButton = NSButton(title: "取消", target: nil, action: nil)
    private var sending = false
    /// 桥返回 exit 2＝已经写进 outbox。这时再发一次就是重复条目，所以禁掉发送。
    private var queued = false
    private var cancelled = false
    private var selectedBot: String

    private static let width: CGFloat = 480
    private static let horizontalPadding: CGFloat = 16

    var isVisible: Bool { panel.isVisible }
    var screenshotURL: URL? { context.screenshot }
    var restoreApp: NSRunningApplication? { context.restoreApp }
    /// 发送中允许取消（面板关掉，桥在后台跑完就把结果丢掉）；截图这时的取消不删文件，
    /// 否则桥可能正读到一半。
    var isSending: Bool { sending }

    init(context: ComposeContext) {
        self.context = context
        self.selectedBot = context.initialBot

        let panel = ComposePanel(
            contentRect: NSRect(x: 0, y: 0, width: ComposePanelController.width, height: 320),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isFloatingPanel = true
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
        buildUI()
        contentTextView.string = context.text
        statusLabel.stringValue = context.notice ?? "Enter 发送 · ⇧Enter 换行 · Esc 取消"
        statusLabel.textColor = context.notice == nil ? .secondaryLabelColor : .systemOrange
    }

    // MARK: 界面

    private func buildUI() {
        let effect = NSVisualEffectView()
        effect.material = .popover
        effect.blendingMode = .behindWindow
        effect.state = .active
        effect.wantsLayer = true
        effect.layer?.cornerRadius = 12
        effect.layer?.masksToBounds = true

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

        // 选中文字（可手输，8 行封顶，超出滚动）
        stack.addArrangedSubview(caption("选中文字"))
        stack.addArrangedSubview(contentScroll)

        // 截图
        if let screenshot = context.screenshot, let image = NSImage(contentsOf: screenshot) {
            // 缩略图按原图长宽比装进 240×140，边框贴着图，不留空。
            let maxWidth: CGFloat = 240
            let maxHeight: CGFloat = 140
            let imageSize = image.size.width > 0 && image.size.height > 0 ? image.size : CGSize(width: 16, height: 9)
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
            stack.addArrangedSubview(caption("截图"))
            stack.addArrangedSubview(shotRow)
        }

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
        sendButton.keyEquivalent = "\r"
        sendButton.translatesAutoresizingMaskIntoConstraints = false

        cancelButton.target = self
        cancelButton.action = #selector(cancelClicked)
        cancelButton.bezelStyle = .rounded
        cancelButton.keyEquivalent = "\u{1b}"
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
        effect.layoutSubtreeIfNeeded()
        panel.setContentSize(effect.fittingSize)

        contentTextView.delegate = self
        instructionTextView.delegate = self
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

        var origin = CGPoint(x: point.x + 10, y: point.y - size.height - 10)
        origin.x = min(max(origin.x, visible.minX + 8), visible.maxX - size.width - 8)
        origin.y = min(max(origin.y, visible.minY + 8), visible.maxY - size.height - 8)
        panel.setFrameOrigin(origin)

        panel.makeKeyAndOrderFront(nil)
        panel.orderFrontRegardless()
        panel.makeFirstResponder(instructionTextView)
        if instructionTextView.string.isEmpty {
            contentTextView.setSelectedRange(NSRange(location: contentTextView.string.count, length: 0))
        }
    }

    /// 关掉并从 NSApp 的窗口列表里摘掉，别让每次派活都留下一个空窗口对象。
    func close() {
        panel.close()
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

    @objc private func sendNow() {
        attemptSend()
    }

    @objc private func cancelClicked() {
        cancel()
    }

    private func attemptSend() {
        guard !sending, !queued else { return }
        let text = contentTextView.string
        let instruction = instructionTextView.string
        let hasContent = !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let hasScreenshot = context.screenshot != nil
        guard hasContent || hasScreenshot else {
            setStatus("没有可发的内容：选中文字为空，也没有截图。手输一段或先框选截图。", error: true)
            panel.makeFirstResponder(contentTextView)
            return
        }

        if let title = botPopup.titleOfSelectedItem { selectedBot = title }
        sending = true
        sendButton.isEnabled = false
        setStatus("发送中…", error: false)

        let request = SendRequest(
            bot: selectedBot,
            text: text,
            files: context.screenshot.map { [$0.path] } ?? [],
            instruction: instruction,
            sourceApp: context.sourceAppName
        )

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let outcome = Bridge.send(request)
            DispatchQueue.main.async { self?.finish(outcome) }
        }
    }

    private func finish(_ outcome: SendOutcome) {
        sending = false
        // 用户在发送中途按了取消：面板已经关掉，结果不再回写，也不要再弹回来。
        guard !cancelled else { return }
        if outcome.code == 0 {
            sendButton.isEnabled = true
            delegate?.composePanelDidSend(self, bot: selectedBot)
            return
        }
        // 失败：面板留着、草稿留着，状态行给出桥的原因。
        if outcome.code == 2 {
            // 桥已经把内容写进 outbox：再按 Enter 会多一条重复，禁掉发送，只留「取消」。
            queued = true
            sendButton.isEnabled = false
            sendButton.title = "已入队"
            setNotice(outcome.message)
        } else {
            sendButton.isEnabled = true
            setStatus(outcome.message, error: true)
        }
        panel.makeKeyAndOrderFront(nil)
        panel.makeFirstResponder(instructionTextView)
    }

    // MARK: NSTextViewDelegate

    func textView(_ textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            // ⇧Enter 交回默认行为（换行），Enter 发送。
            if NSApp.currentEvent?.modifierFlags.contains(.shift) == true { return false }
            attemptSend()
            return true
        }
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            cancel()
            return true
        }
        return false
    }

    func cancel() {
        guard !cancelled else { return }
        cancelled = true
        delegate?.composePanelDidCancel(self)
    }
}
