import Foundation
import ImageIO
import Vision

/// 本机 Apple Vision OCR 结果（对窗口截图做可见文字兜底，不申请任何新权限）。
struct WindowOCRResult: Equatable {
    let text: String
    let elapsedMs: Int
    let timedOut: Bool
    let error: String

    static func empty(error: String = "", timedOut: Bool = false, elapsedMs: Int = 0) -> WindowOCRResult {
        WindowOCRResult(text: "", elapsedMs: elapsedMs, timedOut: timedOut, error: error)
    }
}

private final class OCRResultBox {
    private let lock = NSLock()
    private var value: WindowOCRResult?

    func set(_ result: WindowOCRResult) {
        lock.lock()
        value = result
        lock.unlock()
    }

    func get() -> WindowOCRResult? {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

/// Apple Vision 文字识别（ImageIO 读图，不连接 WindowServer、不激活窗口、离线运行）。
enum WindowOCR {
    static let defaultLanguages = ["zh-Hans", "en-US"]
    static let defaultTimeout: TimeInterval = 1.4

    /// 纯 OCR 实现，按阅读顺序（上到下、同排左到右）返回每行文字。
    static func recognize(imageURL: URL, languages: [String] = defaultLanguages) -> WindowOCRResult {
        let started = Date()
        let ms: () -> Int = { Int(Date().timeIntervalSince(started) * 1000) }
        guard let source = CGImageSourceCreateWithURL(imageURL as CFURL, nil),
              let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil)
        else {
            return WindowOCRResult(text: "", elapsedMs: ms(), timedOut: false, error: "image_load_failed")
        }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = languages
        request.usesLanguageCorrection = true
        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        do {
            try handler.perform([request])
        } catch {
            return WindowOCRResult(text: "", elapsedMs: ms(), timedOut: false, error: "vision_failed")
        }
        let observations = (request.results ?? []).sorted { lhs, rhs in
            let ly = lhs.boundingBox.maxY
            let ry = rhs.boundingBox.maxY
            if abs(ly - ry) > 0.004 { return ly > ry }
            return lhs.boundingBox.minX < rhs.boundingBox.minX
        }
        var lines: [String] = []
        lines.reserveCapacity(observations.count)
        for observation in observations {
            guard let candidate = observation.topCandidates(1).first else { continue }
            let line = candidate.string.trimmingCharacters(in: .whitespacesAndNewlines)
            if !line.isEmpty { lines.append(line) }
        }
        return WindowOCRResult(
            text: lines.joined(separator: "\n"),
            elapsedMs: ms(),
            timedOut: false,
            error: ""
        )
    }

    /// 带硬超时的后台 OCR：超时丢弃结果，不阻塞 AppShot / 发送。
    static func recognize(
        imageURL: URL,
        timeout: TimeInterval,
        cancellation: ReadCancellationToken? = nil,
        queue: DispatchQueue = DispatchQueue.global(qos: .utility)
    ) -> WindowOCRResult {
        let started = Date()
        let box = OCRResultBox()
        let sem = DispatchSemaphore(value: 0)
        queue.async {
            let result = WindowOCR.recognize(imageURL: imageURL)
            box.set(result)
            sem.signal()
        }
        let wait = sem.wait(timeout: .now() + max(0, timeout))
        if cancellation?.isCancelled == true {
            return WindowOCRResult(text: "", elapsedMs: Int(Date().timeIntervalSince(started) * 1000), timedOut: true, error: "cancelled")
        }
        if wait == .timedOut {
            return WindowOCRResult(text: "", elapsedMs: Int(Date().timeIntervalSince(started) * 1000), timedOut: true, error: "ocr_timeout")
        }
        return box.get() ?? WindowOCRResult(text: "", elapsedMs: Int(Date().timeIntervalSince(started) * 1000), timedOut: false, error: "ocr_empty")
    }
}

/// AX / OCR / 视觉模型文本合并结果。
struct WindowTextMergeResult: Equatable {
    let text: String
    /// ax / ax+ocr / ocr / ax+ocr+vision / ocr+vision / vision / ax+vision
    let source: String
    /// 本次补充新增的行数（去重后）。
    let addedLineCount: Int
}

/// 把补充文本按行与已有文本合并去重：以规范化字符（忽略大小写/空白/标点）比较，
/// 长行再按字符二元组覆盖率（>=0.85）判定近似重复，避免 OCR 与 AX 同句重复堆叠。
enum WindowTextMerger {
    static let maxChars = 16000

