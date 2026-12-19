import Foundation

/// outbox 历史记录状态。
enum HistoryStatus: Equatable {
    case sent
    case failed
    case pending
    case unknown(String)

    init(raw: String) {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "sent":
            self = .sent
        case "failed":
            self = .failed
        case "pending":
            self = .pending
        default:
            self = .unknown(raw)
        }
    }

    var badgeText: String {
        switch self {
        case .sent:
            return "✅ 已送达"
        case .failed:
            return "❌ 失败"
        case .pending:
            return "⏳ 待发"
        case .unknown(let raw):
            return raw.isEmpty ? "未知" : raw
        }
    }
}

/// 一条 outbox 发送记录（纯数据模型，供控制台历史记录标签页与单测使用）。
struct HistoryEntry: Equatable {
    let id: String
    let status: HistoryStatus
    let createdAtRaw: String
    let createdAt: Date?
    let updatedAtRaw: String
    let updatedAt: Date?
    let attempts: Int
    let bot: String
    let subject: String
    let body: String
    let chatMode: String
    let chatId: String?
    let messageId: String?
    let error: String?
    let fileURL: URL

    var source: String {
        HistoryStore.extractSource(from: body)
    }

    var summary: String {
        HistoryStore.extractSummary(subject: subject, body: body, fallback: id)
    }

    var modeDisplay: String {
        chatMode == "new" ? "新建会话" : "固定入口"
    }

    var targetAndModeDisplay: String {
        "\(bot) · \(modeDisplay)"
    }

    var formattedTime: String {
        HistoryStore.formatTime(date: createdAt, raw: createdAtRaw)
    }

    /// 与 bridge `outbox.STALE_PENDING_MS` 一致的 3 分钟安全阈值。
    static let stalePendingThreshold: TimeInterval = 3 * 60

    /// 超过安全阈值仍是 pending 的条目视为中断遗留：bridge 可接管重发，App 侧也应允许重试。
    func isStalePending(now: Date = Date()) -> Bool {
        guard status == .pending else { return false }
        guard let at = updatedAt ?? createdAt else { return false }
        return now.timeIntervalSince(at) >= Self.stalePendingThreshold
    }

    /// 可重发：失败条目，或已陈旧（>3 分钟）的 pending。
    func isRetryable(now: Date = Date()) -> Bool {
        status == .failed || isStalePending(now: now)
    }
}

struct HistoryStats: Equatable {
    let total: Int
    let sent: Int
    let failed: Int
    let pending: Int

    var summaryText: String {
        if total == 0 {
            return "暂无发送记录"
        }
        if pending > 0 {
            return "最近 \(total) 条 · 已送达 \(sent) · 失败 \(failed) · 待发 \(pending)"
        }
        return "最近 \(total) 条 · 已送达 \(sent) · 失败 \(failed)"
    }
}

struct HistoryLoadResult: Equatable {
    let entries: [HistoryEntry]
    let stats: HistoryStats
    /// 本次实际读取检查的文件数（用于验证按文件名先截断，不扫描全部陈旧文件）。
    let inspectedFiles: Int
}

/// 只读扫描 `~/Library/Application Support/a2orca/outbox/*.json` 的历史台账模块。
/// 支持依赖注入目录，按文件名倒序先截断再解析，坏 JSON / 缺字段 / 空目录均容错不崩溃。
struct HistoryStore {
    let directory: URL

    init(directory: URL = BotCatalog.outboxDirectory()) {
        self.directory = directory
    }

    func load(limit: Int = 100) -> HistoryLoadResult {
        loadRecent(limit: limit)
    }

    /// 先按文件名（含 ISO 时间戳前缀）倒序排列，再逐个解析，达到 `limit` 条即停；
    /// 遇到坏 JSON 跳过并继续向后补齐（设上限缓冲防止海量坏文件阻塞）。
    func loadRecent(limit: Int = 100) -> HistoryLoadResult {
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            return HistoryLoadResult(
                entries: [],
                stats: HistoryStats(total: 0, sent: 0, failed: 0, pending: 0),
                inspectedFiles: 0
            )
        }

        let sortedJSONs = urls
            .filter { $0.pathExtension.lowercased() == "json" }
            .sorted { $0.lastPathComponent > $1.lastPathComponent }

        let targetCount = limit > 0 ? limit : Int.max
        let maxInspect = limit > 0 ? (limit + 25) : Int.max

        var parsed: [HistoryEntry] = []
        var inspected = 0
        for url in sortedJSONs {
            if parsed.count >= targetCount || inspected >= maxInspect {
                break
            }
            inspected += 1
            guard let entry = Self.parseFile(at: url) else { continue }
            parsed.append(entry)
        }

