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

    /// App 的 config.json 路径。只读，用来取默认 bot；写入交给发送桥。
    static func configPath(env: [String: String] = environment()) -> URL {
        if let home = env["A2ORCA_HOME"], !home.isEmpty {
            return URL(fileURLWithPath: (home as NSString).expandingTildeInPath)
                .appendingPathComponent("config.json")
        }
        return homeDirectory(env: env)
            .appendingPathComponent("Library/Application Support/a2orca/config.json")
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

    /// 桥的 config.json 里当前的目标 bot，没有就 nil。
    static func configuredTargetBot(env: [String: String] = environment()) -> String? {
        let path = configPath(env: env)
        guard let data = try? Data(contentsOf: path),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let bot = (object["targetBot"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !bot.isEmpty
        else { return nil }
        return bot
    }
}
