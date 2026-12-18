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
    let title: String
    let value: String
    let description: String
    let children: [AXNode]

    init(
        role: String,
        title: String = "",
        value: String = "",
        description: String = "",
        children: [AXNode] = []
    ) {
        self.role = role
        self.title = title
        self.value = value
        self.description = description
        self.children = children
    }
}

struct AXWindowTextFormatResult: Equatable {
    let text: String
    let truncated: Bool
    let originalCharCount: Int
    let renderedNodeCount: Int
    /// 真正带文字的非容器节点数；为 0 时采集器判 ax_empty，不把空壳窗口标成「含窗口文字」。
    let contentNodeCount: Int
}

/// AXSecureTextField 的密码值脱敏策略（采集时跳过读取，格式化时再做一层防御）。
enum AXSecureFieldPolicy {
    static let secureRole = "AXSecureTextField"

    static func shouldSkipValueRead(role: String) -> Bool {
        AXWindowTextFormatter.normalizeField(role, maxChars: 64) == secureRole
    }

    static func sanitizedValue(role: String, value: String) -> String {
        shouldSkipValueRead(role: role) ? "" : value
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
}

/// AX 文本树格式化器：2 空格/层缩进，每节点一行 `AXRole "title" value="..." desc="..."`。
/// 深度上限 12、节点上限 400、字符上限 12000；超限追加可读省略标记，按 Swift Character 截断，不产生孤立代理项。
enum AXWindowTextFormatter {
    static let defaultMaxDepth = 12
    static let defaultMaxNodes = 400
    static let defaultMaxChars = 12000
    static let defaultMaxFieldChars = 200
    static let indentUnit = "  "

    /// 明确保留的常用可读角色（至少覆盖任务要求的一组，外加表格/表单/容器等）。
    static let usefulRoles: Set<String> = [
        "AXWindow",
        "AXSheet",
        "AXDialog",
        "AXHeading",
        "AXLink",
        "AXStaticText",
        "AXButton",
        "AXTextField",
        "AXTextArea",
        "AXSecureTextField",
        "AXComboBox",
        "AXPopUpButton",
        "AXCheckBox",
        "AXRadioButton",
        "AXRadioGroup",
        "AXSlider",
        "AXGroup",
        "AXList",
        "AXOutline",
        "AXRow",
        "AXCell",
        "AXTable",
        "AXColumn",
        "AXWebArea",
        "AXScrollArea",
        "AXImage",
        "AXTabGroup",
        "AXToolbar",
        "AXSplitGroup",
        "AXParagraph",
        "AXSection",
        "AXMenuButton",
        "AXDisclosureTriangle",
        "AXIncrementor",
        "AXColorWell",
        "AXDateField",
        "AXBrowser",
    ]

    /// 真正算「窗口文字」的非容器角色（且 title/value/description 至少一个非空）。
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
    ]