        parsed.sort { lhs, rhs in
            if lhs.createdAtRaw != rhs.createdAtRaw {
                return lhs.createdAtRaw > rhs.createdAtRaw
            }
            return lhs.id > rhs.id
        }

        var sent = 0
        var failed = 0
        var pending = 0
        for item in parsed {
            switch item.status {
            case .sent:
                sent += 1
            case .failed:
                failed += 1
            case .pending:
                pending += 1
            case .unknown:
                break
            }
        }
        return HistoryLoadResult(
            entries: parsed,
            stats: HistoryStats(total: parsed.count, sent: sent, failed: failed, pending: pending),
            inspectedFiles: inspected
        )
    }

    static func parseFile(at url: URL) -> HistoryEntry? {
        guard let data = try? Data(contentsOf: url),
              let raw = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }

        let id = stringValue(raw["id"]) ?? url.deletingPathExtension().lastPathComponent
        guard !id.isEmpty else { return nil }

        let statusRaw = stringValue(raw["status"]) ?? "unknown"
        let createdAtRaw = stringValue(raw["createdAt"]) ?? ""
        let updatedAtRaw = stringValue(raw["updatedAt"]) ?? createdAtRaw
        let attempts = intValue(raw["attempts"]) ?? 0
        let bot = nonEmptyString(raw["bot"]) ?? "未知 Bot"
        let subject = stringValue(raw["subject"]) ?? ""
        let body = stringValue(raw["body"]) ?? ""
        let chatMode = nonEmptyString(raw["chatMode"]) ?? "entry"
        let chatId = nonEmptyString(raw["chatId"])
        let messageId = nonEmptyString(raw["messageId"])
        let error = nonEmptyString(raw["lastError"]) ?? nonEmptyString(raw["error"])

        return HistoryEntry(
            id: id,
            status: HistoryStatus(raw: statusRaw),
            createdAtRaw: createdAtRaw,
            createdAt: parseISO8601(createdAtRaw),
            updatedAtRaw: updatedAtRaw,
            updatedAt: parseISO8601(updatedAtRaw),
            attempts: attempts,
            bot: bot,
            subject: subject,
            body: body,
            chatMode: chatMode,
            chatId: chatId,
            messageId: messageId,
            error: error,
            fileURL: url
        )
    }

    static func extractSource(from body: String) -> String {
        for rawLine in body.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.hasPrefix("来源：") {
                return String(line.dropFirst("来源：".count)).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if line.hasPrefix("来源 App：") {
                return String(line.dropFirst("来源 App：".count)).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return ""
    }

    static func extractSummary(subject: String, body: String, fallback: String) -> String {
        let trimmedSubject = collapseWhitespace(subject)
        if !trimmedSubject.isEmpty {
            return clip(trimmedSubject, maxLength: 80)
        }
        var instructionLine = ""
        var quoteLine = ""
        for rawLine in body.split(separator: "\n", omittingEmptySubsequences: true) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.hasPrefix("指令：") {
                let candidate = String(line.dropFirst("指令：".count)).trimmingCharacters(in: .whitespacesAndNewlines)
                if !candidate.isEmpty { instructionLine = candidate }
            } else if quoteLine.isEmpty && line.hasPrefix(">") {
                let candidate = String(line.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines)
                if !candidate.isEmpty { quoteLine = candidate }
            }
        }
        if !instructionLine.isEmpty { return clip(collapseWhitespace(instructionLine), maxLength: 80) }
        if !quoteLine.isEmpty { return clip(collapseWhitespace(quoteLine), maxLength: 80) }
        let src = extractSource(from: body)
        if !src.isEmpty { return clip(src, maxLength: 80) }
        return clip(fallback, maxLength: 80)
    }

    static func formatTime(date: Date?, raw: String) -> String {
        guard let date else {
            return raw.isEmpty ? "—" : String(raw.prefix(19))
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = Calendar.current.isDateInToday(date) ? "HH:mm:ss" : "MM-dd HH:mm"
        return formatter.string(from: date)
    }

    private static func parseISO8601(_ value: String) -> Date? {
        guard !value.isEmpty else { return nil }
        let withFrac = ISO8601DateFormatter()
        withFrac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = withFrac.date(from: value) { return date }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        return plain.date(from: value)
    }

    private static func stringValue(_ value: Any?) -> String? {
        value as? String
    }

    private static func nonEmptyString(_ value: Any?) -> String? {
        guard let s = value as? String else { return nil }
        let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func intValue(_ value: Any?) -> Int? {
        if let i = value as? Int { return i }
        if let n = value as? NSNumber { return n.intValue }
        return nil
    }

    private static func collapseWhitespace(_ raw: String) -> String {
        raw.components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    private static func clip(_ text: String, maxLength: Int) -> String {
        if text.count <= maxLength { return text }
        return String(text.prefix(maxLength)) + "…"
    }
}
