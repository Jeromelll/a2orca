import AppKit
import Carbon.HIToolbox

/// 线程安全的读取取消令牌：用于选区读取超时或框选取消后通知后台线程立即中止，
/// 避免旧读取继续执行 `clearContents` / `postCommandC` / `restore` 污染剪贴板或向新前台 App 发迟到的 `⌘C`。
final class ReadCancellationToken {
    private let lock = NSLock()
    private var cancelled = false
    private var parents: [ReadCancellationToken] = []

    var isCancelled: Bool {
        lock.lock()
        if cancelled {
            lock.unlock()
            return true
        }
        let currentParents = parents
        lock.unlock()
        for parent in currentParents where parent.isCancelled {
            return true
        }
        return false
    }

    func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }

    /// 合并父令牌：任一父令牌取消时本令牌也视为取消（供整屏回退同时响应总取消与「禁止整屏回退」）。
    func addParent(_ parent: ReadCancellationToken) {
        lock.lock()
        if !parents.contains(where: { $0 === parent }) {
            parents.append(parent)
        }
        lock.unlock()
    }
}

/// 无障碍 API 读取选区的结果：
/// 只有 AX 明确观察到「真实文本选区」（SelectedTextRange.length > 0）但无法通过 AX 取回文本时，
/// 才允许合成 ⌘C 回退；没有有效选区 / 锁定文档 / 图片查看器 / 密码框 / 模态弹窗一律不碰键盘与剪贴板。
enum AXSelectionResult: Equatable {
    /// AX 读到非空选中文字（保留原始缩进与换行）。
    case text(String)
    /// AX 明确确认焦点元素支持 SelectedTextRange 且 range.length == 0（真没选字），直接跳过 ⌘C 回退。
    case confirmedEmpty
    /// AX 明确观察到真实文本选区（range.length > 0）但取不到文本；仅此情况允许在安全上下文里回退 ⌘C。
    case copyFallbackAllowed
    /// 无有效选区 / AX 不支持 / 锁定文档 / 图片查看器 / 安全输入框 / 模态弹窗：绝不合成 ⌘C 或读写剪贴板。
    case unavailable
}

/// 单个 AX 元素的选区观测（纯数据，供离屏测试覆盖锁定 PDF / 图片查看器 / 密码框 / 弹窗等上下文）。
struct AXSelectionObservation: Equatable {
    var role: String?
    var subrole: String?
    var selectedTextStatus: AXError
    var selectedText: String?
    var selectedRangeStatus: AXError
    var selectedRangeLength: Int?
    var rangedTextStatus: AXError
    var rangedText: String?
    var markerRangeStatus: AXError
    var markerTextStatus: AXError
    var markerText: String?
    var selectedRangesStatus: AXError
    var selectedRangesLengths: [Int]?
    var selectedRangesTextStatus: AXError
    var selectedRangesText: String?

    init(
        role: String?,
        subrole: String? = nil,
        selectedTextStatus: AXError = .attributeUnsupported,
        selectedText: String? = nil,
        selectedRangeStatus: AXError = .attributeUnsupported,
        selectedRangeLength: Int? = nil,
        rangedTextStatus: AXError = .attributeUnsupported,
        rangedText: String? = nil,
        markerRangeStatus: AXError = .attributeUnsupported,
        markerTextStatus: AXError = .attributeUnsupported,
        markerText: String? = nil,
        selectedRangesStatus: AXError = .attributeUnsupported,
        selectedRangesLengths: [Int]? = nil,
        selectedRangesTextStatus: AXError = .attributeUnsupported,
        selectedRangesText: String? = nil
    ) {
        self.role = role
        self.subrole = subrole
        self.selectedTextStatus = selectedTextStatus
        self.selectedText = selectedText
        self.selectedRangeStatus = selectedRangeStatus
        self.selectedRangeLength = selectedRangeLength
        self.rangedTextStatus = rangedTextStatus
        self.rangedText = rangedText
        self.markerRangeStatus = markerRangeStatus
        self.markerTextStatus = markerTextStatus
        self.markerText = markerText
        self.selectedRangesStatus = selectedRangesStatus
        self.selectedRangesLengths = selectedRangesLengths
        self.selectedRangesTextStatus = selectedRangesTextStatus
        self.selectedRangesText = selectedRangesText
    }
}

/// AX 节点读取抽象：生产走真实 AXUIElement，测试用可记录属性访问的假节点验证
/// 「密码框 subrole 出现后绝不读取 SelectedText / SelectedTextRange / StringForRange」。
protocol AXSelectionNode: AnyObject {
    func copyAttribute(_ attribute: String, timeout: Float) -> (status: AXError, value: CFTypeRef?)
    func copyParameterizedAttribute(_ attribute: String, parameter: CFTypeRef, timeout: Float) -> (status: AXError, value: CFTypeRef?)
    func parentNode(timeout: Float) -> AXSelectionNode?
    func isSameElement(as other: AXSelectionNode) -> Bool
}

final class LiveAXSelectionNode: AXSelectionNode {
    private let element: AXUIElement

    init(element: AXUIElement) {
        self.element = element
    }

    func copyAttribute(_ attribute: String, timeout: Float) -> (status: AXError, value: CFTypeRef?) {
        AXUIElementSetMessagingTimeout(element, timeout)
        var ref: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(element, attribute as CFString, &ref)
        return (status, ref)
    }

    func copyParameterizedAttribute(
        _ attribute: String,
        parameter: CFTypeRef,
        timeout: Float
    ) -> (status: AXError, value: CFTypeRef?) {
        AXUIElementSetMessagingTimeout(element, timeout)
        var ref: CFTypeRef?
        let status = AXUIElementCopyParameterizedAttributeValue(element, attribute as CFString, parameter, &ref)
        return (status, ref)
    }

