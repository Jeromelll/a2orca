import AppKit
import ApplicationServices
import CoreGraphics

/// AppShot 的窗口文字（AX）抓取状态。
/// `ok` 表示带回了非空文本；其余都是降级状态，截图照发、正文里保留明确标记。
enum AppShotAXStatus: String, Equatable {
    case ok = "ok"
    case notGranted = "ax_not_granted"
    case timeout = "ax_timeout"
    case unavailable = "ax_unavailable"
    case empty = "ax_empty"
    case noWindow = "ax_no_window"

    /// 面板截图 badge 上的短提示（`ok` 由调用方结合是否有文本决定）。
    var degradedBadgeHint: String? {
        switch self {
        case .ok:
            return "含窗口文字"
        case .notGranted:
            return "无窗口文字 · 未授权"
        case .timeout:
            return "无窗口文字 · 超时"
        case .unavailable:
            return "无窗口文字 · 不可用"
        case .empty:
            return "无窗口文字 · 空"
        case .noWindow:
            return nil
        }
    }
}

/// 纯数据 AX 节点：格式化与截断都在纯函数里完成，便于离屏单测。
struct AXNode: Equatable {
    let role: String
    /// AppKit 安全输入框的真实身份：role=AXTextField + subrole=AXSecureTextField。
    let subrole: String
    let title: String
    let value: String
    let description: String
    /// AXLink 的 AXURL 等链接目标；其它角色通常为空。
    let url: String
    let children: [AXNode]

    init(
        role: String,
        subrole: String = "",
        title: String = "",
        value: String = "",
        description: String = "",
        url: String = "",
        children: [AXNode] = []
    ) {
        self.role = role
        self.subrole = subrole
        self.title = title
        self.value = value
        self.description = description
        self.url = url
        self.children = children
    }
}

struct AXWindowTextFormatResult: Equatable {
    let text: String
    let truncated: Bool
    let originalCharCount: Int
    let renderedNodeCount: Int
    /// 真正带文字并输出成行的内容节点数；为 0 时采集器判 ax_empty，不把空壳窗口标成「含窗口文字」。
    let contentNodeCount: Int
}

/// AXSecureTextField 的密码值脱敏策略（采集时跳过读取，格式化时再做一层防御）。
enum AXSecureFieldPolicy {
    static let secureRole = "AXSecureTextField"
    static let secureSubrole = kAXSecureTextFieldSubrole as String
    /// 需要读取 AXSubrole 判断是否为真实密码框的角色（AppKit 密码框是 AXTextField + AXSecureTextField）。
    static let subroleSensitiveRoles: Set<String> = [
        "AXTextField",
        "AXTextArea",
        "AXComboBox",
        "AXSearchField",
        "AXSecureTextField",
    ]

    static func requiresSubroleCheck(role: String) -> Bool {
        subroleSensitiveRoles.contains(AXWindowTextFormatter.normalizeField(role, maxChars: 64))
    }

    static func shouldSkipValueRead(role: String, subrole: String = "") -> Bool {
        if AXWindowTextFormatter.normalizeField(role, maxChars: 64) == secureRole { return true }
        if AXWindowTextFormatter.normalizeField(subrole, maxChars: 64) == secureSubrole { return true }
        return false
    }

    static func sanitizedValue(role: String, subrole: String = "", value: String) -> String {
        shouldSkipValueRead(role: role, subrole: subrole) ? "" : value
    }
}

/// Chromium / Electron（Chrome、飞书、Slack、Cursor、VS Code 等）默认不暴露内容 AX 子树，
/// 需对目标 App 元素尝试打开 AXManualAccessibility / AXEnhancedUserInterface；失败静默忽略。
enum AXAccessibilityEnabler {
    static let attributeNames: [String] = ["AXManualAccessibility", "AXEnhancedUserInterface"]

    /// 依次把两个属性置 true；单个属性不支持/失败不影响其它属性，返回尝试结果供单测。
    static func enable<Element>(element: Element, setValue: (Element, String) -> Bool) -> [String: Bool] {
        var results: [String: Bool] = [:]
        for name in attributeNames {
            results[name] = setValue(element, name)
        }
        return results
    }

    /// 每次 Set 前重新计算剩余超时并刷新元素 messaging timeout；剩余预算耗尽后不再发 Set。
    static func enable<Element>(
        element: Element,
        remainingTimeout: () -> Float?,
        setTimeout: (Element, Float) -> Void,
        setValue: (Element, String) -> Bool
    ) -> [String: Bool] {
        var results: [String: Bool] = [:]
        for name in attributeNames {
            guard let timeout = remainingTimeout() else {
                results[name] = false
                continue
            }
            setTimeout(element, timeout)
            results[name] = setValue(element, name)
        }
        return results
    }
}

