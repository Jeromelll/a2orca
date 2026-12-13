import AppKit

/// 两项系统权限：辅助功能（读选中文字、模拟 ⌘C）与屏幕录制（screencapture）。
///
/// 只在真正用到时提示（第一次按热键 / 第一次截图），不跑 `tccutil`，不写系统库文件。
enum Permissions {
    private static var askedAccessibility = false
    private static var askedScreenCapture = false

    static var accessibilityTrusted: Bool { AXIsProcessTrusted() }

    static var screenCaptureGranted: Bool { CGPreflightScreenCaptureAccess() }

    /// 系统授权提示（异步弹窗，不阻塞主线程）。
    static func promptAccessibilityIfNeeded() {
        guard !accessibilityTrusted, !askedAccessibility else { return }
        askedAccessibility = true
        let options: [String: Any] = [
            kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true
        ]
        _ = AXIsProcessTrustedWithOptions(options as CFDictionary)
    }

    /// `CGRequestScreenCaptureAccess` 会弹系统提示；返回当前是否已授权。
    @discardableResult
    static func requestScreenCaptureIfNeeded() -> Bool {
        if screenCaptureGranted { return true }
        guard !askedScreenCapture else { return false }
        askedScreenCapture = true
        return CGRequestScreenCaptureAccess()
    }

    static func openPane(accessibility: Bool) {
        let raw = accessibility
            ? "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
            : "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture"
        guard let url = URL(string: raw) else { return }
        NSWorkspace.shared.open(url)
    }
}
