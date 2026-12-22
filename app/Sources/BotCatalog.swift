import Foundation

struct BotInfo: Equatable {
    let name: String
    let directory: URL
}

/// bot 名字只读 `~/.orca/bots/*/bot.json` 的 `name` 字段（3ms）。
/// 不用 `orca bot list`——那条命令要 42 秒。
enum BotCatalog {
    static func environment() -> [String: String] { ProcessInfo.processInfo.environment }

    static func botsDirectory(env: [String: String] = environment()) -> URL {
        if let override = env["A2ORCA_BOTS_DIR"], !override.isEmpty {
            return URL(fileURLWithPath: (override as NSString).expandingTildeInPath)
        }
        return homeDirectory(env: env).appendingPathComponent(".orca/bots")
    }

    /// App 的 config.json 路径（`A2ORCA_HOME` 覆盖，默认 `~/Library/Application Support/a2orca/config.json`）。
    static func configPath(env: [String: String] = environment()) -> URL {
        if let home = env["A2ORCA_HOME"], !home.isEmpty {
            return URL(fileURLWithPath: (home as NSString).expandingTildeInPath)
                .appendingPathComponent("config.json")
        }
        return homeDirectory(env: env)
            .appendingPathComponent("Library/Application Support/a2orca/config.json")
    }

    /// 发送桥台账目录（`A2ORCA_HOME/outbox` 或 `~/Library/Application Support/a2orca/outbox`）。
    static func outboxDirectory(env: [String: String] = environment()) -> URL {
        configPath(env: env).deletingLastPathComponent().appendingPathComponent("outbox")
    }

    static func homeDirectory(env: [String: String] = environment()) -> URL {
        if let home = env["HOME"], !home.isEmpty {
            return URL(fileURLWithPath: (home as NSString).expandingTildeInPath)
        }
        return URL(fileURLWithPath: NSHomeDirectory())
    }