/// AX 文本树格式化器：输出给人和模型读的扁平可读文本流。
///
/// 设计要点：
/// - 只有真正带文字的节点才出行；空容器/纯包装层不出行但仍继续向下遍历。
/// - 不设固定深度截断；只受内容节点上限、字符上限和采集阶段的时间/访问节点预算约束。
/// - 容器不占内容节点预算；采集时对容器角色跳过 title/value/description/AXURL 读取。
/// - 每行只放可读文本（不做 `AXRole "title" desc="..."` 字段拼装，title/description 重复自动去掉），
///   AXLink 保留 URL；密码框继续脱敏。
enum AXWindowTextFormatter {
    static let defaultMaxNodes = 600
    static let defaultMaxChars = 8000
    static let defaultMaxFieldChars = 4000
    static let indentUnit = "  "

    /// 结构容器角色：本身不输出（即使带 title/desc 也不当正文），采集时跳过多余属性 IPC。
    static let containerRoles: Set<String> = [
        "AXWindow",
        "AXSheet",
        "AXDialog",
        "AXGroup",
        "AXScrollArea",
        "AXWebArea",
        "AXList",
        "AXOutline",
        "AXRow",
        "AXTable",
        "AXColumn",
        "AXSplitGroup",
        "AXToolbar",
        "AXTabGroup",
        "AXBrowser",
        "AXRadioGroup",
        "AXApplication",
    ]

    /// 明确视为噪音的角色：不读属性也不输出，但仍继续向下找可读子节点。
    static let ignoredRoles: Set<String> = [
        "AXUnknown",
        "AXMenuBar",
        "AXMenuBarItem",
        "AXMenu",
        "AXScrollBar",
        "AXValueIndicator",
        "AXSplitter",
        "AXGrowArea",
        "AXRuler",
        "AXListMarker",
    ]

    /// 已知文本承载/交互角色（用于语义化拼接与测试断言；未知角色带文字时同样输出）。
    static let contentRoles: Set<String> = [
        "AXStaticText",
        "AXHeading",
        "AXLink",
        "AXButton",
        "AXTextField",
        "AXTextArea",
        "AXSecureTextField",
        "AXComboBox",
        "AXCheckBox",
        "AXRadioButton",
        "AXParagraph",
        "AXCell",
        "AXPopUpButton",
        "AXMenuItem",
        "AXMenuButton",
        "AXImage",
        "AXSlider",
        "AXDisclosureTriangle",
        "AXDateField",
        "AXIncrementor",
        "AXSearchField",
    ]

    /// 容器/噪音角色在采集阶段直接跳过 title/value/description/AXURL 读取。
    static func shouldSkipAttributes(role: String) -> Bool {
        let clean = normalizeField(role, maxChars: 64)
        return containerRoles.contains(clean) || ignoredRoles.contains(clean)
    }

    /// 空白规范化 + 单行化 + 按 Character 安全截断（超长末尾补 `…`）。
    static func normalizeField(_ raw: String, maxChars: Int = defaultMaxFieldChars) -> String {
        guard maxChars > 0 else { return "" }
        var collapsed = ""
        collapsed.reserveCapacity(min(raw.count, maxChars + 1))
        var pendingSpace = false
        for scalar in raw.unicodeScalars {
            if scalar.properties.isWhitespace || CharacterSet.controlCharacters.contains(scalar) {
                if !collapsed.isEmpty { pendingSpace = true }
                continue
            }
            if pendingSpace {
                collapsed.append(" ")
                pendingSpace = false
            }
            collapsed.unicodeScalars.append(scalar)
        }
        if collapsed.count <= maxChars { return collapsed }
        let prefix = String(collapsed.prefix(max(0, maxChars - 1)))
        return prefix + "…"
    }

