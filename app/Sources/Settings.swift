import AppKit

/// 用户设置。热键存规范字符串（`⌥⌘O` 这种），默认 bot 存名字。
enum Settings {
    private static var defaults: UserDefaults { .standard }

    static let fallbackTextHotKey = "⌥⌘O"
    static let fallbackShotHotKey = "⌥⇧⌘S"

    static var textHotKey: String {
        get { defaults.string(forKey: "hotkey.text") ?? fallbackTextHotKey }
        set { defaults.set(newValue, forKey: "hotkey.text") }
    }

    static var shotHotKey: String {
        get { defaults.string(forKey: "hotkey.shot") ?? fallbackShotHotKey }
        set { defaults.set(newValue, forKey: "hotkey.shot") }
    }

    /// 首启引导窗口是否已经出现过。出现过就不在启动时自动弹（只有离屏横幅那一次例外）。
    static var didOnboard: Bool {
        get { defaults.bool(forKey: "didOnboard") }
        set { defaults.set(newValue, forKey: "didOnboard") }
    }

    /// 因「菜单栏图标被挤到屏幕外」自动开窗过没有。只开一次：主人知道这件事以后，
    /// 每次启动都弹一个窗口就是骚扰（他明说过不要）。之后离屏只在引导窗口里显示红色横幅。
    /// 老版本没有这个键：`didOnboard` 已经是 true 就当提醒过了（首启那个窗口自己带离屏横幅），
    /// 升级后的下一次启动不会再补弹一个。
    static var didWarnOffScreen: Bool {
        get {
            if let value = defaults.object(forKey: "didWarnOffScreen") as? Bool { return value }
            return didOnboard
        }
        set { defaults.set(newValue, forKey: "didWarnOffScreen") }
    }

    /// 面板「发给」的默认选项。nil 表示还没设过，按桥的 config.json 走。
    static var defaultBot: String? {
        get {
            guard let value = defaults.string(forKey: "targetBot") else { return nil }
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        set {
            if let newValue, !newValue.isEmpty {
                defaults.set(newValue, forKey: "targetBot")
            } else {
                defaults.removeObject(forKey: "targetBot")
            }
        }
    }

    /// 面板里实际选中的 bot：显式设置 → 桥的 targetBot → 列表第一个。
    /// 设置里那个 bot 已经被删掉时退到列表里存在的，不要拿一个发不出去的名字。
    static func initialBot(bots: [BotInfo], configured: String?) -> String {
        let candidates = [defaultBot, configured].compactMap { $0 }
        if let hit = candidates.first(where: { candidate in bots.contains { $0.name == candidate } }) {
            return hit
        }
        return bots.first?.name ?? "主"
    }
}

/// 文本量高用。预览框「最多 8 行，超出可滚」靠它算固定高度。
enum TextMetrics {
    static func height(
        _ text: String,
        width: CGFloat,
        font: NSFont,
        maxLines: Int
    ) -> CGFloat {
        // NSTextView 的 textContainerInset 是上下各 4。
        let inset: CGFloat = 8
        let lineHeight = ceil(font.ascender - font.descender + font.leading)
        let cap = lineHeight * CGFloat(max(1, maxLines)) + inset

        let storage = NSTextStorage(string: text.isEmpty ? " " : text, attributes: [.font: font])
        let layoutManager = NSLayoutManager()
        let container = NSTextContainer(size: CGSize(width: max(1, width), height: CGFloat.greatestFiniteMagnitude))
        container.lineFragmentPadding = 4
        layoutManager.addTextContainer(container)
        storage.addLayoutManager(layoutManager)
        layoutManager.ensureLayout(for: container)

        let used = layoutManager.usedRect(for: container).height + inset
        return min(max(used, lineHeight + inset), cap)
    }
}

final class SettingsWindowController: NSWindowController {
    private let textHotKeyPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let shotHotKeyPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let botPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let noteLabel = NSTextField(labelWithString: "")
    private(set) var bots: [BotInfo] = []
    private var onChange: (() -> Void)?

    convenience init(bots: [BotInfo], onChange: @escaping () -> Void) {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 420, height: 240),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.title = "A2Orca 设置"
        window.isReleasedWhenClosed = false
        window.center()
        self.init(window: window)
        self.bots = bots
        self.onChange = onChange
        buildUI()
        reload()
    }