    /// 匹配 ECMAScript String.prototype.trim 的空白集合（不含 U+200B / U+0085 / U+180E）。
    private static func isEcmaTrimScalar(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x0009, 0x000A, 0x000B, 0x000C, 0x000D, 0x0020,
             0x00A0, 0x1680, 0x2000...0x200A,
             0x2028, 0x2029, 0x202F, 0x205F, 0x3000, 0xFEFF:
            return true
        default:
            return false
        }
    }

    /// 与 bridge/Orca 插件的显式 trim 规则一致；不使用 CharacterSet.whitespacesAndNewlines。
    static func trimBotName(_ value: String?) -> String {
        guard let value else { return "" }
        let scalars = Array(value.unicodeScalars)
        var start = 0
        var end = scalars.count
        while start < end && isEcmaTrimScalar(scalars[start]) { start += 1 }
        while end > start && isEcmaTrimScalar(scalars[end - 1]) { end -= 1 }
        if start == 0 && end == scalars.count { return value }
        var view = String.UnicodeScalarView()
        view.append(contentsOf: scalars[start..<end])
        return String(view)
    }

    /// 同名判定按 unicodeScalars 精确比较（不做 NFC/NFD 规范等价合并）。
    static func botNameScalarKey(_ name: String) -> [UInt32] {
        name.unicodeScalars.map { $0.value }
    }

    /// App 内所有 Bot 名相等判断都走这里，避免 Swift String 的规范等价把 NFC/NFD 混为一谈。
    static func botNamesEqual(_ a: String, _ b: String) -> Bool {
        botNameScalarKey(a) == botNameScalarKey(b)
    }

    /// 按 unicodeScalars 精确查找 Bot 在列表中的下标（不做规范等价匹配）。
    static func indexOfBot(named name: String, in bots: [BotInfo]) -> Int? {
        let key = botNameScalarKey(name)
        return bots.firstIndex { botNameScalarKey($0.name) == key }
    }

    /// 按 Unicode 码点顺序比较，与 bridge/Orca 插件（JS Array.from + codePointAt）等价，不依赖 locale。
    static func compareCodePoints(_ a: String, _ b: String) -> Bool {
        let left = Array(a.unicodeScalars)
        let right = Array(b.unicodeScalars)
        let limit = min(left.count, right.count)
        for i in 0..<limit {
            if left[i].value != right[i].value {
                return left[i].value < right[i].value
            }
        }
        return left.count < right.count
    }

    /// 统一枚举口径（与 bridge/lib/bot-profiles.js、Orca 插件一致）：
    /// 跳过隐藏目录、`group-bot-*`、paused=true / meta.paused=true、无 name，同名只留一份
    /// （先按目录名码点排序，取同名第一个），最后按 Bot 名称 Unicode 码点排序。
    static func load(env: [String: String] = environment()) -> [BotInfo] {
        let fileManager = FileManager.default
        let root = botsDirectory(env: env)
        guard let entries = try? fileManager.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: []
        ) else { return [] }

        var seen = Set<[UInt32]>()
        var bots: [BotInfo] = []
        let orderedEntries = entries.sorted { compareCodePoints($0.lastPathComponent, $1.lastPathComponent) }
        for entry in orderedEntries {
            let isDirectory = (try? entry.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory ?? false
            guard isDirectory else { continue }
            let dirName = entry.lastPathComponent
            guard !dirName.hasPrefix("."), !dirName.hasPrefix("group-bot-") else { continue }
            let manifest = entry.appendingPathComponent("bot.json")
            guard let data = try? Data(contentsOf: manifest),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else { continue }
            if (object["paused"] as? Bool) == true { continue }
            if let meta = object["meta"] as? [String: Any], (meta["paused"] as? Bool) == true { continue }
            let name = trimBotName(object["name"] as? String)
            let key = botNameScalarKey(name)
            guard !name.isEmpty, !seen.contains(key) else { continue }
            seen.insert(key)
            bots.append(BotInfo(name: name, directory: entry))
        }
        return bots.sorted { compareCodePoints($0.name, $1.name) }
    }

    /// 桥的 config.json 里当前的目标 bot，没有就 nil。支持注入自定义路径供单测使用。
    static func configuredTargetBot(configURL: URL? = nil, env: [String: String] = environment()) -> String? {
        let path = configURL ?? configPath(env: env)
        guard let data = try? Data(contentsOf: path),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rawBot = object["targetBot"] as? String
        else { return nil }
        let bot = trimBotName(rawBot)
        guard !bot.isEmpty else { return nil }
        return bot
    }

    /// 兼容老用户（含 Jerome 现有环境）的 Bot 名：仅当列表里确实存在这个 Bot 时才作为默认回退。
    static let legacyMainBotName = "主"
    /// 无「主」时的兜底 Bot 名：仅当列表里确实存在这个 Bot 时才使用，避免落到码点第一个 A2ORCA。
    static let compatOverseerBotName = "总管"

    /// 默认/兜底 Bot 的共享解析规则（与 bridge/lib/default-bot.js、扩展与 Orca 插件一致）：
    /// 1) 配置的 targetBot 非空且存在于当前 Bot 列表 → 用它；
    /// 2) 否则存在名为「主」的 Bot → 用它（兼容老用户）；
    /// 3) 否则存在名为「总管」的 Bot → 用它（总管兜底，避免落到码点第一个 A2ORCA）；
    /// 4) 否则取当前 Bot 列表第一个（按现有排序）；
    /// 5) 列表为空 → 返回空字符串，绝不凭空发明「主」。
    static func resolveDefaultBot(bots: [BotInfo], configured: String? = nil) -> String {
        let trimmed = trimBotName(configured)
        if !trimmed.isEmpty, let idx = indexOfBot(named: trimmed, in: bots) {
            return bots[idx].name
        }
        if let legacy = bots.first(where: { botNamesEqual($0.name, legacyMainBotName) }) {
            return legacy.name
        }
        if let overseer = bots.first(where: { botNamesEqual($0.name, compatOverseerBotName) }) {
            return overseer.name
        }
        return bots.first?.name ?? ""
    }

    /// 按当前环境的 Bot 列表与 config.json 解析默认 Bot。
    static func resolvedDefaultBot(
        configURL: URL? = nil,
        env: [String: String] = environment()
    ) -> String {
        resolveDefaultBot(
            bots: load(env: env),
            configured: configuredTargetBot(configURL: configURL, env: env)
        )
    }

    /// 与 `bridge/lib/config.js` 完全一致的目录锁路径（`config.json.lock`）。
    static func configLockPath(for configURL: URL) -> URL {
        URL(fileURLWithPath: configURL.path + ".lock")
    }

    /// 原子目录锁（与 `bridge/lib/config.js` 的 `acquireDirLock` 协议一致），防止与 bridge 并发写丢 `entryChats`。
    private static func withConfigLock<T>(
        for configURL: URL,
        waitTimeout: TimeInterval = 5.0,
        staleThreshold: TimeInterval = 120.0,
        body: () throws -> T
    ) throws -> T {
        let lockURL = configLockPath(for: configURL)
        let fm = FileManager.default
        try fm.createDirectory(at: lockURL.deletingLastPathComponent(), withIntermediateDirectories: true)

        let deadline = Date().addingTimeInterval(waitTimeout)
        var acquired = false
        while !acquired {
            if mkdir(lockURL.path, 0o700) == 0 {
                acquired = true
                break
            }
            let err = errno
            if err != EEXIST {
                throw NSError(
                    domain: NSPOSIXErrorDomain,
                    code: Int(err),
                    userInfo: [NSLocalizedDescriptionKey: "创建配置锁失败：\(String(cString: strerror(err)))"]
                )
            }
            if let attrs = try? fm.attributesOfItem(atPath: lockURL.path),
               let mtime = attrs[.modificationDate] as? Date,
               Date().timeIntervalSince(mtime) > staleThreshold {
                try? fm.removeItem(at: lockURL)
                continue
            }
            if Date() >= deadline {
                throw NSError(
                    domain: "com.onorca.entry.config",
                    code: 2,
                    userInfo: [NSLocalizedDescriptionKey: "等待配置锁超时（\(lockURL.lastPathComponent)）"]
                )
            }
            usleep(15_000)
        }
        defer { try? fm.removeItem(at: lockURL) }
        return try body()
    }

    /// 原子写回 config.json 的 `targetBot` 字段，持与 bridge 相同的 `config.json.lock` 目录锁，
    /// 完整保留 `entryChats`、`defaultInstruction` 等已有字段。
    /// 若 `config.json` 已存在但读取/解析失败或顶层非字典，绝不覆盖，直接抛错保留原文件。
    static func saveConfiguredTargetBot(
        _ bot: String,
        configURL: URL? = nil,
        env: [String: String] = environment()
    ) throws {
        let trimmed = trimBotName(bot)
        guard !trimmed.isEmpty else {
            throw NSError(
                domain: "com.onorca.entry.config",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "目标 bot 不能为空"]
            )
        }
        let targetURL = configURL ?? configPath(env: env)
        let directory = targetURL.deletingLastPathComponent()
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)

        try withConfigLock(for: targetURL) {
            var payload: [String: Any]
            if fm.fileExists(atPath: targetURL.path) {
                let existingData: Data
                do {
                    existingData = try Data(contentsOf: targetURL)
                } catch {
                    throw NSError(
                        domain: "com.onorca.entry.config",
                        code: 3,
                        userInfo: [NSLocalizedDescriptionKey: "读取已有 config.json 失败，已保留原文件：\(error.localizedDescription)"]
                    )
                }
                let rawObj: Any
                do {
                    rawObj = try JSONSerialization.jsonObject(with: existingData)
                } catch {
                    throw NSError(
                        domain: "com.onorca.entry.config",
                        code: 4,
                        userInfo: [NSLocalizedDescriptionKey: "config.json 内容损坏（不是合法 JSON），已保留原文件未覆盖"]
                    )
                }
                guard let dict = rawObj as? [String: Any] else {
                    throw NSError(
                        domain: "com.onorca.entry.config",
                        code: 5,
                        userInfo: [NSLocalizedDescriptionKey: "config.json 顶层不是 JSON 对象，已保留原文件未覆盖"]
                    )
                }
                payload = dict
            } else {
                payload = [
                    "entryChats": [String: String](),
                    "defaultInstruction": "请按上下文处理，必要时先问我。",
                ]
            }
            payload["targetBot"] = trimmed

            var serialized = try JSONSerialization.data(
                withJSONObject: payload,
                options: [.prettyPrinted, .sortedKeys]
            )
            serialized.append(0x0A)

            let tempURL = directory.appendingPathComponent(
                ".\(targetURL.lastPathComponent).\(ProcessInfo.processInfo.processIdentifier).\(UUID().uuidString).tmp"
            )
            do {
                try serialized.write(to: tempURL, options: .atomic)
                if fm.fileExists(atPath: targetURL.path) {
                    _ = try fm.replaceItemAt(targetURL, withItemAt: tempURL)
                } else {
                    try fm.moveItem(at: tempURL, to: targetURL)
                }
            } catch {
                try? fm.removeItem(at: tempURL)
                throw error
            }
        }
    }
}