    private static func normalizeURL(_ raw: String, maxChars: Int = 1000) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        s = s.replacingOccurrences(of: "\n", with: "")
        s = s.replacingOccurrences(of: "\r", with: "")
        if s.count > maxChars { s = String(s.prefix(maxChars)) + "…" }
        return s
    }

    static func isContentNode(
        role: String,
        subrole: String = "",
        title: String,
        value: String,
        description: String,
        url: String = "",
        maxFieldChars: Int = defaultMaxFieldChars
    ) -> Bool {
        let cleanRole = normalizeField(role, maxChars: 64)
        if cleanRole.isEmpty || ignoredRoles.contains(cleanRole) || containerRoles.contains(cleanRole) {
            return false
        }
        if !normalizeField(title, maxChars: maxFieldChars).isEmpty { return true }
        let safeValue = AXSecureFieldPolicy.sanitizedValue(role: cleanRole, subrole: subrole, value: value)
        if !normalizeField(safeValue, maxChars: maxFieldChars).isEmpty { return true }
        if !normalizeField(description, maxChars: maxFieldChars).isEmpty { return true }
        if cleanRole == "AXLink" && !normalizeURL(url).isEmpty { return true }
        // 密码框只有脱敏后的值：仍视作内容节点（占一行「密码输入框」提示），但绝不读取/输出密码。
        if AXSecureFieldPolicy.shouldSkipValueRead(role: cleanRole, subrole: subrole) && !value.isEmpty { return true }
        return false
    }

    /// 去重拼接：完全相同或一方包含另一方的重复片段只保留更长的那个。
    private static func mergeParts(_ rawParts: [String]) -> String {
        var parts: [String] = []
        for raw in rawParts {
            let p = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if p.isEmpty { continue }
            if parts.contains(p) { continue }
            if let idx = parts.firstIndex(where: { $0.contains(p) || p.contains($0) }) {
                if p.count > parts[idx].count { parts[idx] = p }
                continue
            }
            parts.append(p)
        }
        return parts.joined(separator: " · ")
    }

    /// 单节点可读文本行（空容器/无文字返回空串）。
    static func formatLine(for node: AXNode, maxFieldChars: Int = defaultMaxFieldChars) -> String {
        let roleRaw = normalizeField(node.role, maxChars: 64)
        let role = roleRaw.isEmpty ? "AXUnknown" : roleRaw
        let subrole = normalizeField(node.subrole, maxChars: 64)
        if ignoredRoles.contains(role) || containerRoles.contains(role) { return "" }
        let title = normalizeField(node.title, maxChars: maxFieldChars)
        let rawValue = normalizeField(node.value, maxChars: maxFieldChars)
        let value = normalizeField(
            AXSecureFieldPolicy.sanitizedValue(role: role, subrole: subrole, value: rawValue),
            maxChars: maxFieldChars
        )
        let description = normalizeField(node.description, maxChars: maxFieldChars)
        let url = role == "AXLink" ? normalizeURL(node.url) : ""

        if AXSecureFieldPolicy.shouldSkipValueRead(role: role, subrole: subrole) {
            let label = mergeParts([title, description])
            if !label.isEmpty {
                return rawValue.isEmpty ? label : "\(label)（已脱敏）"
            }
            if !rawValue.isEmpty || !description.isEmpty || !title.isEmpty {
                return "（密码输入框，已脱敏）"
            }
            return ""
        }

        switch role {
        case "AXHeading":
            // AXHeading 的 value 通常是标题级别数字（1/2/3），不要把数字当正文。
            let numericValue = !value.isEmpty && value.allSatisfy { $0.isNumber }
            let parts = [title, description, numericValue ? "" : value]
            return mergeParts(parts)
        case "AXStaticText", "AXParagraph", "AXCell":
            // value 是正文主体，title/description 只在不重复时补充。
            return mergeParts([value, title, description])
        case "AXLink":
            let text = mergeParts([title, description, value])
            if url.isEmpty { return text }
            if text.isEmpty { return url }
            if text == url || text.contains(url) { return text }
            return "\(text)（\(url)）"
        case "AXImage":
            return mergeParts([description, title, value])
        case "AXTextField", "AXTextArea", "AXComboBox", "AXSearchField", "AXDateField":
            let label = mergeParts([title, description])
            if !value.isEmpty {
                if label.isEmpty { return value }
                if label == value || label.contains(value) { return label }
                if value.contains(label) { return value }
                return "\(label)：\(value)"
            }
            return label
        case "AXPopUpButton", "AXSlider", "AXIncrementor":
            let label = mergeParts([title, description])
            if !value.isEmpty {
                if label.isEmpty { return value }
                if label == value || label.contains(value) { return label }
                return "\(label)：\(value)"
            }
            return label
        default:
            return mergeParts([title, value, description])
        }
    }

    /// 字符截断：最终文本总字符数不超过 `maxChars`，超限时追加 Alma 风格标记。
    static func truncateWithMarker(_ text: String, maxChars: Int) -> (text: String, kept: Int, original: Int) {
        let original = text.count
        guard original > maxChars else { return (text, original, original) }
        guard maxChars > 0 else { return ("", 0, original) }
        var kept = max(0, maxChars - 24)
        for _ in 0..<10 {
            let marker = "\n…（窗口文字过长已截断：原 \(original) 字，保留前 \(kept) 字）"
            let next = max(0, maxChars - marker.count)
            if next == kept { break }
            kept = next
        }
        var marker = "\n…（窗口文字过长已截断：原 \(original) 字，保留前 \(kept) 字）"
        if kept <= 0 || marker.count > maxChars {
            let prefix = String(text.prefix(maxChars))
            return (prefix, prefix.count, original)
        }
        var prefix = String(text.prefix(kept))
        if prefix.count + marker.count > maxChars {
            let overflow = prefix.count + marker.count - maxChars
            kept = max(0, kept - overflow)
            marker = "\n…（窗口文字过长已截断：原 \(original) 字，保留前 \(kept) 字）"
            if kept <= 0 || kept + marker.count > maxChars {
                let fallback = String(text.prefix(maxChars))
                return (fallback, fallback.count, original)
            }
            prefix = String(text.prefix(kept))
        }
        return (prefix + marker, kept, original)
    }

    /// 无深度硬上限的扁平文本格式化：按 DOM/AX 先序输出内容节点，容器只决定缩进层级（最多 2 级）。
    /// `trailingNote` 由采集器在时间/访问节点预算耗尽时传入，用于记录剩余分支。
    static func format(
        root: AXNode,
        maxNodes: Int = defaultMaxNodes,
        maxChars: Int = defaultMaxChars,
        maxFieldChars: Int = defaultMaxFieldChars,
        trailingNote: String? = nil
    ) -> AXWindowTextFormatResult {
        var lines: [String] = []
        var contentNodes = 0
        var nodeTruncated = false
        var stopped = false
        // (node, 已输出内容祖先数, 祖先文本集合) — 显式栈，避免深层树递归栈溢出。
        var stack: [(node: AXNode, contentAncestors: Int, ancestorTexts: Set<String>)] = [
            (root, 0, []),
        ]
        while let item = stack.popLast() {
            if stopped { break }
            let node = item.node
            let role = normalizeField(node.role, maxChars: 64)
            let skipRole = ignoredRoles.contains(role) || containerRoles.contains(role)
            var emitted = false
            var emittedNorm = ""
            if !skipRole {
                let line = formatLine(for: node, maxFieldChars: maxFieldChars)
                let hasMeaningfulChar = line.contains { $0.isLetter || $0.isNumber }
                if !line.isEmpty && hasMeaningfulChar {
                    let norm = normalizeField(line, maxChars: 500).lowercased()
                    let duplicateOfAncestor = role == "AXStaticText"
                        && item.ancestorTexts.contains(where: { $0.contains(norm) })
                    if !duplicateOfAncestor {
                        if contentNodes >= maxNodes {
                            nodeTruncated = true
                            stopped = true
                            break
                        }
                        contentNodes += 1
                        let indent = String(repeating: indentUnit, count: min(item.contentAncestors, 2))
                        lines.append(indent + line)
                        emitted = true
                        emittedNorm = norm
                    }
                }
            }
            let childAncestors = item.contentAncestors + (emitted ? 1 : 0)
            var childTexts = item.ancestorTexts
            if emitted && !emittedNorm.isEmpty { childTexts.insert(emittedNorm) }
            for child in node.children.reversed() {
                stack.append((child, childAncestors, childTexts))
            }
        }

        if nodeTruncated {
            lines.append("…（窗口文字超过 \(maxNodes) 个文本节点，已截断）")
        }
        if let trailingNote, !trailingNote.isEmpty {
            lines.append(trailingNote)
        }
        let raw = lines.joined(separator: "\n")
        let original = raw.count
        if original > maxChars {
            let cut = truncateWithMarker(raw, maxChars: maxChars)
            return AXWindowTextFormatResult(
                text: cut.text,
                truncated: true,
                originalCharCount: original,
                renderedNodeCount: contentNodes,
                contentNodeCount: contentNodes
            )
        }
        let extraTruncated = !(trailingNote ?? "").isEmpty
        return AXWindowTextFormatResult(
            text: raw,
            truncated: nodeTruncated || extraTruncated,
            originalCharCount: original,
            renderedNodeCount: contentNodes,
            contentNodeCount: contentNodes
        )
    }
}