    func parentNode(timeout: Float) -> AXSelectionNode? {
        let result = copyAttribute(kAXParentAttribute as String, timeout: timeout)
        guard result.status == .success,
              let ref = result.value,
              CFGetTypeID(ref) == AXUIElementGetTypeID() else {
            return nil
        }
        return LiveAXSelectionNode(element: ref as! AXUIElement)
    }

    func isSameElement(as other: AXSelectionNode) -> Bool {
        guard let other = other as? LiveAXSelectionNode else { return false }
        return CFEqual(element, other.element)
    }
}

/// 取「当前前台 App 里选中的文字」。以 AX 只读探测为主；仅在上下文安全且 AX 未确认空选区时
/// 才允许 ⌘C 回退。无选区时不得发送可被前台 App 当作拷贝的快捷键（否则 Preview 锁定 PDF 会弹
/// 所有者密码框、微信图片查看器会弹「已复制」toast）。
enum SelectionReader {
    /// 串行化剪贴板「快照 → 清空 → ⌘C → 轮询 → 还原」临界区，
    /// 确保超时旧任务与新一次热键绝不同时读写剪贴板。
    private static let copyLock = NSLock()

    private enum AXSelectionTraversalAbort: Error {
        case stop
    }

    /// 只有包含非空白字符才算有效选中文字（纯空格/换行不算有效选区）。
    static func isValidSelection(_ text: String?) -> Bool {
        guard let text else { return false }
        return !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// 纯策略组合器：只有 `.text` 与 `.copyFallbackAllowed` 可能产生结果；
    /// `.confirmedEmpty` / `.unavailable` 绝不调用 `copyFallback`（零键盘合成、零剪贴板读写）。
    /// 系统处于 Secure Event Input（密码框聚焦）时即使有真实选区也禁止合成 ⌘C，避免按键被当作字符落入密码框。
    static func readSelection(
        probeAX: () -> AXSelectionResult,
        secureInputActive: Bool = false,
        copyFallback: () -> String?
    ) -> String? {
        switch probeAX() {
        case .text(let text):
            return text
        case .confirmedEmpty, .unavailable:
            return nil
        case .copyFallbackAllowed:
            guard !secureInputActive else { return nil }
            return copyFallback()
        }
    }

    /// 生产入口：优先 AX 只读探测；只有 AX 明确确认存在真实文本选区且系统未处于安全输入态时，
    /// 才退到 ⌘C 读取并原样还原剪贴板。
    static func readCurrentSelection(
        frontmostPID: pid_t? = nil,
        cancellation: ReadCancellationToken = ReadCancellationToken()
    ) -> String? {
        readSelection(
            probeAX: {
                probeSelectionViaAccessibility(frontmostPID: frontmostPID, cancellation: cancellation)
            },
            secureInputActive: IsSecureEventInputEnabled(),
            copyFallback: {
                selectedTextViaCopy(targetPID: frontmostPID, cancellation: cancellation)
            }
        )
    }

    /// 唯一允许判定 `.confirmedEmpty` 的原生单一文本控件角色集合。
    /// 绝不包括 `AXWebArea` / `AXGroup` / `AXScrollArea` 等容器角色，避免 Chrome/Electron/WebView
    /// 焦点落在外层容器时把 iframe/子节点里的选字误判为空。
    static let singleTextControlRoles: Set<String> = [
        "AXTextField",
        "AXTextArea",
        "AXComboBox",
    ]

    /// 纯判定：当 AX 未读到有效选中文字时，是否可以确信当前确实为空选区。
    /// 必须同时满足：
    /// 1) 焦点元素角色属于原生单一文本控件（`AXTextField` / `AXTextArea` / `AXComboBox`）；
    /// 2) 不是安全输入框（role=AXSecureTextField 或 subrole=AXSecureTextField）；
    /// 3) `kAXSelectedTextAttribute` 查询明确成功（`.success`）且返回空字符串 `""`；
    /// 4) `kAXSelectedTextRangeAttribute` 查询明确成功（`.success`）且 `length == 0`。
    /// 其余任意情况一律返回 `.unavailable`（与 `.confirmedEmpty` 一样绝不回退 ⌘C）。
    static func classifyEmptyAXSelection(
        role: String?,
        subrole: String? = nil,
        selectedTextStatus: AXError,
        selectedText: String?,
        selectedRangeStatus: AXError,
        selectedRangeLength: Int?
    ) -> AXSelectionResult {
        if isSecureField(role: role, subrole: subrole) { return .unavailable }
        guard let role, singleTextControlRoles.contains(role) else { return .unavailable }
        guard selectedTextStatus == .success, selectedText == "" else { return .unavailable }
        guard selectedRangeStatus == .success, selectedRangeLength == 0 else { return .unavailable }
        return .confirmedEmpty
    }

    /// 禁止合成 ⌘C 的模态容器角色（密码/权限/安全提示等弹窗）。
    /// 真实 AppKit 弹窗是 role=AXWindow + subrole=AXDialog / AXSystemDialog，角色与子角色都要检查。
    static let modalRoles: Set<String> = ["AXSheet", "AXDialog", "AXSystemDialog"]
    static let modalSubroles: Set<String> = [
        kAXDialogSubrole as String,
        kAXSystemDialogSubrole as String,
        "AXSheet",
    ]
    /// 禁止合成 ⌘C 的安全输入角色 / 真实密码框子角色（AppKit: role=AXTextField, subrole=AXSecureTextField）。
    static let secureFieldRole: String = AXSecureFieldPolicy.secureRole
    static let secureFieldSubrole: String = kAXSecureTextFieldSubrole as String
    /// 焦点元素向上探查的最大祖先层数（深层 Web/编辑器包装也覆盖；循环由 CFEqual 守卫）。
    static let maxSelectionAncestorDepth = 32
    /// AX 遍历总时间预算（秒）与默认单次请求超时；慢 App 下总耗时有上限，不拖住发送流程。
    static let defaultSelectionTotalBudget: TimeInterval = 0.6
    static let defaultSelectionAXTimeout: Float = 0.4
    /// 无选区属性时允许回退 ⌘C 的文本/Web/终端角色。
    static let safeFallbackRoles: Set<String> = [
        "AXTextArea",
        "AXTextField",
        "AXComboBox",
        "AXSearchField",
        "AXWebArea",
    ]
    /// 出现即视为危险、禁止复制回退的角色（图片查看器 / 锁定文档容器等）。
    static let dangerousFallbackRoles: Set<String> = [
        "AXImage",
        "AXSharedDocumentContainer",
    ]
    /// Preview 一律禁用 ⌘C 回退（只走只读 AX 读取），避免锁定 PDF 弹密码框。
    static let previewBundleIdentifier = "com.apple.Preview"
    /// 已知文本/终端/编辑器 App 的 bundle id 白名单（聚焦在容器角色上时仍允许复制回退）。
    static let copyFallbackSafeBundleIdentifiers: Set<String> = [
        "com.apple.Safari",
        "com.google.Chrome",
        "com.google.Chrome.canary",
        "com.google.Chrome.beta",
        "com.google.Chrome.dev",
        "org.chromium.Chromium",
        "com.microsoft.edgemac",
        "com.brave.Browser",
        "company.thebrowser.Browser",
        "com.vivaldi.Vivaldi",
        "com.operasoftware.Opera",
        "com.tinyspeck.slackmacgap",
        "com.microsoft.VSCode",
        "com.microsoft.VSCodeInsiders",
        "com.todesktop.230313mzl4w4u92",
        "com.exafunction.windsurf",
        "notion.id",
        "md.obsidian",
        "com.bytedance.feishu",
        "com.bytedance.lark",
        "com.hnc.Discord",
        "com.microsoft.teams2",
        "com.microsoft.teams",
        "com.apple.Terminal",
        "com.googlecode.iterm2",
        "com.mitchellh.ghostty",
        "org.alacritty",
        "io.alacritty",
        "dev.warp.Warp-Stable",
        "net.kovidgoyal.kitty",
        "com.github.wez.wezterm",
        "com.sublimetext.4",
        "com.apple.dt.Xcode",
        "dev.zed.Zed",
        "org.vim.MacVim",
        "com.apple.Notes",
        "com.apple.TextEdit",
    ]
    /// Chromium/Electron 应用才尝试打开 AXManualAccessibility/AXEnhancedUserInterface；
    /// 其它原生 App 不需要，避免每次触发都多打一轮无效 AX IPC。
    static let chromiumElectronBundleIdentifiers: Set<String> = [
        "com.google.Chrome",
        "com.google.Chrome.canary",
        "com.google.Chrome.beta",
        "com.google.Chrome.dev",
        "org.chromium.Chromium",
        "com.microsoft.edgemac",
        "com.brave.Browser",
        "company.thebrowser.Browser",
        "com.vivaldi.Vivaldi",
        "com.operasoftware.Opera",
        "com.tinyspeck.slackmacgap",
        "com.microsoft.VSCode",
        "com.microsoft.VSCodeInsiders",
        "com.todesktop.230313mzl4w4u92",
        "com.exafunction.windsurf",
        "notion.id",
        "md.obsidian",
        "com.bytedance.feishu",
        "com.bytedance.lark",
        "com.hnc.Discord",
        "com.microsoft.teams2",
        "com.microsoft.teams",
    ]

    static func isSecureField(role: String?, subrole: String?) -> Bool {
        role == secureFieldRole || subrole == secureFieldSubrole
    }

    static func isModalElement(role: String?, subrole: String?) -> Bool {
        if let role, modalRoles.contains(role) { return true }
        if let subrole, modalSubroles.contains(subrole) { return true }
        return false
    }

    static func isPreviewBundle(_ bundleIdentifier: String?) -> Bool {
        bundleIdentifier == previewBundleIdentifier
    }

    static func isCopyFallbackSafeBundle(_ bundleIdentifier: String?) -> Bool {
        guard let bundleIdentifier else { return false }
        return copyFallbackSafeBundleIdentifiers.contains(bundleIdentifier)
            || bundleIdentifier.hasPrefix("com.jetbrains.")
    }

    /// 精确复制回退安全策略：禁止密码框/弹窗/图片查看器/Preview/锁定容器；文本/Web/终端/编辑器角色或白名单 App 允许。
    static func allowsCopyFallback(role: String?, subrole: String?, bundleIdentifier: String?) -> Bool {
        if isPreviewBundle(bundleIdentifier) { return false }
        if isSecureField(role: role, subrole: subrole) { return false }
        if isModalElement(role: role, subrole: subrole) { return false }
        if let role, dangerousFallbackRoles.contains(role) { return false }
        if let role, safeFallbackRoles.contains(role) { return true }
        return isCopyFallbackSafeBundle(bundleIdentifier)
    }

    static func shouldAttemptAXAccessibilityEnabler(bundleIdentifier: String?) -> Bool {
        guard let bundleIdentifier else { return false }
        return chromiumElectronBundleIdentifiers.contains(bundleIdentifier)
    }

    private static let enablerCacheLock = NSLock()
    private static var enablerAttemptedPIDs: Set<pid_t> = []

    /// 每个 PID 只尝试打开一次 Chromium/Electron 内容 AX 子树；返回 true 表示本次应执行。
    static func claimAXAccessibilityEnablerAttempt(pid: pid_t) -> Bool {
        enablerCacheLock.lock()
        defer { enablerCacheLock.unlock() }
        if enablerAttemptedPIDs.contains(pid) { return false }
        enablerAttemptedPIDs.insert(pid)
        return true
    }

    static func appBundleIdentifier(for pid: pid_t?) -> String? {
        guard let pid else { return nil }
        return NSRunningApplication(processIdentifier: pid)?.bundleIdentifier
    }

    /// 任一文本来源（SelectedText / StringForRange / MarkerRange / SelectedTextRanges）给出有效文字即返回。
    static func validSelectionText(from obs: AXSelectionObservation) -> String? {
        if obs.selectedTextStatus == .success,
           let text = obs.selectedText,
           isValidSelection(text) {
            return text
        }
        if obs.selectedRangeStatus == .success,
           let length = obs.selectedRangeLength,
           length > 0,
           obs.rangedTextStatus == .success,
           let text = obs.rangedText,
           isValidSelection(text) {
            return text
        }
        if obs.markerRangeStatus == .success,
           obs.markerTextStatus == .success,
           let text = obs.markerText,
           isValidSelection(text) {
            return text
        }
        if obs.selectedRangesStatus == .success,
           obs.selectedRangesTextStatus == .success,
           let text = obs.selectedRangesText,
           isValidSelection(text) {
            return text
        }
        return nil
    }

    /// AX 明确确认空选区（绝不回退 ⌘C）。
    static func confirmsEmptySelection(_ obs: AXSelectionObservation) -> Bool {
        if classifyEmptyAXSelection(
            role: obs.role,
            subrole: obs.subrole,
            selectedTextStatus: obs.selectedTextStatus,
            selectedText: obs.selectedText,
            selectedRangeStatus: obs.selectedRangeStatus,
            selectedRangeLength: obs.selectedRangeLength
        ) == .confirmedEmpty {
            return true
        }
        if obs.markerRangeStatus == .success,
           obs.markerTextStatus == .success,
           let text = obs.markerText,
           !isValidSelection(text) {
            return true
        }
        if obs.selectedRangesStatus == .success,
           let lengths = obs.selectedRangesLengths,
           lengths.allSatisfy({ $0 == 0 }) {
            return true
        }
        if obs.selectedRangeStatus == .success,
           let length = obs.selectedRangeLength,
           length > 0 {
            if obs.selectedTextStatus == .success,
               let text = obs.selectedText,
               !text.isEmpty,
               !isValidSelection(text) {
                return true
            }
            if obs.rangedTextStatus == .success,
               let text = obs.rangedText,
               !text.isEmpty,
               !isValidSelection(text) {
                return true
            }
        }
        if obs.selectedRangesStatus == .success,
           obs.selectedRangesTextStatus == .success,
           let text = obs.selectedRangesText,
           !isValidSelection(text) {
            return true
        }
        return false
    }

    /// 纯判定：单个 AX 元素的选区观测能给出什么结论。
    /// 任何安全输入框直接 `.unavailable`；无有效选区时按精确安全策略决定是否允许复制回退。
    static func classifyElementSelection(
        _ obs: AXSelectionObservation,
        modalContext: Bool = false,
        appBundleIdentifier: String? = nil
    ) -> AXSelectionResult {
        if isSecureField(role: obs.role, subrole: obs.subrole) { return .unavailable }
        if modalContext || isModalElement(role: obs.role, subrole: obs.subrole) { return .unavailable }
        if let text = validSelectionText(from: obs) { return .text(text) }
        if confirmsEmptySelection(obs) { return .confirmedEmpty }
        return allowsCopyFallback(role: obs.role, subrole: obs.subrole, bundleIdentifier: appBundleIdentifier)
            ? .copyFallbackAllowed
            : .unavailable
    }

    /// 纯判定：焦点元素 + 祖先链（焦点 → 父级 → …）整体结论。
    /// - 先检查整条链：命中安全输入框或模态弹窗（角色或子角色）→ `.unavailable`（不因早读到 text 提前放行）
    /// - 任一元素带有效选中文字（SelectedText / StringForRange / MarkerRange / SelectedTextRanges）→ `.text`
    /// - AX 明确空选区 → `.confirmedEmpty`
    /// - 安全上下文（文本/Web/终端/编辑器角色或白名单 App、非 Preview、非图片查看器）才允许 `.copyFallbackAllowed`
    static func classifyAXSelectionChain(
        _ chain: [AXSelectionObservation],
        appBundleIdentifier: String? = nil
    ) -> AXSelectionResult {
        guard !chain.isEmpty else { return .unavailable }
        var hasDangerousRole = false
        var hasSafeRole = false
        for obs in chain {
            if isSecureField(role: obs.role, subrole: obs.subrole) { return .unavailable }
            if isModalElement(role: obs.role, subrole: obs.subrole) { return .unavailable }
            if let role = obs.role {
                if dangerousFallbackRoles.contains(role) { hasDangerousRole = true }
                if safeFallbackRoles.contains(role) { hasSafeRole = true }
            }
        }
        for obs in chain {
            if let text = validSelectionText(from: obs) { return .text(text) }
        }
        if chain.contains(where: { confirmsEmptySelection($0) }) {
            return .confirmedEmpty
        }
        let copyAllowed = !hasDangerousRole
            && !isPreviewBundle(appBundleIdentifier)
            && (hasSafeRole || isCopyFallbackSafeBundle(appBundleIdentifier))
        return copyAllowed ? .copyFallbackAllowed : .unavailable
    }

    private static func parseRange(_ value: CFTypeRef?) -> (range: CFRange, value: CFTypeRef)? {
        guard let value, CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        var range = CFRange(location: 0, length: 0)
        guard AXValueGetValue(value as! AXValue, .cfRange, &range) else { return nil }
        return (range, value)
    }

    private static func isAXAbortStatus(_ status: AXError) -> Bool {
        switch status {
        case .cannotComplete, .apiDisabled, .invalidUIElement, .invalidUIElementObserver:
            return true
        default:
            return false
        }
    }

    /// 通用 AX 选区遍历（可注入假节点/时钟）：动态收缩每次请求超时、总截止时间、错误早退、循环守卫。
    /// 安全输入框/模态弹窗读到 role+subrole 后立即停止该节点（密码框绝不读取选区属性）。
    static func probeSelectionChain(
        from startNode: AXSelectionNode,
        cancellation: ReadCancellationToken = ReadCancellationToken(),
        requestTimeout: Float = defaultSelectionAXTimeout,
        deadline: Date? = nil,
        now: @escaping () -> Date = Date.init,
        appBundleIdentifier: String? = nil
    ) -> AXSelectionResult {
        var chain: [AXSelectionObservation] = []
        var visited: [AXSelectionNode] = []

        func currentTimeout() throws -> Float {
            if cancellation.isCancelled { throw AXSelectionTraversalAbort.stop }
            guard let deadline else { return max(0.001, requestTimeout) }
            let remaining = deadline.timeIntervalSince(now())
            if remaining <= 0 { throw AXSelectionTraversalAbort.stop }
            return max(0.001, min(requestTimeout, Float(remaining)))
        }

        func copyAttribute(
            _ node: AXSelectionNode,
            _ attribute: String
        ) throws -> (status: AXError, value: CFTypeRef?) {
            let timeout = try currentTimeout()
            let result = node.copyAttribute(attribute, timeout: timeout)
            if isAXAbortStatus(result.status) { throw AXSelectionTraversalAbort.stop }
            if cancellation.isCancelled { throw AXSelectionTraversalAbort.stop }
            if let deadline, now() >= deadline { throw AXSelectionTraversalAbort.stop }
            return result
        }

        func copyParameterized(
            _ node: AXSelectionNode,
            _ attribute: String,
            _ parameter: CFTypeRef
        ) throws -> (status: AXError, value: CFTypeRef?) {
            let timeout = try currentTimeout()
            let result = node.copyParameterizedAttribute(attribute, parameter: parameter, timeout: timeout)
            if isAXAbortStatus(result.status) { throw AXSelectionTraversalAbort.stop }
            if cancellation.isCancelled { throw AXSelectionTraversalAbort.stop }
            if let deadline, now() >= deadline { throw AXSelectionTraversalAbort.stop }
            return result
        }

        do {
            var current: AXSelectionNode? = startNode
            for depth in 0..<maxSelectionAncestorDepth {
                guard let node = current else { break }
                if visited.contains(where: { $0.isSameElement(as: node) }) { break }
                visited.append(node)

                let roleResult = try copyAttribute(node, kAXRoleAttribute as String)
                let role = roleResult.status == .success ? (roleResult.value as? String) : nil
                let subroleResult = try copyAttribute(node, kAXSubroleAttribute as String)
                let subrole = subroleResult.status == .success ? (subroleResult.value as? String) : nil

                if isSecureField(role: role, subrole: subrole) {
                    // 安全输入框（含真实 AppKit 密码框 role=AXTextField + subrole=AXSecureTextField）：
                    // 绝不读取其内容，也绝不回退复制。
                    chain.append(AXSelectionObservation(role: role, subrole: subrole))
                    break
                }
                if isModalElement(role: role, subrole: subrole) {
                    // 真实弹窗是 AXWindow + subrole=AXDialog/AXSystemDialog，本身无需再读选区属性。
                    chain.append(AXSelectionObservation(role: role, subrole: subrole))
                    break
                }
                if role == "AXWindow" || role == "AXApplication" {
                    chain.append(AXSelectionObservation(role: role, subrole: subrole))
                    break
                }

                let textResult = try copyAttribute(node, kAXSelectedTextAttribute as String)
                let selectedText = textResult.status == .success ? (textResult.value as? String) : nil

                let rangeResult = try copyAttribute(node, kAXSelectedTextRangeAttribute as String)
                var parsedRangeLength: Int?
                var rangedTextStatus: AXError = .attributeUnsupported
                var rangedText: String?
                if rangeResult.status == .success,
                   let parsed = parseRange(rangeResult.value) {
                    parsedRangeLength = parsed.range.length
                    if parsed.range.length > 0 {
                        let ranged = try copyParameterized(
                            node,
                            kAXStringForRangeParameterizedAttribute as String,
                            parsed.value
                        )
                        rangedTextStatus = ranged.status
                        if ranged.status == .success {
                            rangedText = ranged.value as? String
                        }
                    }
                }

                var markerRangeStatus: AXError = .attributeUnsupported
                var markerTextStatus: AXError = .attributeUnsupported
                var markerText: String?
                var selectedRangesStatus: AXError = .attributeUnsupported
                var selectedRangesLengths: [Int]?
                var selectedRangesTextStatus: AXError = .attributeUnsupported
                var selectedRangesText: String?

                let alreadyHasText = (textResult.status == .success && isValidSelection(selectedText))
                    || (rangedTextStatus == .success && isValidSelection(rangedText))
                if !alreadyHasText {
                    let markerResult = try copyAttribute(node, kAXSelectedTextMarkerRangeAttribute as String)
                    markerRangeStatus = markerResult.status
                    if markerResult.status == .success, let markerRange = markerResult.value {
                        let markerString = try copyParameterized(
                            node,
                            kAXStringForTextMarkerRangeParameterizedAttribute as String,
                            markerRange
                        )
                        markerTextStatus = markerString.status
                        if markerString.status == .success {
                            markerText = markerString.value as? String
                        }
                    }

                    let rangesResult = try copyAttribute(node, kAXSelectedTextRangesAttribute as String)
                    selectedRangesStatus = rangesResult.status
                    if rangesResult.status == .success,
                       let arrayRef = rangesResult.value,
                       CFGetTypeID(arrayRef) == CFArrayGetTypeID() {
                        let array = arrayRef as! CFArray
                        let count = min(CFArrayGetCount(array), 16)
                        var lengths: [Int] = []
                        var texts: [String] = []
                        var anyRangeTextAttempted = false
                        var anyRangeTextFailed = false
                        for index in 0..<count {
                            guard let raw = CFArrayGetValueAtIndex(array, index) else { continue }
                            let elementValue = Unmanaged<AnyObject>.fromOpaque(raw).takeUnretainedValue() as CFTypeRef
                            guard let parsed = parseRange(elementValue) else { continue }
                            lengths.append(parsed.range.length)
                            if parsed.range.length > 0 {
                                anyRangeTextAttempted = true
                                let textForRange = try copyParameterized(
                                    node,
                                    kAXStringForRangeParameterizedAttribute as String,
                                    parsed.value
                                )
                                if textForRange.status == .success, let s = textForRange.value as? String {
                                    texts.append(s)
                                } else {
                                    anyRangeTextFailed = true
                                }
                            }
                        }
                        selectedRangesLengths = lengths
                        if anyRangeTextAttempted && !anyRangeTextFailed {
                            selectedRangesTextStatus = .success
                            selectedRangesText = texts.joined(separator: "\n")
                        }
                    }
                }

                chain.append(AXSelectionObservation(
                    role: role,
                    subrole: subrole,
                    selectedTextStatus: textResult.status,
                    selectedText: selectedText,
                    selectedRangeStatus: rangeResult.status,
                    selectedRangeLength: parsedRangeLength,
                    rangedTextStatus: rangedTextStatus,
                    rangedText: rangedText,
                    markerRangeStatus: markerRangeStatus,
                    markerTextStatus: markerTextStatus,
                    markerText: markerText,
                    selectedRangesStatus: selectedRangesStatus,
                    selectedRangesLengths: selectedRangesLengths,
                    selectedRangesTextStatus: selectedRangesTextStatus,
                    selectedRangesText: selectedRangesText
                ))

                if depth == maxSelectionAncestorDepth - 1 { break }

                let parentTimeout = try currentTimeout()
                current = node.parentNode(timeout: parentTimeout)
                if cancellation.isCancelled { throw AXSelectionTraversalAbort.stop }
                if let deadline, now() >= deadline { throw AXSelectionTraversalAbort.stop }
            }
        } catch {
            return .unavailable
        }

        return classifyAXSelectionChain(chain, appBundleIdentifier: appBundleIdentifier)
    }

    /// 1) AX 只读选区探测（焦点元素 + 祖先链，支持 SelectedText / SelectedTextRange + StringForRange /
    /// SelectedTextMarkerRange + StringForTextMarkerRange / SelectedTextRanges）：
    /// - 读到有效选中文字 → `.text`
    /// - 明确空选区 → `.confirmedEmpty`
    /// - 密码框/模态弹窗/Preview/图片查看器/锁定文档 → `.unavailable`（绝不发 ⌘C）
    /// - 安全文本上下文且 AX 未暴露选区或取不到文本 → `.copyFallbackAllowed`
    static func probeSelectionViaAccessibility(
        frontmostPID: pid_t? = nil,
        cancellation: ReadCancellationToken = ReadCancellationToken(),
        axTimeout: Float = SelectionReader.defaultSelectionAXTimeout,
        totalBudget: TimeInterval = SelectionReader.defaultSelectionTotalBudget,
        now: @escaping () -> Date = Date.init
    ) -> AXSelectionResult {
        guard !cancellation.isCancelled else { return .unavailable }
        guard Permissions.accessibilityTrusted else { return .unavailable }
        guard totalBudget > 0 else { return .unavailable }

        let deadline = now().addingTimeInterval(totalBudget)
        func remainingTimeout(_ cap: Float = axTimeout) -> Float? {
            if cancellation.isCancelled { return nil }
            let remaining = deadline.timeIntervalSince(now())
            if remaining <= 0 { return nil }
            return max(0.001, min(cap, Float(remaining)))
        }

        let appBundleId = frontmostPID != nil
            ? appBundleIdentifier(for: frontmostPID)
            : NSWorkspace.shared.frontmostApplication?.bundleIdentifier

        // Chromium/Electron（Chrome、飞书等）才尝试打开内容 AX 子树，且每个 PID 只尝试一次。
        if let pid = frontmostPID,
           let bundleId = appBundleIdentifier(for: pid),
           shouldAttemptAXAccessibilityEnabler(bundleIdentifier: bundleId),
           claimAXAccessibilityEnablerAttempt(pid: pid) {
            guard let timeout = remainingTimeout() else { return .unavailable }
            let appElement = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(appElement, timeout)
            _ = AXAccessibilityEnabler.enable(element: appElement) { element, attribute in
                AXUIElementSetAttributeValue(element, attribute as CFString, kCFBooleanTrue as CFTypeRef) == .success
            }
            guard remainingTimeout() != nil else { return .unavailable }
        }

        guard let element = focusedElement(
            frontmostPID: frontmostPID,
            cancellation: cancellation,
            nextTimeout: { remainingTimeout() }
        ) else {
            return .unavailable
        }
        guard remainingTimeout() != nil else { return .unavailable }

        let result = probeSelectionChain(
            from: LiveAXSelectionNode(element: element),
            cancellation: cancellation,
            requestTimeout: axTimeout,
            deadline: deadline,
            now: now,
            appBundleIdentifier: appBundleId
        )
        if result == .unavailable {
            NSLog("A2Orca selection AX unavailable (no copy fallback)")
        }
        return result
    }

    /// 便捷包装：只取 AX 读到的有效选中文字。
    static func selectedTextViaAccessibility(
        frontmostPID: pid_t? = nil,
        cancellation: ReadCancellationToken = ReadCancellationToken(),
        axTimeout: Float = SelectionReader.defaultSelectionAXTimeout
    ) -> String? {
        if case .text(let text) = probeSelectionViaAccessibility(
            frontmostPID: frontmostPID,
            cancellation: cancellation,
            axTimeout: axTimeout
        ) {
            return text
        }
        return nil
    }

    /// 校验 AX 元素确实属于目标进程（防止面板抢到 key 后用 SystemWide 读到 A2Orca 自己的焦点元素）。
    static func elementBelongsToPID(_ element: AXUIElement, pid: pid_t) -> Bool {
        var elementPID: pid_t = 0
        return AXUIElementGetPid(element, &elementPID) == .success && elementPID == pid
    }

    private static func focusedElement(
        frontmostPID: pid_t?,
        cancellation: ReadCancellationToken,
        nextTimeout: () -> Float?
    ) -> AXUIElement? {
        guard !cancellation.isCancelled else { return nil }
        // 提供源 PID 时优先走目标 App 句柄，并校验 AXUIElementGetPid 归属；
        // 面板可能已经在截图到达后激活抢走 key，绝不能读成 A2Orca 面板的焦点元素。
        if let pid = frontmostPID {
            guard let timeout = nextTimeout() else { return nil }
            let appElement = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(appElement, timeout)
            var appFocused: CFTypeRef?
            if AXUIElementCopyAttributeValue(appElement, kAXFocusedUIElementAttribute as CFString, &appFocused) == .success,
               let element = appFocused,
               CFGetTypeID(element) == AXUIElementGetTypeID() {
                let axElement = element as! AXUIElement
                if elementBelongsToPID(axElement, pid: pid) {
                    return axElement
                }
            }
        }

        guard !cancellation.isCancelled else { return nil }
        guard let timeout = nextTimeout() else { return nil }
        // SystemWide 只作补充：提供了源 PID 时必须校验归属，不属于源进程的焦点元素直接丢弃。
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, timeout)
        var focused: CFTypeRef?
        if AXUIElementCopyAttributeValue(system, kAXFocusedUIElementAttribute as CFString, &focused) == .success,
           let element = focused,
           CFGetTypeID(element) == AXUIElementGetTypeID() {
            let axElement = element as! AXUIElement
            if let pid = frontmostPID {
                return elementBelongsToPID(axElement, pid: pid) ? axElement : nil
            }
            return axElement
        }
        return nil
    }

