import AppKit

/// `--show` 跨进程叫窗口用的通知名（DistributedNotificationCenter）。
enum A2OrcaNotification {
    static let show = "com.onorca.entry.show"
}

/// 引导窗口为什么出现。日志里也用它，方便在没有 GUI 的环境里核对。
enum OnboardingReason: String {
    case firstRun
    case requested = "show"
    case statusItemOffScreen
}

/// 状态项到底在不在屏幕上。
///
/// 注意一：不能拿 `visibleFrame` 判——菜单栏在 `visibleFrame` 之外（visibleFrame 从菜单栏下沿开始），
/// 用它判断会把「正常显示」的项也判成看不见。这里用整块屏幕的 frame。
/// 注意二：菜单栏挤满时 macOS 会把项摆到屏幕边缘外（实测 AppKit frame 是 y 为负、只与屏幕重叠
/// 十几个点），所以要求九成宽高都落在屏幕内才算可见，不能只看「有没有一点交集」。
enum StatusItemVisibility {
    static func isVisible(
        itemFrame: CGRect,
        screenFrames: [CGRect],
        minimumRatio: CGFloat = 0.9
    ) -> Bool {
        guard itemFrame.width > 0, itemFrame.height > 0, !screenFrames.isEmpty else { return false }
        for screen in screenFrames {
            let hit = itemFrame.intersection(screen)
            if hit.isNull { continue }
            if hit.width >= itemFrame.width * minimumRatio && hit.height >= itemFrame.height * minimumRatio {
                return true
            }
        }
        return false
    }
}

/// 首启 / `--show` / 菜单栏图标被挤出去时打开的普通窗口。
/// 不依赖菜单栏图标，所以图标看不见时它仍然是入口。
final class OnboardingWindowController: NSWindowController, NSWindowDelegate {
    var onTryDispatch: (() -> Void)?
    var onOpenSettings: (() -> Void)?
    var onQuit: (() -> Void)?
    /// 由 AppDelegate 提供：状态项当前是否确定被挤到屏幕外。
    var isStatusItemOffScreen: (() -> Bool)?
    /// 由 AppDelegate 提供：当前热键注册错误（菜单栏图标被挤出屏幕时也能在引导窗口里看见）。
    var hotKeyErrorsProvider: (() -> [String])?
    var onRefresh: (() -> Void)?

    private let accessibilityLabel = NSTextField(labelWithString: "")
    private let screenCaptureLabel = NSTextField(labelWithString: "")
    private let accessibilityButton = NSButton(title: "去授权", target: nil, action: nil)
    private let screenCaptureButton = NSButton(title: "去授权", target: nil, action: nil)
    private let banner = NSStackView()
    private let hotKeyBanner = NSStackView()
    private let hotKeyBannerBody = NSTextField(wrappingLabelWithString: "")
    private let keyLine = NSTextField(wrappingLabelWithString: "")

    private var reason: OnboardingReason = .firstRun

