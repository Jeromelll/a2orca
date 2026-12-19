import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

// A2Orca AX 评测采集器（只读 AX + 截图 + 本机 OCR/可选本机视觉模型；不激活任何窗口）。
struct Options {
    var name = ""
    var bundleId = ""
    var pid: pid_t? = nil
    var titleContains = ""
    var screenshotOut = ""
    var withVision = false
    var checkOnly = false
    var closeOnly = false
    var almaOCRPath = "/Applications/Alma.app/Contents/Resources/alma-server/resources/activity-helpers/alma-ocr"
    var budget: TimeInterval = 0.8
}

func parseOptions() -> Options {
    var o = Options()
    var args = Array(CommandLine.arguments.dropFirst())
    while !args.isEmpty {
        let arg = args.removeFirst()
        func next() -> String { args.isEmpty ? "" : args.removeFirst() }
        switch arg {
        case "--name": o.name = next()
        case "--bundle": o.bundleId = next()
        case "--pid": o.pid = pid_t(next()) ?? nil
        case "--title-contains": o.titleContains = next()
        case "--screenshot-out": o.screenshotOut = next()
        case "--with-vision": o.withVision = true
        case "--check": o.checkOnly = true
        case "--close-only": o.closeOnly = true
        case "--alma-ocr": o.almaOCRPath = next()
        case "--budget": o.budget = TimeInterval(next()) ?? 0.8
        default: break
        }
    }
    return o
}

struct WindowTarget {
    let windowID: CGWindowID
    let pid: pid_t
    let title: String
    let bounds: CGRect
    let ownerName: String
    let bundleId: String
}

func findTarget(_ opts: Options) -> WindowTarget? {
    guard let raw = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return nil }
    var candidates: [WindowTarget] = []
    for item in raw {
        guard let idNum = item[kCGWindowNumber as String] as? NSNumber,
              let pidNum = item[kCGWindowOwnerPID as String] as? NSNumber,
              let layer = (item[kCGWindowLayer as String] as? NSNumber)?.intValue, layer == 0
        else { continue }
        let alpha = (item[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 0
        guard alpha > 0 else { continue }
        var bounds = CGRect.zero
        if let dict = item[kCGWindowBounds as String] as? NSDictionary {
            _ = CGRectMakeWithDictionaryRepresentation(dict, &bounds)
        }
        guard bounds.width >= 120, bounds.height >= 120 else { continue }
        let pid = pid_t(pidNum.int32Value)
        let ownerName = (item[kCGWindowOwnerName as String] as? String) ?? ""
        let title = (item[kCGWindowName as String] as? String) ?? ""
        let bundle = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier ?? ""
        if let wantedPid = opts.pid, pid != wantedPid { continue }
        if !opts.bundleId.isEmpty && bundle != opts.bundleId { continue }
        if !opts.titleContains.isEmpty && !title.localizedCaseInsensitiveContains(opts.titleContains) { continue }
        candidates.append(WindowTarget(
            windowID: CGWindowID(idNum.uint32Value),
            pid: pid,
            title: title,
            bounds: bounds,
            ownerName: ownerName,
            bundleId: bundle
        ))
    }
    return candidates.first
}

func runProcess(_ path: String, _ arguments: [String], timeout: TimeInterval = 4.0) -> (status: Int32, stdout: Data, stderr: Data, timedOut: Bool) {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: path)
    process.arguments = arguments
    let outPipe = Pipe()
    let errPipe = Pipe()
    process.standardOutput = outPipe
    process.standardError = errPipe
    do { try process.run() } catch { return (-1, Data(), Data(), false) }
    let deadline = Date().addingTimeInterval(timeout)
    while process.isRunning && Date() < deadline { usleep(20_000) }
    if process.isRunning {
        process.terminate()
        usleep(120_000)
        if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        process.waitUntilExit()
        return (-2, Data(), Data(), true)
    }
    process.waitUntilExit()
    return (process.terminationStatus, outPipe.fileHandleForReading.readDataToEndOfFile(), errPipe.fileHandleForReading.readDataToEndOfFile(), false)
}