    static func normalizeForMatch(_ raw: String) -> String {
        var out = ""
        out.reserveCapacity(raw.count)
        for scalar in raw.lowercased().unicodeScalars {
            let v = scalar.value
            if CharacterSet.whitespacesAndNewlines.contains(scalar) { continue }
            if CharacterSet.punctuationCharacters.contains(scalar) { continue }
            if CharacterSet.symbols.contains(scalar) { continue }
            if v == 0xFEFF || v == 0x200B || v == 0x200C || v == 0x200D { continue }
            out.unicodeScalars.append(scalar)
        }
        return out
    }

    private static func bigrams(_ s: String) -> Set<String> {
        let chars = Array(s)
        guard chars.count >= 2 else { return [] }
        var set = Set<String>()
        for i in 0..<(chars.count - 1) {
            set.insert(String(chars[i...i + 1]))
        }
        return set
    }

    private static func normalizedLines(_ raw: String) -> [String] {
        raw.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: true)
            .map { line in
                line.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
            }
            .filter { !$0.isEmpty }
    }

    private static func combineSource(_ base: String, adding token: String) -> String {
        var parts = base.split(separator: "+").map(String.init).filter { !$0.isEmpty }
        if !token.isEmpty && !parts.contains(token) { parts.append(token) }
        return parts.joined(separator: "+")
    }

    static func appendSupplement(
        baseText: String,
        baseSource: String,
        supplementText: String,
        label: String,
        token: String
    ) -> WindowTextMergeResult {
        let base = baseText.trimmingCharacters(in: .whitespacesAndNewlines)
        let lines = normalizedLines(supplementText)
        guard !lines.isEmpty else {
            return WindowTextMergeResult(text: base, source: base.isEmpty ? "" : baseSource, addedLineCount: 0)
        }
        var haystack = normalizeForMatch(base)
        var haystackBigrams = bigrams(haystack)
        var added: [String] = []
        for line in lines {
            let norm = normalizeForMatch(line)
            if norm.isEmpty { continue }
            if !haystack.isEmpty && haystack.contains(norm) { continue }
            if norm.count >= 8 && !haystackBigrams.isEmpty {
                let lineBigrams = bigrams(norm)
                if !lineBigrams.isEmpty {
                    let hit = lineBigrams.filter { haystackBigrams.contains($0) }.count
                    if Double(hit) / Double(lineBigrams.count) >= 0.85 { continue }
                }
            }
            added.append(line)
            haystack += norm
            haystackBigrams.formUnion(bigrams(norm))
        }
        guard !added.isEmpty else {
            return WindowTextMergeResult(text: base, source: base.isEmpty ? "" : baseSource, addedLineCount: 0)
        }
        let addition = added.joined(separator: "\n")
        var merged = base
        if !base.isEmpty {
            if !label.isEmpty {
                merged += "\n[\(label)]\n"
            } else {
                merged += "\n"
            }
        }
        merged += addition
        if merged.count > maxChars {
            let original = merged.count
            let marker = "\n…（窗口文字过长已截断：原 \(original) 字，保留前 \(max(0, maxChars - 24)) 字）"
            let keep = max(0, maxChars - marker.count)
            merged = String(merged.prefix(keep)) + marker
        }
        let source = base.isEmpty ? combineSource("", adding: token) : combineSource(baseSource, adding: token)
        return WindowTextMergeResult(text: merged, source: source, addedLineCount: added.count)
    }

    static func merge(axText: String, ocrText: String, visionText: String = "") -> WindowTextMergeResult {
        let ax = axText.trimmingCharacters(in: .whitespacesAndNewlines)
        var text = ax
        var source = ax.isEmpty ? "" : "ax"
        var added = 0
        if !ocrText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let merged = appendSupplement(
                baseText: text,
                baseSource: source,
                supplementText: ocrText,
                label: text.isEmpty ? "" : "OCR 补充",
                token: "ocr"
            )
            text = merged.text
            source = merged.source
            added += merged.addedLineCount
        }
        if !visionText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let merged = appendSupplement(
                baseText: text,
                baseSource: source,
                supplementText: visionText,
                label: text.isEmpty ? "" : "视觉模型补充",
                token: "vision"
            )
            text = merged.text
            source = merged.source
            added += merged.addedLineCount
        }
        return WindowTextMergeResult(text: text, source: source.isEmpty ? "ax" : source, addedLineCount: added)
    }
}