    private func buildUI() {
        guard let window else { return }
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false

        stack.addArrangedSubview(row(title: "选中文字派活", control: textHotKeyPopup, width: 150))
        stack.addArrangedSubview(row(title: "框选截图派活", control: shotHotKeyPopup, width: 150))
        stack.addArrangedSubview(row(title: "默认发给", control: botPopup, width: 220))

        noteLabel.stringValue = "改完立即生效。热键是全局的，和当前前台 App 无关。"
        noteLabel.font = NSFont.systemFont(ofSize: 11)
        noteLabel.textColor = .secondaryLabelColor
        stack.addArrangedSubview(noteLabel)

        let content = NSView()
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: content.trailingAnchor, constant: -20),
            stack.topAnchor.constraint(equalTo: content.topAnchor, constant: 20),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: content.bottomAnchor, constant: -20),
        ])
        window.contentView = content

        textHotKeyPopup.target = self
        textHotKeyPopup.action = #selector(hotKeyChanged)
        shotHotKeyPopup.target = self
        shotHotKeyPopup.action = #selector(hotKeyChanged)
        botPopup.target = self
        botPopup.action = #selector(botChanged)
    }

    private func row(title: String, control: NSControl, width: CGFloat) -> NSView {
        let label = NSTextField(labelWithString: title)
        label.font = NSFont.systemFont(ofSize: 12)
        label.alignment = .right
        label.widthAnchor.constraint(equalToConstant: 104).isActive = true
        control.translatesAutoresizingMaskIntoConstraints = false
        control.widthAnchor.constraint(equalToConstant: width).isActive = true
        let row = NSStackView(views: [label, control])
        row.orientation = .horizontal
        row.spacing = 10
        row.alignment = .centerY
        return row
    }

    private func reload() {
        textHotKeyPopup.removeAllItems()
        textHotKeyPopup.addItems(withTitles: union(HotKeySpec.textPresets, Settings.textHotKey))
        textHotKeyPopup.selectItem(withTitle: Settings.textHotKey)

        shotHotKeyPopup.removeAllItems()
        shotHotKeyPopup.addItems(withTitles: union(HotKeySpec.shotPresets, Settings.shotHotKey))
        shotHotKeyPopup.selectItem(withTitle: Settings.shotHotKey)

        botPopup.removeAllItems()
        let names = bots.map { $0.name }
        botPopup.addItems(withTitles: names.isEmpty ? ["（没找到 bot）"] : names)
        if let bot = Settings.defaultBot ?? bots.first?.name {
            botPopup.selectItem(withTitle: bot)
        }
        botPopup.isEnabled = !bots.isEmpty
    }

    /// 存的组合不在预设里时也要能显示出来，不然下拉会看起来「丢设置」。
    private func union(_ presets: [String], _ current: String) -> [String] {
        var out = presets
        if !current.isEmpty, !out.contains(current) { out.append(current) }
        return out
    }

    @objc private func hotKeyChanged() {
        if let title = textHotKeyPopup.titleOfSelectedItem, HotKeySpec.parse(title) != nil {
            Settings.textHotKey = title
        } else {
            textHotKeyPopup.selectItem(withTitle: Settings.textHotKey)
        }
        if let title = shotHotKeyPopup.titleOfSelectedItem, HotKeySpec.parse(title) != nil {
            Settings.shotHotKey = title
        } else {
            shotHotKeyPopup.selectItem(withTitle: Settings.shotHotKey)
        }
        onChange?()
    }

    @objc private func botChanged() {
        guard let title = botPopup.titleOfSelectedItem, bots.contains(where: { $0.name == title }) else { return }
        Settings.defaultBot = title
        onChange?()
    }

    func update(bots: [BotInfo]) {
        self.bots = bots
        if window?.isVisible == true { reload() }
    }

    func show() {
        reload()
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
        window?.orderFrontRegardless()
    }
}

final class PermissionsWindowController: NSWindowController {
    private let accessibilityLabel = NSTextField(labelWithString: "")
    private let screenLabel = NSTextField(labelWithString: "")
    private let accessibilityButton = NSButton(title: "打开辅助功能设置", target: nil, action: nil)
    private let screenButton = NSButton(title: "请求屏幕录制权限", target: nil, action: nil)
    private var refreshTimer: Timer?