    /// 2) 模拟 ⌘C → 读剪贴板 → 把原剪贴板内容还原。
    /// 等待 `changeCount` 变化使用与旧版对齐的稳健窗口（默认 0.55s），总 deadline 0.65s，
    /// 避免 Electron / WebView / 微信等慢应用（~250ms 才响应复制）被过早判空误跳截图或反过来覆盖已还原的用户剪贴板。
    /// **不要在主线程调**：调用方放到后台队列，别用 usleep 冻住 App。
    static func selectedTextViaCopy(
        targetPID: pid_t? = nil,
        changeCountTimeout: TimeInterval = 0.55,
        totalTimeout: TimeInterval = 0.65,
        modifierTimeout: TimeInterval = 0.80,
        cancellation: ReadCancellationToken = ReadCancellationToken()
    ) -> String? {
        guard !cancellation.isCancelled else { return nil }
        guard Permissions.accessibilityTrusted else { return nil }
        guard !IsSecureEventInputEnabled() else {
            NSLog("A2Orca selectedTextViaCopy aborted: secure event input active")
            return nil
        }
        return copySelectionUsingPasteboard(
            NSPasteboard.general,
            cancellation: cancellation,
            waitModifiers: {
                let ok = waitForModifiersReleased(timeout: modifierTimeout, cancellation: cancellation)
                if !ok && !cancellation.isCancelled {
                    NSLog("A2Orca selectedTextViaCopy aborted: physical modifiers still held after %.2fs", modifierTimeout)
                }
                return ok
            },
            postCopy: { postCommandC(to: targetPID) },
            changeCountTimeout: changeCountTimeout,
            totalTimeout: totalTimeout
        )
    }

