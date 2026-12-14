import AppKit

/// App 元信息（版本号与 Bundle ID）。
enum AppInfo {
    /// 直接跑裸二进制（没在 .app 里）时没有 Info.plist，退回 dev。
    static var version: String {
        (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "dev"
    }

    static let bundleIdentifier = "com.onorca.entry"
}

/// 用户设置（支持注入独立 `UserDefaults`，测试绝不污染真实偏好域）。
enum Settings {
    static var storage: UserDefaults = .standard

    /// 首启引导/控制台是否已经出现过。
    static var didOnboard: Bool {
        get { storage.bool(forKey: "didOnboard") }
        set { storage.set(newValue, forKey: "didOnboard") }
    }

    /// 是否在 Dock 显示图标（默认 true，可在控制台设置里随时切换并即时生效）。
    static var showInDock: Bool {
        get {
            if let existing = storage.object(forKey: "showInDock") as? Bool {
                return existing
            }
            return true
        }
        set {
            storage.set(newValue, forKey: "showInDock")
        }
    }

    /// 面板内按 Enter（或主发送按钮）时的默认投递方式：
    /// - true（默认）：新建独立会话（⌘Enter 复用固定入口会话）；
    /// - false：复用固定入口会话（⌘Enter 新建独立会话）。
    static var defaultNewChat: Bool {
        get {
            if let existing = storage.object(forKey: "defaultNewChat") as? Bool {
                return existing
            }
            return true
        }
        set {
            storage.set(newValue, forKey: "defaultNewChat")
        }
    }

    /// 兼容旧版的偏好默认 bot；新版本以桥 config.json 的 targetBot 为主。
    static var defaultBot: String? {
        get {
            guard let value = storage.string(forKey: "targetBot") else { return nil }
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        set {
            if let newValue, !newValue.isEmpty {
                storage.set(newValue, forKey: "targetBot")
            } else {
                storage.removeObject(forKey: "targetBot")
            }
        }
    }

    /// 面板里实际选中的 bot：优先桥的 config.json targetBot → 兼容旧偏好 defaultBot → 列表第一个。
    /// 配置里的 bot 已经被删掉时退到列表里存在的，不要拿一个发不出去的名字。
    static func initialBot(bots: [BotInfo], configured: String?) -> String {
        let candidates = [configured, defaultBot].compactMap { $0 }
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
