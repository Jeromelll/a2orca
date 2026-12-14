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

    /// 按名字排序、跳过没有名字的目录（`group-bot-*` 这类）、同名只留一份。
    static func load(env: [String: String] = environment()) -> [BotInfo] {
        let fileManager = FileManager.default
        let root = botsDirectory(env: env)
        guard let entries = try? fileManager.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }

        var seen = Set<String>()
        var bots: [BotInfo] = []
        for entry in entries {
            let isDirectory = (try? entry.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory ?? false
            guard isDirectory else { continue }
            let manifest = entry.appendingPathComponent("bot.json")
            guard let data = try? Data(contentsOf: manifest),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let name = (object["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !name.isEmpty,
                  !seen.contains(name)
            else { continue }
            seen.insert(name)
            bots.append(BotInfo(name: name, directory: entry))
        }
        return bots.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// 桥的 config.json 里当前的目标 bot，没有就 nil。支持注入自定义路径供单测使用。
    static func configuredTargetBot(configURL: URL? = nil, env: [String: String] = environment()) -> String? {
        let path = configURL ?? configPath(env: env)
        guard let data = try? Data(contentsOf: path),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let bot = (object["targetBot"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !bot.isEmpty
        else { return nil }
        return bot
    }

    /// 原子写回 config.json 的 `targetBot` 字段，完整保留 `entryChats`、`defaultInstruction` 等已有字段。
    /// 先写同目录临时文件再 `replaceItemAt`（不存在时 `moveItem`），绝不写半截 JSON。
    static func saveConfiguredTargetBot(
        _ bot: String,
        configURL: URL? = nil,
        env: [String: String] = environment()
    ) throws {
        let trimmed = bot.trimmingCharacters(in: .whitespacesAndNewlines)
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

        var payload: [String: Any]
        if let existingData = try? Data(contentsOf: targetURL),
           let existingObj = try? JSONSerialization.jsonObject(with: existingData) as? [String: Any] {
            payload = existingObj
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