    /// 可注入剪贴板、修饰键等待与触发复制动作的核心读取逻辑（供离屏测试在私有剪贴板上验证取消、并发与分步写入）。
    static func copySelectionUsingPasteboard(
        _ pasteboard: NSPasteboard,
        cancellation: ReadCancellationToken,
        waitModifiers: () -> Bool,
        postCopy: () -> Void,
        changeCountTimeout: TimeInterval = 0.55,
        totalTimeout: TimeInterval = 0.65,
        initialWaitMicroseconds: useconds_t = 20_000,
        pollIntervalMicroseconds: useconds_t = 15_000
    ) -> String? {
        guard !cancellation.isCancelled else { return nil }
        guard waitModifiers() else { return nil }
        guard !cancellation.isCancelled else { return nil }

        copyLock.lock()
        defer { copyLock.unlock() }

        // 拿到锁后再次检查取消：若等待锁期间已经超时取消，绝不触碰剪贴板也不发 ⌘C。
        guard !cancellation.isCancelled else { return nil }

        let snapshot = PasteboardSnapshot(pasteboard)
        defer { snapshot.restore(to: pasteboard) }

        pasteboard.clearContents()
        // 基线必须记在 clearContents() 之后：clearContents() 自己就会让 changeCount +1，
        // 记在前面的话 `changeCount != before` 永远成立，读到的只是清空后的空剪贴板。
        let before = pasteboard.changeCount
        guard !cancellation.isCancelled else { return nil }
        postCopy()

        // 两段超时：
        // 1) 首变探测窗口（默认 0.55s）：覆盖慢 Electron / WebView / 微信等应用响应 ⌘C；
        // 2) 分步写入保护窗口（默认 0.65s）：一旦看到 changeCount 变化，继续轮询至总 deadline，
        //    确保延迟落文本的 App 写完后再由 defer 完整还原原剪贴板。
        let started = Date()
        let probeDeadline = started.addingTimeInterval(min(changeCountTimeout, totalTimeout))
        let totalDeadline = started.addingTimeInterval(totalTimeout)
        if initialWaitMicroseconds > 0 {
            let firstStep = min(initialWaitMicroseconds, pollIntervalMicroseconds)
            var slept: useconds_t = 0
            while slept < initialWaitMicroseconds && !cancellation.isCancelled {
                usleep(firstStep)
                slept += firstStep
            }
        }

        var sawChange = false
        var copied: String?
        while Date() < totalDeadline {
            if cancellation.isCancelled { return nil }
            if pasteboard.changeCount != before {
                sawChange = true
                if let text = pasteboard.string(forType: .string), isValidSelection(text) {
                    copied = text
                    break
                }
            } else if !sawChange && Date() >= probeDeadline {
                break
            }
            usleep(pollIntervalMicroseconds)
        }
        if copied == nil, !cancellation.isCancelled,
           pasteboard.changeCount != before,
           let text = pasteboard.string(forType: .string),
           isValidSelection(text) {
            copied = text
        }

        return cancellation.isCancelled ? nil : copied
    }