/// 纯窗口匹配：标题精确（空白规范化）优先；多个同名时按 bounds 最近；没有标题匹配时按 bounds 容差匹配。
struct AXWindowCandidateInfo: Equatable {
    let title: String
    let bounds: CGRect
}

enum AXWindowMatcher {
    static let defaultBoundsTolerance: CGFloat = 24

    static func normalizedTitle(_ raw: String) -> String {
        AXWindowTextFormatter.normalizeField(raw, maxChars: 500)
    }

    static func boundsDistance(_ a: CGRect, _ b: CGRect) -> CGFloat? {
        guard a.width > 0, a.height > 0, b.width > 0, b.height > 0 else { return nil }
        return max(
            abs(a.minX - b.minX),
            abs(a.minY - b.minY),
            abs(a.width - b.width),
            abs(a.height - b.height)
        )
    }

    static func matchIndex(
        targetTitle: String,
        targetBounds: CGRect,
        candidates: [AXWindowCandidateInfo],
        boundsTolerance: CGFloat = defaultBoundsTolerance
    ) -> Int? {
        guard !candidates.isEmpty else { return nil }
        let wantedTitle = normalizedTitle(targetTitle)
        if !wantedTitle.isEmpty {
            let matches = candidates.enumerated().filter { normalizedTitle($0.element.title) == wantedTitle }
            if matches.count == 1 { return matches[0].offset }
            if matches.count > 1 {
                return matches.min { lhs, rhs in
                    let dl = boundsDistance(targetBounds, lhs.element.bounds) ?? .greatestFiniteMagnitude
                    let dr = boundsDistance(targetBounds, rhs.element.bounds) ?? .greatestFiniteMagnitude
                    return dl < dr
                }?.offset
            }
        }
        guard targetBounds.width > 0, targetBounds.height > 0 else { return nil }
        var best: (index: Int, distance: CGFloat)?
        for (index, candidate) in candidates.enumerated() {
            guard let distance = boundsDistance(targetBounds, candidate.bounds), distance <= boundsTolerance else { continue }
            if best == nil || distance < best!.distance {
                best = (index, distance)
            }
        }
        return best?.index
    }