    /// 明确视为噪音的角色（容器本身不输出，但仍会继续向下找可读子节点）。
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
    ]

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

    static func isUseful(role: String, title: String, value: String, description: String, maxFieldChars: Int = defaultMaxFieldChars) -> Bool {
        let cleanRole = normalizeField(role, maxChars: 64)
        if usefulRoles.contains(cleanRole) { return true }
        if cleanRole.isEmpty || ignoredRoles.contains(cleanRole) { return false }
        if !normalizeField(title, maxChars: maxFieldChars).isEmpty { return true }
        let safeValue = AXSecureFieldPolicy.sanitizedValue(role: cleanRole, value: value)
        if !normalizeField(safeValue, maxChars: maxFieldChars).isEmpty { return true }
        if !normalizeField(description, maxChars: maxFieldChars).isEmpty { return true }
        return false
    }

    static func isContentNode(role: String, title: String, value: String, description: String, maxFieldChars: Int = defaultMaxFieldChars) -> Bool {
        let cleanRole = normalizeField(role, maxChars: 64)
        guard contentRoles.contains(cleanRole) else { return false }
        if !normalizeField(title, maxChars: maxFieldChars).isEmpty { return true }
        let safeValue = AXSecureFieldPolicy.sanitizedValue(role: cleanRole, value: value)
        if !normalizeField(safeValue, maxChars: maxFieldChars).isEmpty { return true }
        if !normalizeField(description, maxChars: maxFieldChars).isEmpty { return true }
        return false
    }

    private static func escapeQuoted(_ text: String) -> String {
        text
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
    }

    static func formatLine(for node: AXNode, maxFieldChars: Int = defaultMaxFieldChars) -> String {
        let roleRaw = normalizeField(node.role, maxChars: 64)
        let role = roleRaw.isEmpty ? "AXUnknown" : roleRaw
        let title = normalizeField(node.title, maxChars: maxFieldChars)
        let safeValue = AXSecureFieldPolicy.sanitizedValue(role: role, value: node.value)
        let value = normalizeField(safeValue, maxChars: maxFieldChars)
        let description = normalizeField(node.description, maxChars: maxFieldChars)
        var parts: [String] = [role]
        if !title.isEmpty {
            parts.append("\"\(escapeQuoted(title))\"")
        }
        if !value.isEmpty {
            parts.append("value=\"\(escapeQuoted(value))\"")
        }
        if !description.isEmpty {
            parts.append("desc=\"\(escapeQuoted(description))\"")
        }
        return parts.joined(separator: " ")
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

    static func format(
        root: AXNode,
        maxDepth: Int = defaultMaxDepth,
        maxNodes: Int = defaultMaxNodes,
        maxChars: Int = defaultMaxChars,
        maxFieldChars: Int = defaultMaxFieldChars
    ) -> AXWindowTextFormatResult {
        var lines: [String] = []
        var renderedNodes = 0
        var contentNodes = 0
        var depthTruncated = false
        var nodeTruncated = false
        var stopped = false

        func emit(_ node: AXNode, depth: Int) {
            if stopped { return }
            if depth > maxDepth {
                depthTruncated = true
                return
            }
            let useful = isUseful(
                role: node.role,
                title: node.title,
                value: node.value,
                description: node.description,
                maxFieldChars: maxFieldChars
            )
            if useful {
                if renderedNodes >= maxNodes {
                    nodeTruncated = true
                    stopped = true
                    return
                }
                renderedNodes += 1
                if isContentNode(
                    role: node.role,
                    title: node.title,
                    value: node.value,
                    description: node.description,
                    maxFieldChars: maxFieldChars
                ) {
                    contentNodes += 1
                }
                let indent = String(repeating: indentUnit, count: max(0, depth))
                lines.append(indent + formatLine(for: node, maxFieldChars: maxFieldChars))
            }
            for child in node.children {
                if stopped { break }
                emit(child, depth: depth + 1)
            }
        }

        emit(root, depth: 0)
        if depthTruncated {
            lines.append("…（AX 树深度超过 \(maxDepth) 层，已截断）")
        }
        if nodeTruncated {
            lines.append("…（AX 节点超过 \(maxNodes) 个，已截断）")
        }
        let raw = lines.joined(separator: "\n")
        let original = raw.count
        if original > maxChars {
            let cut = truncateWithMarker(raw, maxChars: maxChars)
            return AXWindowTextFormatResult(
                text: cut.text,
                truncated: true,
                originalCharCount: original,
                renderedNodeCount: renderedNodes,
                contentNodeCount: contentNodes
            )
        }
        return AXWindowTextFormatResult(
            text: raw,
            truncated: depthTruncated || nodeTruncated,
            originalCharCount: original,
            renderedNodeCount: renderedNodes,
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
    }

    private enum TreeLimits {
        static let maxVisitedNodes = 1500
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
            let root = try buildTree(
                element: selectedElement,
                depth: 0,
                deadline: deadline,
                cancellation: cancellation,
                axTimeout: axTimeout
            )
            let snapshot = AXWindowSnapshot(title: selectedTitle, bounds: selectedBounds, root: root)
            return .success(windows: [snapshot], focused: nil)
        } catch ReadStop.timeout {
            return .timeout
        } catch {
            return .unavailable
        }
    }

    private func checkStop(status: AXError, deadline: Date, cancellation: ReadCancellationToken) throws {
        if cancellation.isCancelled || Date() >= deadline { throw ReadStop.timeout }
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
        return ""
    }

    private func clippedRaw(_ raw: String, limit: Int = 2000) -> String {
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

    private func buildTree(
        element: AXUIElement,
        depth: Int,
        deadline: Date,
        cancellation: ReadCancellationToken,
        axTimeout: Float
    ) throws -> AXNode {
        var visited = 0
        var usefulNodes = 0
        var stopped = false
        let maxCollectDepth = AXWindowTextFormatter.defaultMaxDepth + 1
        let maxCollectUsefulNodes = AXWindowTextFormatter.defaultMaxNodes + 1

        func readNode(_ element: AXUIElement, depth: Int) throws -> AXNode? {
            if stopped || visited >= TreeLimits.maxVisitedNodes { return nil }
            visited += 1
            try checkStop(status: .success, deadline: deadline, cancellation: cancellation)
            AXUIElementSetMessagingTimeout(element, axTimeout)
            let role = try copyString(element, kAXRoleAttribute as CFString, deadline: deadline, cancellation: cancellation, axTimeout: axTimeout)
            let title = try copyString(element, kAXTitleAttribute as CFString, deadline: deadline, cancellation: cancellation, axTimeout: axTimeout)
            let value: String
            if AXSecureFieldPolicy.shouldSkipValueRead(role: role) {
                value = ""
            } else {
                value = try copyString(element, kAXValueAttribute as CFString, deadline: deadline, cancellation: cancellation, axTimeout: axTimeout)
            }
            let description = try copyString(element, kAXDescriptionAttribute as CFString, deadline: deadline, cancellation: cancellation, axTimeout: axTimeout)
            let useful = AXWindowTextFormatter.isUseful(
                role: role,
                title: title,
                value: value,
                description: description
            )
            if useful {
                if usefulNodes >= maxCollectUsefulNodes {
                    stopped = true
                    return nil
                }
                usefulNodes += 1
            }
            var childrenNodes: [AXNode] = []
            if depth < maxCollectDepth && !stopped {
                let childElements = try children(of: element, deadline: deadline, cancellation: cancellation, axTimeout: axTimeout)
                for child in childElements {
                    if stopped || visited >= TreeLimits.maxVisitedNodes { break }
                    if let node = try readNode(child, depth: depth + 1) {
                        childrenNodes.append(node)
                    }
                }
            }
            return AXNode(
                role: role,
                title: title,
                value: value,
                description: description,
                children: childrenNodes
            )
        }

        guard let root = try readNode(element, depth: depth) else {
            return AXNode(role: "AXUnknown")
        }
        return root
    }
}

/// AX 文本采集器：权限检查 → 目标窗口匹配（含 focusedWindow 标题兜底）→ 格式化 → 降级状态。
enum AXWindowTextCollector {
    static let defaultBudget: TimeInterval = 0.8
    static let defaultAXTimeout: Float = 0.25
    static let defaultMaxDepth = AXWindowTextFormatter.defaultMaxDepth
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
            var root: AXNode?
            if let index = AXWindowMatcher.matchIndex(
                targetTitle: target.windowTitle,
                targetBounds: target.windowBounds,
                candidates: candidates
            ), index < windows.count {
                root = windows[index].root
            } else if let focused,
                      AXWindowMatcher.focusedFallbackMatches(targetTitle: target.windowTitle, focusedTitle: focused.title) {
                root = focused.root
            }
            guard let root else {
                return AXCaptureResult(status: .unavailable, text: "")
            }
            let formatted = AXWindowTextFormatter.format(
                root: root,
                maxDepth: defaultMaxDepth,
                maxNodes: defaultMaxNodes,
                maxChars: defaultMaxChars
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