/// 可选本机 Magpie 网关视觉模型通道（只访问本机 127.0.0.1，不直连外部 provider、不保存 key）。
struct WindowVisionResult: Equatable {
    let text: String
    let model: String
    let elapsedMs: Int
    let error: String
    let timedOut: Bool
    let promptTokens: Int
    let completionTokens: Int
    let costUSD: Double
}

enum WindowVisionClient {
    static let defaultTimeout: TimeInterval = 8.0
    static let defaultGatewayURL = "http://127.0.0.1:3425"
    static let defaultModelPreference = ["group/god", "agy-cli/gemini-4-neon", "packyapi-gemini/gemini-4-neon"]
    static let prompt = "请按阅读顺序逐行转写截图里所有可见文字（保留标题、按钮、链接、代码块结构），不要总结，不要臆造，只输出转写文本。"

    static func gatewayURL(env: [String: String] = ProcessInfo.processInfo.environment) -> URL? {
        let raw = (env["A2ORCA_MAGPIE_URL"] ?? defaultGatewayURL).trimmingCharacters(in: .whitespacesAndNewlines)
        return URL(string: raw.hasSuffix("/") ? String(raw.dropLast()) : raw)
    }

    /// 从 /v1/models 响应里选一个声明支持 image 输入的模型：环境变量 > 偏好列表 > 第一个支持图片的模型。
    static func selectModel(modelsPayload: Data, preferred: [String] = defaultModelPreference, override: String? = nil) -> String? {
        let trimmedOverride = (override ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedOverride.isEmpty { return trimmedOverride }
        guard let parsed = try? JSONSerialization.jsonObject(with: modelsPayload) else { return nil }
        let list: [[String: Any]]
        if let object = parsed as? [String: Any] {
            list = (object["data"] as? [[String: Any]]) ?? []
        } else if let array = parsed as? [[String: Any]] {
            list = array
        } else {
            list = []
        }
        var imageModels: [String] = []
        for item in list {
            guard let id = item["id"] as? String, !id.isEmpty else { continue }
            let modalities = item["modalities"] as? [String: Any]
            let inputs = (modalities?["input"] as? [String]) ?? []
            if inputs.contains("image") { imageModels.append(id) }
        }
        guard !imageModels.isEmpty else { return nil }
        for candidate in preferred where imageModels.contains(candidate) { return candidate }
        return imageModels.first
    }

    /// 纯请求体构建（测试用）。
    static func requestBody(model: String, imageBase64: String, mimeType: String = "image/png", maxTokens: Int = 2048) -> Data? {
        let payload: [String: Any] = [
            "model": model,
            "messages": [
                [
                    "role": "user",
                    "content": [
                        ["type": "text", "text": prompt],
                        ["type": "image_url", "image_url": ["url": "data:\(mimeType);base64,\(imageBase64)"]],
                    ],
                ],
            ],
            "max_tokens": maxTokens,
            "temperature": 0,
        ]
        return try? JSONSerialization.data(withJSONObject: payload)
    }

    private static func httpJSON(url: URL, method: String = "GET", body: Data? = nil, timeout: TimeInterval) -> (Data?, Int, String) {
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = max(0.1, timeout)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        if let body {
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = max(0.1, timeout)
        config.timeoutIntervalForResource = max(0.1, timeout)
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        let session = URLSession(configuration: config)
        var outData: Data?
        var status = 0
        var errText = ""
        let sem = DispatchSemaphore(value: 0)
        let task = session.dataTask(with: request) { data, response, error in
            outData = data
            if let http = response as? HTTPURLResponse { status = http.statusCode }
            if let error { errText = error.localizedDescription }
            sem.signal()
        }
        task.resume()
        let wait = sem.wait(timeout: .now() + max(0.1, timeout) + 0.2)
        if wait == .timedOut {
            task.cancel()
            session.invalidateAndCancel()
            return (nil, 0, "timeout")
        }
        session.finishTasksAndInvalidate()
        return (outData, status, errText)
    }

    static func recognize(
        imageURL: URL,
        timeout: TimeInterval = defaultTimeout,
        env: [String: String] = ProcessInfo.processInfo.environment
    ) -> WindowVisionResult {
        let started = Date()
        let ms: () -> Int = { Int(Date().timeIntervalSince(started) * 1000) }
        guard let base = gatewayURL(env: env) else {
            return WindowVisionResult(text: "", model: "", elapsedMs: ms(), error: "bad_gateway_url", timedOut: false, promptTokens: 0, completionTokens: 0, costUSD: 0)
        }
        guard let imageData = try? Data(contentsOf: imageURL), !imageData.isEmpty else {
            return WindowVisionResult(text: "", model: "", elapsedMs: ms(), error: "image_read_failed", timedOut: false, promptTokens: 0, completionTokens: 0, costUSD: 0)
        }
        let modelURL = base.appendingPathComponent("v1/models")
        let (modelsData, modelsStatus, modelsErr) = httpJSON(url: modelURL, timeout: min(2.0, timeout))
        if modelsStatus != 200 || modelsData == nil {
            return WindowVisionResult(text: "", model: "", elapsedMs: ms(), error: modelsErr.isEmpty ? "models_http_\(modelsStatus)" : modelsErr, timedOut: modelsErr == "timeout", promptTokens: 0, completionTokens: 0, costUSD: 0)
        }
        guard let model = selectModel(
            modelsPayload: modelsData ?? Data(),
            override: env["A2ORCA_VISION_MODEL"]
        ) else {
            return WindowVisionResult(text: "", model: "", elapsedMs: ms(), error: "no_image_model", timedOut: false, promptTokens: 0, completionTokens: 0, costUSD: 0)
        }
        let remaining = max(0.2, timeout - Date().timeIntervalSince(started))
        let b64 = imageData.base64EncodedString()
        guard let body = requestBody(model: model, imageBase64: b64) else {
            return WindowVisionResult(text: "", model: model, elapsedMs: ms(), error: "encode_failed", timedOut: false, promptTokens: 0, completionTokens: 0, costUSD: 0)
        }
        let chatURL = base.appendingPathComponent("v1/chat/completions")
        let (data, status, err) = httpJSON(url: chatURL, method: "POST", body: body, timeout: remaining)
        if err == "timeout" {
            return WindowVisionResult(text: "", model: model, elapsedMs: ms(), error: "timeout", timedOut: true, promptTokens: 0, completionTokens: 0, costUSD: 0)
        }
        guard status == 200, let data else {
            return WindowVisionResult(text: "", model: model, elapsedMs: ms(), error: err.isEmpty ? "http_\(status)" : err, timedOut: false, promptTokens: 0, completionTokens: 0, costUSD: 0)
        }
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = object["choices"] as? [[String: Any]],
              let message = choices.first?["message"] as? [String: Any],
              let content = message["content"] as? String
        else {
            return WindowVisionResult(text: "", model: model, elapsedMs: ms(), error: "bad_response", timedOut: false, promptTokens: 0, completionTokens: 0, costUSD: 0)
        }
        let usage = object["usage"] as? [String: Any]
        let promptTokens = (usage?["prompt_tokens"] as? Int) ?? 0
        let completionTokens = (usage?["completion_tokens"] as? Int) ?? 0
        let text = content.trimmingCharacters(in: .whitespacesAndNewlines)
        return WindowVisionResult(
            text: text,
            model: model,
            elapsedMs: ms(),
            error: text.isEmpty ? "empty" : "",
            timedOut: false,
            promptTokens: promptTokens,
            completionTokens: completionTokens,
            costUSD: 0
        )
    }

    /// 异步调用（用于面板后台补充，不阻塞主线程/发送）。
    static func recognizeAsync(
        imageURL: URL,
        timeout: TimeInterval = defaultTimeout,
        env: [String: String] = ProcessInfo.processInfo.environment,
        completion: @escaping (WindowVisionResult) -> Void
    ) {
        DispatchQueue.global(qos: .utility).async {
            let result = recognize(imageURL: imageURL, timeout: timeout, env: env)
            completion(result)
        }
    }
}