    /// 匹配不到窗口列表时的兜底：只有焦点窗口标题与目标标题一致才采用。
    static func focusedFallbackMatches(targetTitle: String, focusedTitle: String) -> Bool {
        let target = normalizedTitle(targetTitle)
        guard !target.isEmpty else { return false }
        return normalizedTitle(focusedTitle) == target
    }
}

struct AXCaptureTarget: Equatable {
    let pid: pid_t
    let windowTitle: String
    let windowBounds: CGRect
    let appName: String
    let bundleId: String
}

struct AXCaptureResult: Equatable {
    let status: AppShotAXStatus
    let text: String
}

struct AXWindowSnapshot: Equatable {
    let title: String
    let bounds: CGRect
    let root: AXNode
    /// 采集预算耗尽时记录的「还有 N 个分支未读取」等尾注。
    var traversalNote: String? = nil
}

enum AXFetchResult: Equatable {
    case success(windows: [AXWindowSnapshot], focused: AXWindowSnapshot?)
    case timeout
    case unavailable
}

protocol AXWindowBackend {
    /// 真实 AX 后端为 true；离屏注入的假后端为 false（这样 `.prohibited` 下仍可单测逻辑）。
    var isLive: Bool { get }
    func isAccessibilityTrusted() -> Bool
    func fetchWindows(
        target: AXCaptureTarget,
        deadline: Date,
        cancellation: ReadCancellationToken,
        axTimeout: Float
    ) -> AXFetchResult
}

/// 真实 AX 抓取：只读目标 App 的窗口列表标题/几何用于定位与目标窗口子树内容，不读其他 App 或全局屏幕。
struct LiveAXWindowBackend: AXWindowBackend {
    var isLive: Bool { true }

    func isAccessibilityTrusted() -> Bool {
        Permissions.accessibilityTrusted
    }

    private enum ReadStop: Error {
        case timeout
        case unavailable
        case cancelled
    }

    private enum TreeLimits {
        static let maxVisitedNodes = 12000
        static let maxContentNodes = AXWindowTextFormatter.defaultMaxNodes
    }

    func fetchWindows(
        target: AXCaptureTarget,
        deadline: Date,
        cancellation: ReadCancellationToken,
        axTimeout: Float
    ) -> AXFetchResult {
        guard !AppProcessGuard.isProhibited else { return .unavailable }
        guard !cancellation.isCancelled, Date() < deadline else { return .timeout }
        let appElement = AXUIElementCreateApplication(target.pid)
        AXUIElementSetMessagingTimeout(appElement, axTimeout)
        // Chromium/Electron 默认只暴露窗口壳，先尝试打开内容 AX 访问；非 Chromium App 返回不支持时静默忽略。
        _ = AXAccessibilityEnabler.enable(element: appElement) { element, attribute in
            AXUIElementSetAttributeValue(element, attribute as CFString, kCFBooleanTrue as CFTypeRef) == .success
        }
        do {
            try checkStop(status: .success, deadline: deadline, cancellation: cancellation)
            var windowsRef: CFTypeRef?
            let windowsStatus = AXUIElementCopyAttributeValue(
                appElement,
                kAXWindowsAttribute as CFString,
                &windowsRef
            )
            try checkStop(status: windowsStatus, deadline: deadline, cancellation: cancellation)
            var windowElements: [AXUIElement] = []
            if windowsStatus == .success {
                windowElements = elements(from: windowsRef)
            }

            var candidates: [AXWindowCandidateInfo] = []
            candidates.reserveCapacity(windowElements.count)
            for element in windowElements {
                try checkStop(status: .success, deadline: deadline, cancellation: cancellation)
                AXUIElementSetMessagingTimeout(element, axTimeout)
                let title = try copyString(element, kAXTitleAttribute as CFString, deadline: deadline, cancellation: cancellation, axTimeout: axTimeout)
                let frame = try copyFrame(element, deadline: deadline, cancellation: cancellation, axTimeout: axTimeout)
                candidates.append(AXWindowCandidateInfo(title: title, bounds: frame))
            }

            var selectedElement: AXUIElement?
            var selectedTitle = ""
            var selectedBounds = CGRect.zero
            if let index = AXWindowMatcher.matchIndex(
                targetTitle: target.windowTitle,
                targetBounds: target.windowBounds,
                candidates: candidates
            ), index < windowElements.count {
                selectedElement = windowElements[index]
                selectedTitle = candidates[index].title
                selectedBounds = candidates[index].bounds
            } else {
                var focusedRef: CFTypeRef?
                let focusedStatus = AXUIElementCopyAttributeValue(
                    appElement,
                    kAXFocusedWindowAttribute as CFString,
                    &focusedRef
                )
                try checkStop(status: focusedStatus, deadline: deadline, cancellation: cancellation)
                if focusedStatus == .success,
                   let focusedRef,
                   CFGetTypeID(focusedRef) == AXUIElementGetTypeID() {
                    let focusedElement = focusedRef as! AXUIElement
                    AXUIElementSetMessagingTimeout(focusedElement, axTimeout)
                    let focusedTitle = try copyString(
                        focusedElement,
                        kAXTitleAttribute as CFString,
                        deadline: deadline,
                        cancellation: cancellation,
                        axTimeout: axTimeout
                    )
                    if AXWindowMatcher.focusedFallbackMatches(targetTitle: target.windowTitle, focusedTitle: focusedTitle) {
                        selectedElement = focusedElement
                        selectedTitle = focusedTitle
                        selectedBounds = try copyFrame(focusedElement, deadline: deadline, cancellation: cancellation, axTimeout: axTimeout)
                    }
                }
            }

            guard let selectedElement else { return .unavailable }
            let built = try buildTree(
                element: selectedElement,
                deadline: deadline,
                cancellation: cancellation,
                axTimeout: axTimeout
            )
            let snapshot = AXWindowSnapshot(
                title: selectedTitle,
                bounds: selectedBounds,
                root: built.root,
                traversalNote: built.note
            )
            return .success(windows: [snapshot], focused: nil)
        } catch ReadStop.timeout {
            return .timeout
        } catch ReadStop.cancelled {
            return .timeout
        } catch {
            return .unavailable
        }
    }