func captureWindow(_ windowID: CGWindowID, to path: String) -> Bool {
    let result = runProcess("/usr/sbin/screencapture", ["-x", "-o", "-l", String(windowID), path], timeout: 4.0)
    return result.status == 0 && FileManager.default.fileExists(atPath: path)
}

// ---- 旧版（3.2.2）采集与格式化，用于前后对照 ----
let legacyUsefulRoles: Set<String> = [
    "AXWindow", "AXSheet", "AXDialog", "AXHeading", "AXLink", "AXStaticText", "AXButton", "AXTextField",
    "AXTextArea", "AXSecureTextField", "AXComboBox", "AXPopUpButton", "AXCheckBox", "AXRadioButton",
    "AXRadioGroup", "AXSlider", "AXGroup", "AXList", "AXOutline", "AXRow", "AXCell", "AXTable",
    "AXColumn", "AXWebArea", "AXScrollArea", "AXImage", "AXTabGroup", "AXToolbar", "AXSplitGroup",
    "AXParagraph", "AXSection", "AXMenuButton", "AXDisclosureTriangle", "AXIncrementor", "AXColorWell",
    "AXDateField", "AXBrowser",
]
let legacyContentRoles: Set<String> = [
    "AXStaticText", "AXHeading", "AXLink", "AXButton", "AXTextField", "AXTextArea", "AXSecureTextField",
    "AXComboBox", "AXCheckBox", "AXRadioButton", "AXParagraph", "AXCell", "AXPopUpButton", "AXMenuItem",
    "AXMenuButton", "AXImage", "AXSlider", "AXDisclosureTriangle", "AXDateField", "AXIncrementor",
]
let legacyIgnoredRoles: Set<String> = [
    "AXUnknown", "AXMenuBar", "AXMenuBarItem", "AXMenu", "AXScrollBar", "AXValueIndicator",
    "AXSplitter", "AXGrowArea", "AXRuler",
]

func legacyNormalize(_ raw: String, maxChars: Int = 200) -> String {
    guard maxChars > 0 else { return "" }
    var out = ""
    var pendingSpace = false
    for scalar in raw.unicodeScalars {
        if scalar.properties.isWhitespace || CharacterSet.controlCharacters.contains(scalar) {
            if !out.isEmpty { pendingSpace = true }
            continue
        }
        if pendingSpace { out.append(" "); pendingSpace = false }
        out.unicodeScalars.append(scalar)
    }
    if out.count <= maxChars { return out }
    return String(out.prefix(max(0, maxChars - 1))) + "…"
}

func legacyUseful(role: String, title: String, value: String, desc: String) -> Bool {
    let r = legacyNormalize(role, maxChars: 64)
    if legacyUsefulRoles.contains(r) { return true }
    if r.isEmpty || legacyIgnoredRoles.contains(r) { return false }
    if !legacyNormalize(title).isEmpty { return true }
    let safe = r == "AXSecureTextField" ? "" : value
    if !legacyNormalize(safe).isEmpty { return true }
    if !legacyNormalize(desc).isEmpty { return true }
    return false
}

func legacyContent(role: String, title: String, value: String, desc: String) -> Bool {
    let r = legacyNormalize(role, maxChars: 64)
    guard legacyContentRoles.contains(r) else { return false }
    if !legacyNormalize(title).isEmpty { return true }
    let safe = r == "AXSecureTextField" ? "" : value
    if !legacyNormalize(safe).isEmpty { return true }
    if !legacyNormalize(desc).isEmpty { return true }
    return false
}

func legacyEscape(_ s: String) -> String {
    s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
}