    private static let watchedModifiers: CGEventFlags = [.maskCommand, .maskAlternate, .maskControl, .maskShift]

    /// 物理修饰键全部松开才返回 true；超时仍按着或已取消返回 false（宁可不复制，也不发错组合键）。
    private static func waitForModifiersReleased(timeout: TimeInterval, cancellation: ReadCancellationToken) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if cancellation.isCancelled { return false }
            if isModifierFree() { return true }
            usleep(15_000)
        }
        return !cancellation.isCancelled && isModifierFree()
    }

    private static func isModifierFree() -> Bool {
        // 用 .hidSystemState 读物理键盘修饰键状态，避免其他程序合成事件留下的脏 session 标志误阻塞。
        CGEventSource.flagsState(.hidSystemState).intersection(watchedModifiers).isEmpty
    }

    /// 合成 ⌘C：有源 PID 时用 `CGEvent.postToPid` 定向投递，避免面板已激活后把复制快捷键发给 A2Orca 自己。
    static func postCommandC(to pid: pid_t? = nil) {
        // 用 .privateState 独立事件源，避免物理或会话残留修饰键叠到合成的 ⌘C 上。
        let source = CGEventSource(stateID: .privateState)
        let keyDown = CGEvent(keyboardEventSource: source, virtualKey: UInt16(kVK_ANSI_C), keyDown: true)
        let keyUp = CGEvent(keyboardEventSource: source, virtualKey: UInt16(kVK_ANSI_C), keyDown: false)
        postCommandC(
            keyDown: keyDown,
            keyUp: keyUp,
            to: pid,
            postGlobal: { $0.post(tap: .cghidEventTap) },
            postToPid: { event, target in event.postToPid(target) },
            sleep: { usleep(10_000) }
        )
    }

    /// 可注入投递闭包的 ⌘C 分发核心（离屏测试只验证投递目标，不真的向系统发键）。
    static func postCommandC(
        keyDown: CGEvent?,
        keyUp: CGEvent?,
        to pid: pid_t?,
        postGlobal: (CGEvent) -> Void,
        postToPid: (CGEvent, pid_t) -> Void,
        sleep: () -> Void
    ) {
        guard let keyDown, let keyUp else { return }
        keyDown.flags = .maskCommand
        keyUp.flags = .maskCommand
        if let pid {
            postToPid(keyDown, pid)
            sleep()
            postToPid(keyUp, pid)
        } else {
            postGlobal(keyDown)
            sleep()
            postGlobal(keyUp)
        }
    }
}