    private func checkStop(status: AXError, deadline: Date, cancellation: ReadCancellationToken) throws {
        if cancellation.isCancelled { throw ReadStop.cancelled }
        if Date() >= deadline { throw ReadStop.timeout }
        if status == .cannotComplete { throw ReadStop.timeout }
        if status == .apiDisabled { throw ReadStop.unavailable }
    }

    private func elements(from value: CFTypeRef?) -> [AXUIElement] {
        guard let value, CFGetTypeID(value) == CFArrayGetTypeID() else { return [] }
        let array = value as! CFArray
        let count = CFArrayGetCount(array)
        var result: [AXUIElement] = []
        result.reserveCapacity(count)
        for index in 0..<count {
            guard let raw = CFArrayGetValueAtIndex(array, index) else { continue }
            let element = Unmanaged<AXUIElement>.fromOpaque(raw).takeUnretainedValue()
            result.append(element)
        }
        return result
    }

    private func stringValue(from value: CFTypeRef?) -> String {
        guard let value else { return "" }
        if let string = value as? String { return string }
        if let attributed = value as? NSAttributedString { return attributed.string }
        if let number = value as? NSNumber { return number.stringValue }
        if let url = value as? URL { return url.absoluteString }
        return ""
    }

    private func clippedRaw(_ raw: String, limit: Int = 6000) -> String {
        if raw.count <= limit { return raw }
        return String(raw.prefix(limit))
    }

    private func copyString(
        _ element: AXUIElement,
        _ attribute: CFString,
        deadline: Date,
        cancellation: ReadCancellationToken,
        axTimeout: Float
    ) throws -> String {
        try checkStop(status: .success, deadline: deadline, cancellation: cancellation)
        AXUIElementSetMessagingTimeout(element, axTimeout)
        var ref: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(element, attribute, &ref)
        try checkStop(status: status, deadline: deadline, cancellation: cancellation)
        guard status == .success else { return "" }
        return clippedRaw(stringValue(from: ref))
    }