func legacyLine(_ node: AXNode) -> String {
    let role = legacyNormalize(node.role, maxChars: 64)
    let r = role.isEmpty ? "AXUnknown" : role
    let title = legacyNormalize(node.title)
    let value = legacyNormalize(r == "AXSecureTextField" ? "" : node.value)
    let desc = legacyNormalize(node.description)
    var parts = [r]
    if !title.isEmpty { parts.append("\"\(legacyEscape(title))\"") }
    if !value.isEmpty { parts.append("value=\"\(legacyEscape(value))\"") }
    if !desc.isEmpty { parts.append("desc=\"\(legacyEscape(desc))\"") }
    return parts.joined(separator: " ")
}

struct LegacyResult {
    let text: String
    let contentNodes: Int
    let elapsedMs: Int
}

func legacyFormat(_ root: AXNode) -> (text: String, contentNodes: Int, rendered: Int) {
    var lines: [String] = []
    var rendered = 0
    var content = 0
    var depthTruncated = false
    var nodeTruncated = false
    var stopped = false
    func emit(_ node: AXNode, depth: Int) {
        if stopped { return }
        if depth > 12 { depthTruncated = true; return }
        let useful = legacyUseful(role: node.role, title: node.title, value: node.value, desc: node.description)
        if useful {
            if rendered >= 400 { nodeTruncated = true; stopped = true; return }
            rendered += 1
            if legacyContent(role: node.role, title: node.title, value: node.value, desc: node.description) { content += 1 }
            lines.append(String(repeating: "  ", count: max(0, depth)) + legacyLine(node))
        }
        for child in node.children {
            if stopped { break }
            emit(child, depth: depth + 1)
        }
    }
    emit(root, depth: 0)
    if depthTruncated { lines.append("…（AX 树深度超过 12 层，已截断）") }
    if nodeTruncated { lines.append("…（AX 节点超过 400 个，已截断）") }
    var raw = lines.joined(separator: "\n")
    if raw.count > 12000 {
        let original = raw.count
        let keep = 12000 - 24
        raw = String(raw.prefix(max(0, keep))) + "\n…（窗口文字过长已截断：原 \(original) 字，保留前 \(keep) 字）"
    }
    return (raw, content, rendered)
}

func copyAXString(_ el: AXUIElement, _ attr: String) -> String {
    var ref: CFTypeRef?
    guard AXUIElementCopyAttributeValue(el, attr as CFString, &ref) == .success, let ref else { return "" }
    if let s = ref as? String { return s }
    if let a = ref as? NSAttributedString { return a.string }
    if let n = ref as? NSNumber { return n.stringValue }
    if let u = ref as? URL { return u.absoluteString }
    return ""
}

func copyAXChildren(_ el: AXUIElement) -> [AXUIElement] {
    var ref: CFTypeRef?
    guard AXUIElementCopyAttributeValue(el, kAXChildrenAttribute as CFString, &ref) == .success,
          let ref, CFGetTypeID(ref) == CFArrayGetTypeID()
    else { return [] }
    let arr = ref as! CFArray
    var out: [AXUIElement] = []
    for i in 0..<CFArrayGetCount(arr) {
        if let raw = CFArrayGetValueAtIndex(arr, i) {
            out.append(Unmanaged<AXUIElement>.fromOpaque(raw).takeUnretainedValue())
        }
    }
    return out
}