    convenience init() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 480, height: 420),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.title = "A2Orca"
        window.isReleasedWhenClosed = false
        window.center()
        self.init(window: window)
        window.delegate = self
        buildUI()
        refresh()
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(appDidBecomeActive),
            name: NSApplication.didBecomeActiveNotification,
            object: nil
        )
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    // MARK: 界面

    private func buildUI() {
        guard let window else { return }

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false

        // 标题
        let icon = NSImageView()
        icon.image = NSApp.applicationIconImage
        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.widthAnchor.constraint(equalToConstant: 56).isActive = true
        icon.heightAnchor.constraint(equalToConstant: 56).isActive = true

        let title = NSTextField(labelWithString: "A2Orca")
        title.font = NSFont.systemFont(ofSize: 20, weight: .semibold)
        let subtitle = NSTextField(labelWithString: "选中文字、框选截图，一键送进 Orca 的某个 bot")
        subtitle.font = NSFont.systemFont(ofSize: 12)
        subtitle.textColor = .secondaryLabelColor
        let titleStack = NSStackView(views: [title, subtitle])
        titleStack.orientation = .vertical
        titleStack.alignment = .leading
        titleStack.spacing = 2

        let header = NSStackView(views: [icon, titleStack])
        header.orientation = .horizontal
        header.spacing = 12
        header.alignment = .centerY
        stack.addArrangedSubview(header)

        keyLine.font = NSFont.systemFont(ofSize: 13)
        keyLine.preferredMaxLayoutWidth = 440
        keyLine.textColor = .labelColor
        stack.addArrangedSubview(keyLine)

        // 菜单栏被挤出去的红色提示（平时隐藏）
        banner.orientation = .vertical
        banner.alignment = .leading
        banner.spacing = 4
        banner.wantsLayer = true
        banner.layer?.backgroundColor = NSColor.systemRed.withAlphaComponent(0.10).cgColor
        banner.layer?.cornerRadius = 8
        let bannerTitle = NSTextField(labelWithString: "菜单栏图标被挤到屏幕外了")
        bannerTitle.font = NSFont.systemFont(ofSize: 12, weight: .semibold)
        bannerTitle.textColor = .systemRed
        let bannerBody = NSTextField(wrappingLabelWithString: "菜单栏太满时 macOS 会把状态项摆到屏幕外，就看不到图标了。可以精简几个常驻读数（比如 Stats 的 CPU/GPU/RAM/SSD/传感器），或者完全不用图标——直接按热键，或者在终端跑 A2Orca --show 把这个窗口叫回来。")
        bannerBody.font = NSFont.systemFont(ofSize: 11)
        bannerBody.textColor = .systemRed
        bannerBody.preferredMaxLayoutWidth = 400
        banner.addArrangedSubview(bannerTitle)
        banner.addArrangedSubview(bannerBody)
        banner.edgeInsets = NSEdgeInsets(top: 8, left: 10, bottom: 8, right: 10)
        banner.isHidden = true
        stack.addArrangedSubview(banner)

        // 热键注册失败提示（平时隐藏）
        hotKeyBanner.orientation = .vertical
        hotKeyBanner.alignment = .leading
        hotKeyBanner.spacing = 4
        hotKeyBanner.wantsLayer = true
        hotKeyBanner.layer?.backgroundColor = NSColor.systemOrange.withAlphaComponent(0.12).cgColor
        hotKeyBanner.layer?.cornerRadius = 8
        let hotKeyBannerTitle = NSTextField(labelWithString: "部分全局热键注册失败")
        hotKeyBannerTitle.font = NSFont.systemFont(ofSize: 12, weight: .semibold)
        hotKeyBannerTitle.textColor = .systemOrange
        hotKeyBannerBody.font = NSFont.systemFont(ofSize: 11)
        hotKeyBannerBody.textColor = .labelColor
        hotKeyBannerBody.preferredMaxLayoutWidth = 400
        hotKeyBanner.addArrangedSubview(hotKeyBannerTitle)
        hotKeyBanner.addArrangedSubview(hotKeyBannerBody)
        hotKeyBanner.edgeInsets = NSEdgeInsets(top: 8, left: 10, bottom: 8, right: 10)
        hotKeyBanner.isHidden = true
        stack.addArrangedSubview(hotKeyBanner)

        // 权限
        let permissionTitle = NSTextField(labelWithString: "权限")
        permissionTitle.font = NSFont.systemFont(ofSize: 12, weight: .semibold)
        stack.addArrangedSubview(permissionTitle)

        for label in [accessibilityLabel, screenCaptureLabel] {
            label.font = NSFont.systemFont(ofSize: 12)
            label.widthAnchor.constraint(greaterThanOrEqualToConstant: 300).isActive = true
        }
        accessibilityButton.target = self
        accessibilityButton.action = #selector(grantAccessibility)
        screenCaptureButton.target = self
        screenCaptureButton.action = #selector(grantScreenCapture)
        accessibilityButton.bezelStyle = .rounded
        screenCaptureButton.bezelStyle = .rounded

        stack.addArrangedSubview(row(accessibilityLabel, accessibilityButton))
        stack.addArrangedSubview(row(screenCaptureLabel, screenCaptureButton))

        let permissionNote = NSTextField(wrappingLabelWithString: "授权在「系统设置 → 隐私与安全性」里完成。列表里如果还留着旧的 A2Orca 条目，那是上一个包留下的，勾上也不生效：先点「−」删掉，再用上面的「去授权」重新添加。辅助功能加完即时生效；屏幕录制要退出重开一次 A2Orca。")
        permissionNote.font = NSFont.systemFont(ofSize: 11)
        permissionNote.textColor = .secondaryLabelColor
        permissionNote.preferredMaxLayoutWidth = 440
        stack.addArrangedSubview(permissionNote)

        // 底部按钮
        let tryButton = NSButton(title: "试着派活", target: self, action: #selector(tryDispatch))
        tryButton.bezelStyle = .rounded
        let settingsButton = NSButton(title: "设置…", target: self, action: #selector(openSettings))
        settingsButton.bezelStyle = .rounded
        let quitButton = NSButton(title: "退出", target: self, action: #selector(quit))
        quitButton.bezelStyle = .rounded

        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        let actions = NSStackView(views: [tryButton, spacer, settingsButton, quitButton])
        actions.orientation = .horizontal
        actions.spacing = 8
        actions.alignment = .centerY
        stack.addArrangedSubview(actions)

        let content = NSView()
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
            stack.topAnchor.constraint(equalTo: content.topAnchor, constant: 20),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -20),
            actions.widthAnchor.constraint(equalTo: stack.widthAnchor),
        ])
        window.contentView = content
    }

    private func row(_ label: NSTextField, _ button: NSButton) -> NSView {
        let row = NSStackView(views: [label, button])
        row.orientation = .horizontal
        row.spacing = 10
        row.alignment = .centerY
        return row
    }

    // MARK: 状态刷新

    func refresh() {
        let accessibility = Permissions.accessibilityTrusted
        let screen = Permissions.screenCaptureGranted

        accessibilityLabel.stringValue = accessibility
            ? "✅ 辅助功能：已授权"
            : "⚠️ 辅助功能：未授权（读不到选中文字，面板里可以手输）"
        accessibilityLabel.textColor = accessibility ? .labelColor : .systemOrange
        accessibilityButton.title = accessibility ? "打开设置" : "去授权"

        screenCaptureLabel.stringValue = screen
            ? "✅ 屏幕录制：已授权"
            : "⚠️ 屏幕录制：未授权（框选截图不可用）"
        screenCaptureLabel.textColor = screen ? .labelColor : .systemOrange
        screenCaptureButton.title = screen ? "打开设置" : "去授权"

        let textKey = HotKeySpec.parse(Settings.textHotKey)?.display ?? Settings.textHotKey
        let shotKey = HotKeySpec.parse(Settings.shotHotKey)?.display ?? Settings.shotHotKey
        keyLine.stringValue = "选中文字按 \(textKey) 派活；框选截图按 \(shotKey)。热键是全局的，不用先打开这个窗口。"

        let offScreen = isStatusItemOffScreen?() ?? false
        banner.isHidden = !offScreen

        let hkErrors = hotKeyErrorsProvider?() ?? []
        hotKeyBanner.isHidden = hkErrors.isEmpty
        if !hkErrors.isEmpty {
            hotKeyBannerBody.stringValue = hkErrors.joined(separator: "\n") + "\n请点下方「设置…」更换不冲突的热键。"
        }

        fitToContent()
        if offScreen, window?.isVisible == true {
            window?.makeKeyAndOrderFront(nil)
        }
    }

    /// 红色提示出现/消失会改变内容高度，窗口跟着内容走（保持上边缘不动，别在屏幕上跳）。
    private func fitToContent() {
        guard let window, let content = window.contentView else { return }
        for _ in 0..<2 {
            content.layoutSubtreeIfNeeded()
            let size = content.fittingSize
            guard size.height >= 100 else { return }
            let current = window.frame.size
            if abs(current.height - size.height) < 0.5 && abs(current.width - size.width) < 0.5 { return }
            let top = window.frame.maxY
            window.setContentSize(size)
            window.setFrameOrigin(NSPoint(x: window.frame.minX, y: top - window.frame.height))
        }
    }

    // MARK: 显示

    func show(reason: OnboardingReason) {
        self.reason = reason
        refresh()
        NSApp.activate(ignoringOtherApps: true)
        if window?.isVisible != true {
            window?.center()
        }
        window?.makeKeyAndOrderFront(nil)
        window?.orderFrontRegardless()
        // 日志：无 GUI 环境里靠它核对窗口到底有没有被叫出来。
        NSLog("A2Orca guide window shown reason=%@", reason.rawValue)
    }

    func windowDidBecomeKey(_ notification: Notification) {
        refresh()
        onRefresh?()
    }

    @objc private func appDidBecomeActive() {
        guard window?.isVisible == true else { return }
        refresh()
        onRefresh?()
    }

    // MARK: 动作

    @objc private func grantAccessibility() {
        Permissions.promptAccessibilityIfNeeded()
        Permissions.openPane(accessibility: true)
        refresh()
    }

    @objc private func grantScreenCapture() {
        _ = Permissions.requestScreenCaptureIfNeeded()
        Permissions.openPane(accessibility: false)
        refresh()
    }

    @objc private func tryDispatch() {
        window?.orderOut(nil)
        onTryDispatch?()
    }

    @objc private func openSettings() {
        onOpenSettings?()
    }

    @objc private func quit() {
        onQuit?()
    }
}