    private func copyFrame(
        _ element: AXUIElement,
        deadline: Date,
        cancellation: ReadCancellationToken,
        axTimeout: Float
    ) throws -> CGRect {
        try checkStop(status: .success, deadline: deadline, cancellation: cancellation)
        var posRef: CFTypeRef?
        let posStatus = AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &posRef)
        try checkStop(status: posStatus, deadline: deadline, cancellation: cancellation)
        var sizeRef: CFTypeRef?
        let sizeStatus = AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeRef)
        try checkStop(status: sizeStatus, deadline: deadline, cancellation: cancellation)
        var origin = CGPoint.zero
        var size = CGSize.zero
        if posStatus == .success, let posRef, CFGetTypeID(posRef) == AXValueGetTypeID() {
            _ = AXValueGetValue(posRef as! AXValue, .cgPoint, &origin)
        }
        if sizeStatus == .success, let sizeRef, CFGetTypeID(sizeRef) == AXValueGetTypeID() {
            _ = AXValueGetValue(sizeRef as! AXValue, .cgSize, &size)
        }
        return CGRect(origin: origin, size: size)
    }

    private func children(of element: AXUIElement, deadline: Date, cancellation: ReadCancellationToken, axTimeout: Float) throws -> [AXUIElement] {
        try checkStop(status: .success, deadline: deadline, cancellation: cancellation)
        AXUIElementSetMessagingTimeout(element, axTimeout)
        var ref: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &ref)
        try checkStop(status: status, deadline: deadline, cancellation: cancellation)
        guard status == .success else { return [] }
        return elements(from: ref)
    }

    private struct NodeFrame {
        let element: AXUIElement
        let role: String
        let subrole: String
        let title: String
        let value: String
        let description: String
        let url: String
        var expanded = false
        var pendingChildren: [AXUIElement] = []
        var childNodes: [AXNode] = []
    }

    private struct BuiltTree {
        let root: AXNode
        let note: String?
    }

    /// 无固定深度上限的迭代 DFS：按时间/访问节点/内容节点预算完整遍历；
    /// 容器角色跳过多余属性读取且不占内容节点预算；预算耗尽时记录剩余分支数。
    private func buildTree(
        element: AXUIElement,
        deadline: Date,
        cancellation: ReadCancellationToken,
        axTimeout: Float
    ) throws -> BuiltTree {
        var visited = 0
        var contentNodes = 0
        var stopNote: String? = nil
        var stack: [NodeFrame] = []

        func pendingBranches(extra: Int = 0) -> Int {
            var count = extra
            for frame in stack {
                count += 1
                count += frame.pendingChildren.count
                if !frame.expanded { count += 1 }
            }
            return max(count, extra)
        }

        func budgetNote(extra: Int = 0) -> String {
            "…（AX 遍历达到时间预算，还有 \(pendingBranches(extra: extra)) 个分支未读取）"
        }

        func readNodeMeta(_ el: AXUIElement) throws -> (role: String, subrole: String, title: String, value: String, description: String, url: String, isContent: Bool) {
            let role = try copyString(el, kAXRoleAttribute as CFString, deadline: deadline, cancellation: cancellation, axTimeout: axTimeout)
            if AXWindowTextFormatter.shouldSkipAttributes(role: role) {
                return (role, "", "", "", "", "", false)
            }
            let subrole = AXSecureFieldPolicy.requiresSubroleCheck(role: role)
                ? try copyString(el, kAXSubroleAttribute as CFString, deadline: deadline, cancellation: cancellation, axTimeout: axTimeout)
                : ""
            let title = try copyString(el, kAXTitleAttribute as CFString, deadline: deadline, cancellation: cancellation, axTimeout: axTimeout)
            let value: String
            if AXSecureFieldPolicy.shouldSkipValueRead(role: role, subrole: subrole) {
                value = ""
            } else {
                value = try copyString(el, kAXValueAttribute as CFString, deadline: deadline, cancellation: cancellation, axTimeout: axTimeout)
            }
            let description = try copyString(el, kAXDescriptionAttribute as CFString, deadline: deadline, cancellation: cancellation, axTimeout: axTimeout)
            let url = AXWindowTextFormatter.normalizeField(role, maxChars: 64) == "AXLink"
                ? try copyString(el, "AXURL" as CFString, deadline: deadline, cancellation: cancellation, axTimeout: axTimeout)
                : ""
            let isContent = AXWindowTextFormatter.isContentNode(
                role: role,
                subrole: subrole,
                title: title,
                value: value,
                description: description,
                url: url
            )
            return (role, subrole, title, value, description, url, isContent)
        }

        visited += 1
        let rootMeta = try readNodeMeta(element)
        if rootMeta.isContent { contentNodes += 1 }
        stack.append(NodeFrame(
            element: element,
            role: rootMeta.role,
            subrole: rootMeta.subrole,
            title: rootMeta.title,
            value: rootMeta.value,
            description: rootMeta.description,
            url: rootMeta.url
        ))
        var rootNode: AXNode? = nil

        while !stack.isEmpty {
            if cancellation.isCancelled { throw ReadStop.cancelled }
            if Date() >= deadline {
                stopNote = budgetNote()
                break
            }
            let topIndex = stack.count - 1
            if !stack[topIndex].expanded {
                stack[topIndex].expanded = true
                do {
                    let childEls = try children(
                        of: stack[topIndex].element,
                        deadline: deadline,
                        cancellation: cancellation,
                        axTimeout: axTimeout
                    )
                    stack[topIndex].pendingChildren = Array(childEls.reversed())
                } catch ReadStop.timeout {
                    stopNote = budgetNote()
                    break
                } catch ReadStop.cancelled {
                    throw ReadStop.cancelled
                } catch {
                    throw error
                }
            }
            if let childEl = stack[topIndex].pendingChildren.popLast() {
                if visited >= TreeLimits.maxVisitedNodes {
                    stopNote = "…（AX 节点超过 \(TreeLimits.maxVisitedNodes) 个，已截断，还有 \(pendingBranches(extra: 1)) 个分支未读取）"
                    break
                }
                if Date() >= deadline {
                    stopNote = budgetNote(extra: 1)
                    break
                }
                visited += 1
                let meta: (role: String, subrole: String, title: String, value: String, description: String, url: String, isContent: Bool)
                do {
                    meta = try readNodeMeta(childEl)
                } catch ReadStop.timeout {
                    stopNote = budgetNote(extra: 1)
                    break
                } catch ReadStop.cancelled {
                    throw ReadStop.cancelled
                } catch {
                    throw error
                }
                if meta.isContent {
                    if contentNodes >= TreeLimits.maxContentNodes {
                        stopNote = "…（窗口文字超过 \(TreeLimits.maxContentNodes) 个文本节点，已截断，还有 \(pendingBranches(extra: 1)) 个分支未读取）"
                        break
                    }
                    contentNodes += 1
                }
                stack.append(NodeFrame(
                    element: childEl,
                    role: meta.role,
                    subrole: meta.subrole,
                    title: meta.title,
                    value: meta.value,
                    description: meta.description,
                    url: meta.url
                ))
            } else {
                let frame = stack.removeLast()
                let node = AXNode(
                    role: frame.role,
                    subrole: frame.subrole,
                    title: frame.title,
                    value: frame.value,
                    description: frame.description,
                    url: frame.url,
                    children: frame.childNodes
                )
                if stack.isEmpty {
                    rootNode = node
                } else {
                    stack[stack.count - 1].childNodes.append(node)
                }
            }
        }

        if rootNode == nil {
            var collapsed: AXNode? = nil
            for frame in stack.reversed() {
                var children = frame.childNodes
                if let collapsed { children.append(collapsed) }
                collapsed = AXNode(
                    role: frame.role,
                    subrole: frame.subrole,
                    title: frame.title,
                    value: frame.value,
                    description: frame.description,
                    url: frame.url,
                    children: children
                )
            }
            rootNode = collapsed
        }
        return BuiltTree(root: rootNode ?? AXNode(role: "AXUnknown"), note: stopNote)
    }
}