func legacyCollect(_ target: WindowTarget, budget: TimeInterval) -> LegacyResult {
    let started = Date()
    let deadline = started.addingTimeInterval(budget)
    let appEl = AXUIElementCreateApplication(target.pid)
    AXUIElementSetMessagingTimeout(appEl, 0.25)
    _ = AXUIElementSetAttributeValue(appEl, "AXManualAccessibility" as CFString, kCFBooleanTrue)
    _ = AXUIElementSetAttributeValue(appEl, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
    var windowsRef: CFTypeRef?
    var windowEls: [AXUIElement] = []
    if AXUIElementCopyAttributeValue(appEl, kAXWindowsAttribute as CFString, &windowsRef) == .success,
       let windowsRef, CFGetTypeID(windowsRef) == CFArrayGetTypeID() {
        let arr = windowsRef as! CFArray
        for i in 0..<CFArrayGetCount(arr) {
            if let raw = CFArrayGetValueAtIndex(arr, i) {
                windowEls.append(Unmanaged<AXUIElement>.fromOpaque(raw).takeUnretainedValue())
            }
        }
    }
    var candidates: [AXWindowCandidateInfo] = []
    for el in windowEls {
        let t = copyAXString(el, kAXTitleAttribute as String)
        var posRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        var origin = CGPoint.zero
        var size = CGSize.zero
        if AXUIElementCopyAttributeValue(el, kAXPositionAttribute as CFString, &posRef) == .success,
           let posRef, CFGetTypeID(posRef) == AXValueGetTypeID() {
            _ = AXValueGetValue(posRef as! AXValue, .cgPoint, &origin)
        }
        if AXUIElementCopyAttributeValue(el, kAXSizeAttribute as CFString, &sizeRef) == .success,
           let sizeRef, CFGetTypeID(sizeRef) == AXValueGetTypeID() {
            _ = AXValueGetValue(sizeRef as! AXValue, .cgSize, &size)
        }
        candidates.append(AXWindowCandidateInfo(title: t, bounds: CGRect(origin: origin, size: size)))
    }
    guard let idx = AXWindowMatcher.matchIndex(targetTitle: target.title, targetBounds: target.bounds, candidates: candidates), idx < windowEls.count else {
        return LegacyResult(text: "", contentNodes: 0, elapsedMs: Int(Date().timeIntervalSince(started) * 1000))
    }
    let rootEl = windowEls[idx]
    var visited = 0
    var usefulCount = 0
    func readNode(_ el: AXUIElement, depth: Int) -> AXNode? {
        if visited >= 1500 || Date() >= deadline { return nil }
        visited += 1
        AXUIElementSetMessagingTimeout(el, 0.25)
        let role = copyAXString(el, kAXRoleAttribute as String)
        let title = copyAXString(el, kAXTitleAttribute as String)
        let value = role == "AXSecureTextField" ? "" : copyAXString(el, kAXValueAttribute as String)
        let desc = copyAXString(el, kAXDescriptionAttribute as String)
        if legacyUseful(role: role, title: title, value: value, desc: desc) {
            if usefulCount >= 401 { return nil }
            usefulCount += 1
        }
        var childNodes: [AXNode] = []
        if depth < 13 && Date() < deadline {
            for child in copyAXChildren(el) {
                if visited >= 1500 || Date() >= deadline { break }
                if let node = readNode(child, depth: depth + 1) { childNodes.append(node) }
            }
        }
        return AXNode(role: role, title: title, value: value, description: desc, children: childNodes)
    }
    guard let root = readNode(rootEl, depth: 0) else {
        return LegacyResult(text: "", contentNodes: 0, elapsedMs: Int(Date().timeIntervalSince(started) * 1000))
    }
    let formatted = legacyFormat(root)
    return LegacyResult(
        text: formatted.text,
        contentNodes: formatted.contentNodes,
        elapsedMs: Int(Date().timeIntervalSince(started) * 1000)
    )
}

func jsonInt(_ v: Int?) -> Any { v ?? NSNull() }

let opts = parseOptions()
let app = NSApplication.shared
app.setActivationPolicy(.accessory)

var out: [String: Any] = ["name": opts.name, "ok": false]
guard let target = findTarget(opts) else {
    out["error"] = "window_not_found"
    let data = try! JSONSerialization.data(withJSONObject: out, options: [.sortedKeys])
    print(String(data: data, encoding: .utf8)!)
    exit(0)
}
if opts.checkOnly {
    out["found"] = true
    out["windowId"] = Int(target.windowID)
    out["title"] = target.title
    out["bundleId"] = target.bundleId
    out["ok"] = true
    let data = try! JSONSerialization.data(withJSONObject: out, options: [.sortedKeys])
    print(String(data: data, encoding: .utf8)!)
    exit(0)
}
if opts.closeOnly {
    let appEl = AXUIElementCreateApplication(target.pid)
    AXUIElementSetMessagingTimeout(appEl, 0.5)
    var windowsRef: CFTypeRef?
    var closed = false
    if AXUIElementCopyAttributeValue(appEl, kAXWindowsAttribute as CFString, &windowsRef) == .success,
       let windowsRef, CFGetTypeID(windowsRef) == CFArrayGetTypeID() {
        let arr = windowsRef as! CFArray
        var windowEls: [AXUIElement] = []
        var candidates: [AXWindowCandidateInfo] = []
        for i in 0..<CFArrayGetCount(arr) {
            if let raw = CFArrayGetValueAtIndex(arr, i) {
                let el = Unmanaged<AXUIElement>.fromOpaque(raw).takeUnretainedValue()
                windowEls.append(el)
                var posRef: CFTypeRef?
                var sizeRef: CFTypeRef?
                var origin = CGPoint.zero
                var size = CGSize.zero
                if AXUIElementCopyAttributeValue(el, kAXPositionAttribute as CFString, &posRef) == .success,
                   let posRef, CFGetTypeID(posRef) == AXValueGetTypeID() {
                    _ = AXValueGetValue(posRef as! AXValue, .cgPoint, &origin)
                }
                if AXUIElementCopyAttributeValue(el, kAXSizeAttribute as CFString, &sizeRef) == .success,
                   let sizeRef, CFGetTypeID(sizeRef) == AXValueGetTypeID() {
                    _ = AXValueGetValue(sizeRef as! AXValue, .cgSize, &size)
                }
                candidates.append(AXWindowCandidateInfo(title: copyAXString(el, kAXTitleAttribute as String), bounds: CGRect(origin: origin, size: size)))
            }
        }
        if let idx = AXWindowMatcher.matchIndex(targetTitle: target.title, targetBounds: target.bounds, candidates: candidates), idx < windowEls.count {
            var closeRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(windowEls[idx], kAXCloseButtonAttribute as CFString, &closeRef) == .success,
               let closeRef, CFGetTypeID(closeRef) == AXUIElementGetTypeID() {
                let button = closeRef as! AXUIElement
                closed = AXUIElementPerformAction(button, kAXPressAction as CFString) == .success
            }
        }
    }
    out["closed"] = closed
    out["ok"] = closed
    let data = try! JSONSerialization.data(withJSONObject: out, options: [.sortedKeys])
    print(String(data: data, encoding: .utf8)!)
    exit(0)
}
out["windowId"] = Int(target.windowID)
out["pid"] = Int(target.pid)
out["title"] = target.title
out["ownerName"] = target.ownerName
out["bundleId"] = target.bundleId
out["bounds"] = ["x": target.bounds.minX, "y": target.bounds.minY, "w": target.bounds.width, "h": target.bounds.height]
out["frontmostBefore"] = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? ""

let shotPath = opts.screenshotOut.isEmpty ? "/tmp/a2orca-ax-eval-\(opts.name)-\(UUID().uuidString.prefix(8)).png" : opts.screenshotOut
let shotOK = captureWindow(target.windowID, to: shotPath)
out["screenshotPath"] = shotOK ? shotPath : ""
if !shotOK {
    out["error"] = "screenshot_failed"
    let data = try! JSONSerialization.data(withJSONObject: out, options: [.sortedKeys])
    print(String(data: data, encoding: .utf8)!)
    exit(0)
}

// 旧版
let legacy = legacyCollect(target, budget: opts.budget)
out["old"] = [
    "text": legacy.text,
    "chars": legacy.text.count,
    "contentNodes": legacy.contentNodes,
    "latencyMs": legacy.elapsedMs,
]

// 新版 AX
let axTarget = AXCaptureTarget(
    pid: target.pid,
    windowTitle: target.title,
    windowBounds: target.bounds,
    appName: target.ownerName,
    bundleId: target.bundleId
)
let newStart = Date()
let newResult = AXWindowTextCollector.collect(target: axTarget, budget: opts.budget)
let newMs = Int(Date().timeIntervalSince(newStart) * 1000)
out["newAx"] = [
    "status": newResult.status.rawValue,
    "text": newResult.text,
    "chars": newResult.text.count,
    "latencyMs": newMs,
]

// 本机 Vision OCR
let ocrStart = Date()
let ocr = WindowOCR.recognize(imageURL: URL(fileURLWithPath: shotPath))
let ocrMs = Int(Date().timeIntervalSince(ocrStart) * 1000)
out["ocr"] = [
    "text": ocr.text,
    "chars": ocr.text.count,
    "latencyMs": ocrMs,
    "timedOut": ocr.timedOut,
    "error": ocr.error,
]

// 合并 AX + OCR
let mergeStart = Date()
let mergedOCR = WindowTextMerger.merge(axText: newResult.status == .ok ? newResult.text : "", ocrText: ocr.text)
let mergeMs = Int(Date().timeIntervalSince(mergeStart) * 1000)
out["merged"] = [
    "text": mergedOCR.text,
    "chars": mergedOCR.text.count,
    "source": mergedOCR.source,
    "addedLines": mergedOCR.addedLineCount,
    "latencyMs": mergeMs,
]

// Alma 同款读取：可只读复现的是它打包的 Vision OCR 助手；其内嵌 Swift frontWindow 仅返回窗口标题/URL，不提供整窗 AX 正文
let almaStart = Date()
var almaText = ""
var almaError = ""
if FileManager.default.isExecutableFile(atPath: opts.almaOCRPath) {
    let alma = runProcess(opts.almaOCRPath, [shotPath, "zh-Hans,en-US"], timeout: 4.0)
    if alma.status == 0 {
        almaText = String(data: alma.stdout, encoding: .utf8) ?? ""
        almaText = almaText.trimmingCharacters(in: .whitespacesAndNewlines)
    } else {
        almaError = "exit_\(alma.status)"
    }
} else {
    almaError = "alma_ocr_not_found"
}
let almaMs = Int(Date().timeIntervalSince(almaStart) * 1000)
out["almaOcr"] = [
    "text": almaText,
    "chars": almaText.count,
    "latencyMs": almaMs,
    "error": almaError,
    "note": "Alma server.mjs 内嵌 Swift frontWindow 助手只返回焦点窗口标题/URL，不提供整窗 AX 正文；此处复跑其随包的 Vision OCR 助手 alma-ocr 作为同类读取对照。",
]

// 可选视觉模型
if opts.withVision {
    let vision = WindowVisionClient.recognize(imageURL: URL(fileURLWithPath: shotPath), timeout: WindowVisionClient.defaultTimeout)
    let mergedVision = WindowTextMerger.merge(
        axText: newResult.status == .ok ? newResult.text : "",
        ocrText: ocr.text,
        visionText: vision.text
    )
    out["vision"] = [
        "ok": !vision.text.isEmpty,
        "text": vision.text,
        "model": vision.model,
        "latencyMs": vision.elapsedMs,
        "timedOut": vision.timedOut,
        "error": vision.error,
        "promptTokens": vision.promptTokens,
        "completionTokens": vision.completionTokens,
        "mergedText": mergedVision.text,
        "mergedChars": mergedVision.text.count,
        "source": mergedVision.source,
        "addedLines": mergedVision.addedLineCount,
        "recallSource": "ax+ocr+vision",
    ]
}
out["frontmostAfter"] = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? ""
out["ok"] = true
let data = try! JSONSerialization.data(withJSONObject: out, options: [.sortedKeys])
print(String(data: data, encoding: .utf8)!)