/// 剪贴板全量快照：每种类型的数据都留一份，模拟复制后原样写回。
struct PasteboardSnapshot {
    private let items: [[NSPasteboard.PasteboardType: Data]]

    init(_ pasteboard: NSPasteboard) {
        var captured: [[NSPasteboard.PasteboardType: Data]] = []
        for item in pasteboard.pasteboardItems ?? [] {
            var slot: [NSPasteboard.PasteboardType: Data] = [:]
            for type in item.types {
                if let data = item.data(forType: type) { slot[type] = data }
            }
            if !slot.isEmpty { captured.append(slot) }
        }
        items = captured
    }

    var isEmpty: Bool { items.isEmpty }

    func restore(to pasteboard: NSPasteboard) {
        pasteboard.clearContents()
        guard !items.isEmpty else { return }
        let restored = items.map { slot -> NSPasteboardItem in
            let item = NSPasteboardItem()
            for (type, data) in slot { item.setData(data, forType: type) }
            // 标成临时内容：剪贴板历史工具（Paste、Maccy 等）不会把它记成新的一条。
            item.setData(Data(), forType: PasteboardSnapshot.transientType)
            return item
        }
        pasteboard.writeObjects(restored)
    }

    /// 剪贴板历史工具认的「别记这条」标记。
    static let transientType = NSPasteboard.PasteboardType("org.nspasteboard.TransientType")
}