/// AX 文本采集器：权限检查 → 目标窗口匹配（含 focusedWindow 标题兜底）→ 格式化 → 降级状态。
enum AXWindowTextCollector {
    static let defaultBudget: TimeInterval = 0.8
    static let defaultAXTimeout: Float = 0.25
    static let defaultMaxNodes = AXWindowTextFormatter.defaultMaxNodes
    static let defaultMaxChars = AXWindowTextFormatter.defaultMaxChars

    static func collect(
        target: AXCaptureTarget?,
        backend: AXWindowBackend = LiveAXWindowBackend(),
        cancellation: ReadCancellationToken = ReadCancellationToken(),
        budget: TimeInterval = defaultBudget,
        now: @escaping () -> Date = Date.init
    ) -> AXCaptureResult {
        guard let target else {
            return AXCaptureResult(status: .noWindow, text: "")
        }
        if cancellation.isCancelled {
            return AXCaptureResult(status: .timeout, text: "")
        }
        if backend.isLive && AppProcessGuard.isProhibited {
            return AXCaptureResult(status: .unavailable, text: "")
        }
        guard backend.isAccessibilityTrusted() else {
            return AXCaptureResult(status: .notGranted, text: "")
        }
        let clampedBudget = min(max(0, budget), defaultBudget)
        guard clampedBudget > 0 else {
            return AXCaptureResult(status: .timeout, text: "")
        }
        let deadline = now().addingTimeInterval(clampedBudget)
        let fetched = backend.fetchWindows(
            target: target,
            deadline: deadline,
            cancellation: cancellation,
            axTimeout: defaultAXTimeout
        )
        switch fetched {
        case .timeout:
            return AXCaptureResult(status: .timeout, text: "")
        case .unavailable:
            return AXCaptureResult(status: .unavailable, text: "")
        case .success(let windows, let focused):
            if cancellation.isCancelled { return AXCaptureResult(status: .timeout, text: "") }
            let candidates = windows.map { AXWindowCandidateInfo(title: $0.title, bounds: $0.bounds) }
            var selected: AXWindowSnapshot?
            if let index = AXWindowMatcher.matchIndex(
                targetTitle: target.windowTitle,
                targetBounds: target.windowBounds,
                candidates: candidates
            ), index < windows.count {
                selected = windows[index]
            } else if let focused,
                      AXWindowMatcher.focusedFallbackMatches(targetTitle: target.windowTitle, focusedTitle: focused.title) {
                selected = focused
            }
            guard let snapshot = selected else {
                return AXCaptureResult(status: .unavailable, text: "")
            }
            let formatted = AXWindowTextFormatter.format(
                root: snapshot.root,
                maxNodes: defaultMaxNodes,
                maxChars: defaultMaxChars,
                trailingNote: snapshot.traversalNote
            )
            if cancellation.isCancelled {
                return AXCaptureResult(status: .timeout, text: "")
            }
            if formatted.contentNodeCount == 0
                || formatted.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return AXCaptureResult(status: .empty, text: "")
            }
            return AXCaptureResult(status: .ok, text: formatted.text)
        }
    }
}