    convenience init() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 460, height: 230),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.title = "A2Orca 权限"
        window.isReleasedWhenClosed = false
        window.center()
        self.init(window: window)
        buildUI()
        refresh()
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            guard let self, self.window?.isVisible == true else { return }
            self.refresh()
        }
    }

    deinit { refreshTimer?.invalidate() }

    private func buildUI() {
        guard let window else { return }
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 14
        stack.translatesAutoresizingMaskIntoConstraints = false

        let intro = NSTextField(labelWithString: "两项权限都由系统授予，A2Orca 自己不写任何系统文件。系统设置里如果还留着旧的 A2Orca 条目，勾了也不生效（换包后签名变了）：先点「−」删掉旧条目，再用本窗口的按钮重新添加。辅助功能加完即时生效；屏幕录制要退出重开一次 A2Orca。")
        intro.font = NSFont.systemFont(ofSize: 11)
        intro.textColor = .secondaryLabelColor
        intro.lineBreakMode = .byWordWrapping
        intro.preferredMaxLayoutWidth = 400
        stack.addArrangedSubview(intro)

        accessibilityButton.target = self
        accessibilityButton.action = #selector(openAccessibility)
        screenButton.target = self
        screenButton.action = #selector(requestScreen)
        accessibilityButton.bezelStyle = .rounded
        screenButton.bezelStyle = .rounded

        let accessibilityRow = NSStackView(views: [accessibilityLabel, accessibilityButton])
        accessibilityRow.orientation = .horizontal
        accessibilityRow.spacing = 12
        accessibilityRow.alignment = .centerY

        let screenRow = NSStackView(views: [screenLabel, screenButton])
        screenRow.orientation = .horizontal
        screenRow.spacing = 12
        screenRow.alignment = .centerY

        accessibilityLabel.font = NSFont.systemFont(ofSize: 12)
        screenLabel.font = NSFont.systemFont(ofSize: 12)
        accessibilityLabel.widthAnchor.constraint(greaterThanOrEqualToConstant: 210).isActive = true
        screenLabel.widthAnchor.constraint(greaterThanOrEqualToConstant: 210).isActive = true

        stack.addArrangedSubview(accessibilityRow)
        stack.addArrangedSubview(screenRow)

        let usage = NSTextField(labelWithString: """
        辅助功能：读当前选中文字（读不到时退到模拟 ⌘C）。
        屏幕录制：框选截图（screencapture）。macOS 要求退出并重开 A2Orca 才生效。

        列表里旧的 A2Orca 条目是上一个包留下的，勾上也不生效：先删掉，再用上面的按钮重新加。
        同一个签名身份的包覆盖安装不需要重新授权；退回 ad-hoc 签名时才会每次都要重勾。
        """)
        usage.font = NSFont.systemFont(ofSize: 11)
        usage.textColor = .secondaryLabelColor
        usage.lineBreakMode = .byWordWrapping
        usage.preferredMaxLayoutWidth = 400
        stack.addArrangedSubview(usage)

        let content = NSView()
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: content.trailingAnchor, constant: -20),
            stack.topAnchor.constraint(equalTo: content.topAnchor, constant: 18),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: content.bottomAnchor, constant: -18),
        ])
        window.contentView = content
    }

    func refresh() {
        let accessibility = Permissions.accessibilityTrusted
        let screen = Permissions.screenCaptureGranted
        accessibilityLabel.stringValue = accessibility ? "✅ 辅助功能：已授权" : "⚠️ 辅助功能：未授权"
        screenLabel.stringValue = screen ? "✅ 屏幕录制：已授权" : "⚠️ 屏幕录制：未授权"
        accessibilityLabel.textColor = accessibility ? .labelColor : .systemOrange
        screenLabel.textColor = screen ? .labelColor : .systemOrange
        accessibilityButton.title = accessibility ? "打开辅助功能设置" : "去授权（辅助功能）"
        screenButton.title = screen ? "打开屏幕录制设置" : "请求屏幕录制权限"
    }

    @objc private func openAccessibility() {
        Permissions.promptAccessibilityIfNeeded()
        Permissions.openPane(accessibility: true)
        refresh()
    }

    @objc private func requestScreen() {
        _ = Permissions.requestScreenCaptureIfNeeded()
        Permissions.openPane(accessibility: false)
        refresh()
    }

    func show() {
        refresh()
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
        window?.orderFrontRegardless()
    }
}
