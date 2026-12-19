import AppKit
import Foundation

/// Helper CLI 支持读写的设置键（triggerShortcut 为字符串快捷键，其余为布尔开关）。
enum HelperPrefKey: String, CaseIterable, Equatable {
    case defaultNewChat
    case autoAppShot
    case showInDock
    case launchAtLogin
    case visionWindowText
    case triggerShortcut
}

/// `--open-privacy` 支持的系统隐私设置页。
enum HelperPrivacyKind: String, Equatable {
    case accessibility
    case screen
}

enum HelperPrefNotificationValue: Equatable {
    case bool(Bool)
    case text(String)
}

/// `--trigger` 支持的远程触发动作。
enum HelperTriggerKind: String, Equatable {
    case compose
    case shot
    case recordShortcut
}

/// 运行中的 Helper 本体原子落盘的真实状态记录。
/// 权限字段只能由运行中的 Helper 进程自身调用 TCC API 写入，CLI 子进程绝不自测 TCC（避免继承宿主进程权限）。
struct HelperStatusRecord: Codable, Equatable {
    let pid: Int32
    let version: String
    let bundleIdentifier: String
    let accessibilityTrusted: Bool
    let screenCaptureGranted: Bool
    let updatedAt: String
    /// 3.5.0 起：当前生效唤起快捷键（规范存储值）及注册状态（active / conflict / error / inactive）。
    let triggerShortcut: String?
    let triggerShortcutStatus: String?
    let triggerShortcutMessage: String?
}

/// 原子读写 `~/Library/Application Support/a2orca/helper-status.json`（支持 `A2ORCA_HELPER_STATUS_PATH` 注入隔离测试路径）。
enum HelperStatusStore {
    /// 超过该秒数未刷新的状态文件视为过期，CLI 侧返回 `null` 而非陈旧权限值。
    static let maxFreshAgeSeconds: TimeInterval = 120.0

    static func statusURL(
        overridePath: String? = nil,
        env: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL {
        if let overridePath = nonEmpty(overridePath) {
            return URL(fileURLWithPath: (overridePath as NSString).expandingTildeInPath)
        }
        if let envPath = nonEmpty(env["A2ORCA_HELPER_STATUS_PATH"]) {
            return URL(fileURLWithPath: (envPath as NSString).expandingTildeInPath)
        }
        return BotCatalog.configPath(env: env)
            .deletingLastPathComponent()
            .appendingPathComponent("helper-status.json")
    }

    static func formatISO8601(_ date: Date = Date()) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }

    static func parseISO8601(_ raw: String) -> Date? {
        guard !raw.isEmpty else { return nil }
        let withFrac = ISO8601DateFormatter()
        withFrac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = withFrac.date(from: raw) { return date }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        return plain.date(from: raw)
    }

    static func isRecordFresh(
        _ record: HelperStatusRecord,
        now: Date = Date(),
        maxAge: TimeInterval = maxFreshAgeSeconds
    ) -> Bool {
        guard let updated = parseISO8601(record.updatedAt) else { return false }
        let age = now.timeIntervalSince(updated)
        return age <= maxAge && age >= -60.0
    }

    static func writeAtomic(_ record: HelperStatusRecord, to url: URL) throws {
        let fm = FileManager.default
        let dir = url.deletingLastPathComponent()
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        var data = try encoder.encode(record)
        data.append(0x0A)

        let tempURL = dir.appendingPathComponent(
            ".\(url.lastPathComponent).\(ProcessInfo.processInfo.processIdentifier).\(UUID().uuidString).tmp"
        )
        do {
            try data.write(to: tempURL, options: .atomic)
            if fm.fileExists(atPath: url.path) {
                _ = try fm.replaceItemAt(url, withItemAt: tempURL)
            } else {
                try fm.moveItem(at: tempURL, to: url)
            }
        } catch {
            try? fm.removeItem(at: tempURL)
            throw error
        }
    }

    static func read(from url: URL) -> HelperStatusRecord? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(HelperStatusRecord.self, from: data)
    }

    /// 退出清理：仅当文件内 `pid` 等于自身时删除，避免误删新启动实例的状态文件。
    static func removeIfOwned(pid: Int32, at url: URL) {
        guard let record = read(from: url), record.pid == pid else { return }
        try? FileManager.default.removeItem(at: url)
    }

    static func writeLiveSnapshot(
        pid: Int32 = ProcessInfo.processInfo.processIdentifier,
        version: String = AppInfo.version,
        bundleIdentifier: String = Bundle.main.bundleIdentifier ?? AppInfo.bundleIdentifier,
        accessibilityTrusted: Bool = Permissions.accessibilityTrusted,
        screenCaptureGranted: Bool = Permissions.screenCaptureGranted,
        triggerShortcut: String? = nil,
        triggerShortcutStatus: String? = nil,
        triggerShortcutMessage: String? = nil,
        now: Date = Date(),
        to url: URL = statusURL()
    ) throws {
        let record = HelperStatusRecord(
            pid: pid,
            version: version,
            bundleIdentifier: bundleIdentifier,
            accessibilityTrusted: accessibilityTrusted,
            screenCaptureGranted: screenCaptureGranted,
            updatedAt: formatISO8601(now),
            triggerShortcut: triggerShortcut,
            triggerShortcutStatus: triggerShortcutStatus,
            triggerShortcutMessage: triggerShortcutMessage
        )
        try writeAtomic(record, to: url)
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }
}

/// CLI 隔离与注入参数（供单测在独立 suite/目录运行，绝不触碰真实偏好与 LaunchAgents）。
struct HelperCLIOptions: Equatable {
    var defaultsSuite: String?
    var configPath: String?
    var launchAgentDir: String?
    var statusFilePath: String?
    var bundleIdOverride: String?
    var notifyNameOverride: String?
    /// --set-pref triggerShortcut 等待运行中 Helper 确认的超时秒数（默认 2.5s）。
    var shortcutConfirmTimeout: TimeInterval = 2.5

    var isIsolated: Bool {
        defaultsSuite != nil || launchAgentDir != nil
    }
}

/// 解析出的纯 CLI 子命令（在 `NSApplication` 启动前执行完直接退出，零窗口、零激活）。
enum HelperCLICommand: Equatable {
    case statusJSON
    case setPref(keyRaw: String?, valueRaw: String?)
    case openPrivacy(kindRaw: String?)
    case trigger(kindRaw: String?)
}

struct HelperSettingsPayload: Encodable, Equatable {
    let defaultNewChat: Bool
    let autoAppShot: Bool
    let showInDock: Bool
    let launchAtLogin: Bool
    let visionWindowText: Bool
    let targetBot: String?
    let triggerShortcut: String
    let triggerShortcutDisplay: String
    let triggerShortcutStatus: String
    let triggerShortcutMessage: String

    enum CodingKeys: String, CodingKey {
        case defaultNewChat
        case autoAppShot
        case showInDock
        case launchAtLogin
        case visionWindowText
        case targetBot
        case triggerShortcut
        case triggerShortcutDisplay
        case triggerShortcutStatus
        case triggerShortcutMessage
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(defaultNewChat, forKey: .defaultNewChat)
        try container.encode(autoAppShot, forKey: .autoAppShot)
        try container.encode(showInDock, forKey: .showInDock)
        try container.encode(launchAtLogin, forKey: .launchAtLogin)
        try container.encode(visionWindowText, forKey: .visionWindowText)
        try container.encode(targetBot, forKey: .targetBot)
        try container.encode(triggerShortcut, forKey: .triggerShortcut)
        try container.encode(triggerShortcutDisplay, forKey: .triggerShortcutDisplay)
        try container.encode(triggerShortcutStatus, forKey: .triggerShortcutStatus)
        try container.encode(triggerShortcutMessage, forKey: .triggerShortcutMessage)
    }
}

struct HelperStatusPayload: Encodable, Equatable {
    let version: String
    let bundleIdentifier: String
    let helperRunning: Bool
    let helperPids: [Int32]
    /// 仅来自运行中 Helper 本体落盘且 PID 匹配的状态文件；未运行/缺失/PID 不匹配/过期一律为 nil（JSON null）。
    let accessibilityTrusted: Bool?
    /// 仅来自运行中 Helper 本体落盘且 PID 匹配的状态文件；未运行/缺失/PID 不匹配/过期一律为 nil（JSON null）。
    let screenCaptureGranted: Bool?
    let settings: HelperSettingsPayload

    enum CodingKeys: String, CodingKey {
        case version
        case bundleIdentifier
        case helperRunning
        case helperPids
        case accessibilityTrusted
        case screenCaptureGranted
        case settings
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(version, forKey: .version)
        try container.encode(bundleIdentifier, forKey: .bundleIdentifier)
        try container.encode(helperRunning, forKey: .helperRunning)
        try container.encode(helperPids, forKey: .helperPids)
        try container.encode(accessibilityTrusted, forKey: .accessibilityTrusted)
        try container.encode(screenCaptureGranted, forKey: .screenCaptureGranted)
        try container.encode(settings, forKey: .settings)
    }
}

struct HelperCLIResult: Equatable {
    let exitCode: Int32
    let stdout: String
    let stderr: String
}

/// 依赖注入集合：默认连接本机真实 API，离屏单测可全量替身。
/// 注意：特意不包含 TCC 权限回调，从结构上杜绝 `--status-json` 子进程自调 TCC API。
struct HelperCLIDependencies {
    var versionProvider: () -> String
    var bundleIdentifierProvider: () -> String
    var runningPidsProvider: (_ bundleIdentifier: String) -> [Int32]
    var nowProvider: () -> Date
    var postDistributedNotification: (_ name: String, _ object: String?) -> Void
    var openPrivacyPane: (_ accessibility: Bool) -> Void
    /// 等待 Helper 确认时的休眠实现（测试可注入短休眠，生产为 usleep）。
    var sleepFor: (TimeInterval) -> Void = { interval in
        let clamped = max(0, min(interval, 1.0))
        usleep(UInt32(clamped * 1_000_000))
    }

    static func live() -> HelperCLIDependencies {
        HelperCLIDependencies(
            versionProvider: { AppInfo.version },
            bundleIdentifierProvider: { Bundle.main.bundleIdentifier ?? AppInfo.bundleIdentifier },
            runningPidsProvider: { bundleID in
                let selfPID = ProcessInfo.processInfo.processIdentifier
                return NSRunningApplication
                    .runningApplications(withBundleIdentifier: bundleID)
                    .map(\.processIdentifier)
                    .filter { $0 != selfPID }
                    .sorted()
            },
            nowProvider: { Date() },
            postDistributedNotification: { name, object in
                DistributedNotificationCenter.default().postNotificationName(
                    Notification.Name(name),
                    object: object,
                    userInfo: nil,
                    deliverImmediately: true
                )
            },
            openPrivacyPane: { accessibility in
                Permissions.openPane(accessibility: accessibility)
            }
        )
    }
}

/// 跨进程设置热更新监听：Helper 进程在主线程监听 `prefsChanged` 分布式通知，
/// 若通知携带 `object: "<key>=<true|false>"`，直接主线程写入本进程 UserDefaults，消除跨进程偏好缓存延迟，
/// 随后回调刷新 Dock 激活策略与状态文件，无需重启进程。
final class HelperPrefsSyncObserver {
    private let center: DistributedNotificationCenter
    private let notificationName: String
    private let defaultsProvider: () -> UserDefaults
    private var token: NSObjectProtocol?

    init(
        center: DistributedNotificationCenter = .default(),
        notificationName: String = A2OrcaNotification.prefsChanged,
        defaultsProvider: @escaping () -> UserDefaults = { Settings.storage },
        onPrefsChanged: @escaping (_ showInDock: Bool) -> Void
    ) {
        self.center = center
        self.notificationName = notificationName
        self.defaultsProvider = defaultsProvider
        self.token = center.addObserver(
            forName: Notification.Name(notificationName),
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let self else { return }
            let defaults = self.defaultsProvider()
            if let payload = HelperCLI.parsePrefNotification(note.object as? String) {
                switch payload.value {
                case .bool(let value):
                    switch payload.key {
                    case .defaultNewChat, .autoAppShot, .showInDock, .visionWindowText:
                        defaults.set(value, forKey: payload.key.rawValue)
                    case .launchAtLogin, .triggerShortcut:
                        break
                    }
                case .text(let value):
                    if payload.key == .triggerShortcut {
                        defaults.set(value, forKey: payload.key.rawValue)
                    }
                }
            }
            defaults.synchronize()
            let previous = Settings.storage
            Settings.storage = defaults
            let showInDock = Settings.showInDock
            if previous !== defaults {
                Settings.storage = previous
            }
            onPrefsChanged(showInDock)
        }
    }

    func stop() {
        if let token {
            center.removeObserver(token)
            self.token = nil
        }
    }

    deinit {
        stop()
    }
}

/// 纯 CLI 协议解析与执行入口：支持 `--status-json`、`--set-pref`、`--open-privacy`、`--trigger`。
enum HelperCLI {
    /// 解析命令行参数与环境变量；若不包含任何纯 CLI 子命令则返回 nil（继续走正常 GUI 启动流程）。
    static func parse(
        arguments: [String],
        env: [String: String] = ProcessInfo.processInfo.environment
    ) -> (command: HelperCLICommand, options: HelperCLIOptions)? {
        var options = HelperCLIOptions(
            defaultsSuite: nonEmpty(env["A2ORCA_DEFAULTS_SUITE"]),
            configPath: nonEmpty(env["A2ORCA_CONFIG_PATH"]),
            launchAgentDir: nonEmpty(env["A2ORCA_LAUNCH_AGENT_DIR"]),
            statusFilePath: nonEmpty(env["A2ORCA_HELPER_STATUS_PATH"]),
            bundleIdOverride: nonEmpty(env["A2ORCA_BUNDLE_ID"]),
            notifyNameOverride: nonEmpty(env["A2ORCA_NOTIFY_NAME"])
        )

        var command: HelperCLICommand?
        let args = arguments.dropFirst()
        var index = args.startIndex

        while index < args.endIndex {
            let arg = args[index]
            let nextIndex = args.index(after: index)
            switch arg {
            case "--defaults-suite":
                if nextIndex < args.endIndex {
                    options.defaultsSuite = nonEmpty(args[nextIndex])
                    index = args.index(after: nextIndex)
                    continue
                }
            case "--config-path":
                if nextIndex < args.endIndex {
                    options.configPath = nonEmpty(args[nextIndex])
                    index = args.index(after: nextIndex)
                    continue
                }
            case "--launch-agent-dir":
                if nextIndex < args.endIndex {
                    options.launchAgentDir = nonEmpty(args[nextIndex])
                    index = args.index(after: nextIndex)
                    continue
                }
            case "--status-file":
                if nextIndex < args.endIndex {
                    options.statusFilePath = nonEmpty(args[nextIndex])
                    index = args.index(after: nextIndex)
                    continue
                }
            case "--bundle-id":
                if nextIndex < args.endIndex {
                    options.bundleIdOverride = nonEmpty(args[nextIndex])
                    index = args.index(after: nextIndex)
                    continue
                }
            case "--notify-name":
                if nextIndex < args.endIndex {
                    options.notifyNameOverride = nonEmpty(args[nextIndex])
                    index = args.index(after: nextIndex)
                    continue
                }
            case "--status-json":
                command = .statusJSON
            case "--set-pref":
                let keyRaw: String? = nextIndex < args.endIndex && !args[nextIndex].hasPrefix("--")
                    ? args[nextIndex] : nil
                var advance = nextIndex
                var valueRaw: String?
                if keyRaw != nil {
                    advance = args.index(after: nextIndex)
                    if advance < args.endIndex && !args[advance].hasPrefix("--") {
                        valueRaw = args[advance]
                        advance = args.index(after: advance)
                    }
                }
                command = .setPref(keyRaw: keyRaw, valueRaw: valueRaw)
                index = advance
                continue
            case "--open-privacy":
                let kindRaw: String? = nextIndex < args.endIndex && !args[nextIndex].hasPrefix("--")
                    ? args[nextIndex] : nil
                command = .openPrivacy(kindRaw: kindRaw)
                index = kindRaw != nil ? args.index(after: nextIndex) : nextIndex
                continue
            case "--trigger":
                let kindRaw: String? = nextIndex < args.endIndex && !args[nextIndex].hasPrefix("--")
                    ? args[nextIndex] : nil
                command = .trigger(kindRaw: kindRaw)
                index = kindRaw != nil ? args.index(after: nextIndex) : nextIndex
                continue
            default:
                break
            }
            index = nextIndex
        }

        guard let command else { return nil }
        return (command, options)
    }

    static func parseStrictBool(_ raw: String?) -> Bool? {
        switch raw {
        case "true":
            return true
        case "false":
            return false
        default:
            return nil
        }
    }

    static func formatPrefNotificationObject(key: HelperPrefKey, value: Bool) -> String {
        "\(key.rawValue)=\(value ? "true" : "false")"
    }

    static func formatTextPrefNotificationObject(key: HelperPrefKey, value: String) -> String {
        "\(key.rawValue)=\(value)"
    }

    static func parsePrefNotificationObject(_ raw: String?) -> (key: HelperPrefKey, value: Bool)? {
        guard let parsed = parsePrefNotification(raw),
              case .bool(let value) = parsed.value else { return nil }
        return (parsed.key, value)
    }

    static func parsePrefNotification(
        _ raw: String?
    ) -> (key: HelperPrefKey, value: HelperPrefNotificationValue)? {
        guard let raw else { return nil }
        let parts = raw.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 2,
              let key = HelperPrefKey(rawValue: parts[0])
        else { return nil }
        if key == .triggerShortcut {
            let text = parts[1].trimmingCharacters(in: .whitespacesAndNewlines)
            guard let parsed = TriggerShortcut.parse(text) else { return nil }
            return (key, .text(parsed.storageValue))
        }
        guard let value = parseStrictBool(parts[1]) else { return nil }
        return (key, .bool(value))
    }

    enum ShortcutApplyWaitResult: Equatable {
        case confirmed(HelperStatusRecord)
        case rejected(HelperStatusRecord)
        case timedOut
    }

    /// 按「期望值 + 时间戳 + 注册状态」确认 Helper 是否真的应用了本次请求：
    /// - active 且 triggerShortcut 等于期望规范值、updatedAt 不早于请求发出时刻 → 成功；
    /// - conflict/error 且状态落在本次请求之后并指明期望快捷键（消息含期望显示名）→ 失败；
    /// - 其余（包括 15s 定时写入的旧 active 记录）一律继续等待，绝不误判成功。
    private static func waitForShortcutApply(
        statusURL: URL,
        runningPids: [Int32],
        expectedCanonical: String,
        expectedDisplay: String,
        requestedAt: Date,
        timeout: TimeInterval,
        sleepFor: (TimeInterval) -> Void
    ) -> ShortcutApplyWaitResult {
        let deadline = Date().addingTimeInterval(max(0, timeout))
        let freshnessFloor = requestedAt.addingTimeInterval(-0.05)
        while true {
            if let record = HelperStatusStore.read(from: statusURL),
               runningPids.contains(record.pid),
               let updated = HelperStatusStore.parseISO8601(record.updatedAt),
               updated >= freshnessFloor {
                let state = record.triggerShortcutStatus ?? ""
                let storedCanonical = record.triggerShortcut.flatMap { TriggerShortcut.parse($0)?.storageValue }
                if state == "active" && storedCanonical == expectedCanonical {
                    return .confirmed(record)
                }
                if state == "conflict" || state == "error" {
                    let message = record.triggerShortcutMessage ?? ""
                    if message.contains(expectedDisplay) || message.contains(expectedCanonical) {
                        return .rejected(record)
                    }
                }
            }
            if Date() >= deadline { return .timedOut }
            sleepFor(0.025)
        }
    }

    /// 执行纯 CLI 子命令（不会初始化 NSApplication，不会自调 TCC API，也不会弹任何窗口）。
    static func execute(
        command: HelperCLICommand,
        options: HelperCLIOptions = HelperCLIOptions(),
        env: [String: String] = ProcessInfo.processInfo.environment,
        dependencies: HelperCLIDependencies = .live()
    ) -> HelperCLIResult {
        let previousStorage = Settings.storage
        if let suite = options.defaultsSuite {
            guard let isolatedDefaults = UserDefaults(suiteName: suite) else {
                return HelperCLIResult(
                    exitCode: 2,
                    stdout: "",
                    stderr: "无法打开指定的 UserDefaults suite：\(suite)\n"
                )
            }
            Settings.storage = isolatedDefaults
        }
        defer { Settings.storage = previousStorage }

        let configURL: URL? = options.configPath.map {
            URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath)
        }
        let launchAgentManager: LaunchAgentManager = {
            if let dir = options.launchAgentDir {
                return LaunchAgentManager(
                    agentsDirectory: URL(fileURLWithPath: (dir as NSString).expandingTildeInPath)
                )
            }
            return LaunchAgentManager(
                agentsDirectory: BotCatalog.homeDirectory(env: env).appendingPathComponent("Library/LaunchAgents")
            )
        }()
        let bundleID = options.bundleIdOverride ?? dependencies.bundleIdentifierProvider()

        switch command {
        case .statusJSON:
            Settings.storage.synchronize()
            let pids = dependencies.runningPidsProvider(bundleID)
            let running = !pids.isEmpty
            let statusURL = HelperStatusStore.statusURL(overridePath: options.statusFilePath, env: env)
            let verifiedRecord: HelperStatusRecord? = {
                guard running,
                      let record = HelperStatusStore.read(from: statusURL),
                      pids.contains(record.pid),
                      record.bundleIdentifier == bundleID,
                      HelperStatusStore.isRecordFresh(record, now: dependencies.nowProvider())
                else { return nil }
                return record
            }()

            let configuredShortcut = TriggerShortcut.resolve(Settings.triggerShortcut)
            let shortcutPayload: (shortcut: TriggerShortcut, status: String, message: String) = {
                guard running, let record = verifiedRecord, let rawShortcut = record.triggerShortcut,
                      let shortcut = TriggerShortcut.parse(rawShortcut)
                else {
                    if !running {
                        return (configuredShortcut, "inactive", "后台 Helper 未运行，唤起快捷键尚未注册。")
                    }
                    if verifiedRecord != nil {
                        return (configuredShortcut, "inactive", "运行中的 Helper 尚未上报快捷键注册状态，请重启或刷新 Helper。")
                    }
                    return (configuredShortcut, "inactive", "等待 Helper 上报唤起快捷键注册状态。")
                }
                let stateRaw = record.triggerShortcutStatus ?? "inactive"
                let state = TriggerShortcutRegistrationState(rawValue: stateRaw)
                let message = record.triggerShortcutMessage
                    ?? (state == .active ? "\(shortcut.displayText) 已生效。" : "唤起快捷键状态未知。")
                return (shortcut, (state ?? .inactive).rawValue, message)
            }()

            let payload = HelperStatusPayload(
                version: dependencies.versionProvider(),
                bundleIdentifier: bundleID,
                helperRunning: running,
                helperPids: pids,
                accessibilityTrusted: verifiedRecord?.accessibilityTrusted,
                screenCaptureGranted: verifiedRecord?.screenCaptureGranted,
                settings: HelperSettingsPayload(
                    defaultNewChat: Settings.defaultNewChat,
                    autoAppShot: Settings.autoAppShot,
                    showInDock: Settings.showInDock,
                    launchAtLogin: launchAgentManager.isEnabled,
                    visionWindowText: Settings.useVisionWindowText,
                    targetBot: BotCatalog.configuredTargetBot(configURL: configURL, env: env),
                    triggerShortcut: shortcutPayload.shortcut.storageValue,
                    triggerShortcutDisplay: shortcutPayload.shortcut.displayText,
                    triggerShortcutStatus: shortcutPayload.status,
                    triggerShortcutMessage: shortcutPayload.message
                )
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            guard let data = try? encoder.encode(payload),
                  let jsonLine = String(data: data, encoding: .utf8)
            else {
                return HelperCLIResult(exitCode: 1, stdout: "", stderr: "编码状态 JSON 失败\n")
            }
            return HelperCLIResult(exitCode: 0, stdout: jsonLine + "\n", stderr: "")

        case .setPref(let keyRaw, let valueRaw):
            guard let keyRaw, let key = HelperPrefKey(rawValue: keyRaw) else {
                let allowed = HelperPrefKey.allCases.map(\.rawValue).joined(separator: ", ")
                return HelperCLIResult(
                    exitCode: 2,
                    stdout: "",
                    stderr: "非法设置项：\(keyRaw ?? "(空)")；仅支持：\(allowed)\n"
                )
            }

            if key == .triggerShortcut {
                if let message = TriggerShortcut.validationError(for: valueRaw) {
                    return HelperCLIResult(
                        exitCode: 2,
                        stdout: "",
                        stderr: message + "\n"
                    )
                }
                guard let rawShortcut = valueRaw,
                      let parsedShortcut = TriggerShortcut.parse(rawShortcut)
                else {
                    return HelperCLIResult(
                        exitCode: 2,
                        stdout: "",
                        stderr: "非法唤起快捷键：\(valueRaw ?? "(空)")；支持 double-option / double-command / double-control / double-shift，或组合键如 ⌥⌘J、F6\n"
                    )
                }
                let canonical = parsedShortcut.storageValue
                let expectedDisplay = parsedShortcut.displayText
                let statusURL = HelperStatusStore.statusURL(overridePath: options.statusFilePath, env: env)
                let previousRaw = Settings.storage.string(forKey: "triggerShortcut")
                let rollbackShortcut = TriggerShortcut.resolve(previousRaw)
                let rollbackCanonical = rollbackShortcut.storageValue
                let notificationName = options.notifyNameOverride ?? A2OrcaNotification.prefsChanged
                Settings.triggerShortcut = canonical
                Settings.storage.synchronize()

                let payloadObject = formatTextPrefNotificationObject(key: key, value: canonical)
                let requestedAt = Date()
                var shouldWaitForHelper = false
                if let customName = options.notifyNameOverride {
                    dependencies.postDistributedNotification(customName, payloadObject)
                } else if !options.isIsolated {
                    dependencies.postDistributedNotification(notificationName, payloadObject)
                    shouldWaitForHelper = true
                }

                func rollbackSettings() {
                    if let previousRaw {
                        Settings.storage.set(previousRaw, forKey: "triggerShortcut")
                    } else {
                        Settings.storage.removeObject(forKey: "triggerShortcut")
                    }
                    Settings.storage.synchronize()
                }

                if shouldWaitForHelper {
                    let runningPids = dependencies.runningPidsProvider(bundleID)
                    if !runningPids.isEmpty {
                        let waitResult = waitForShortcutApply(
                            statusURL: statusURL,
                            runningPids: runningPids,
                            expectedCanonical: canonical,
                            expectedDisplay: expectedDisplay,
                            requestedAt: requestedAt,
                            timeout: options.shortcutConfirmTimeout,
                            sleepFor: dependencies.sleepFor
                        )
                        switch waitResult {
                        case .confirmed(let record):
                            let stored = record.triggerShortcut.flatMap { TriggerShortcut.parse($0) } ?? parsedShortcut
                            Settings.triggerShortcut = stored.storageValue
                            Settings.storage.synchronize()
                            return HelperCLIResult(
                                exitCode: 0,
                                stdout: "{\"ok\":true,\"key\":\"triggerShortcut\",\"value\":\"\(stored.storageValue)\"}\n",
                                stderr: ""
                            )
                        case .rejected(let record):
                            // Helper 已回退并保留上一个可用快捷键；CLI 侧同样回滚 Settings，确保原设置不丢。
                            rollbackSettings()
                            let message = record.triggerShortcutMessage ?? "唤起快捷键切换失败。"
                            return HelperCLIResult(exitCode: 1, stdout: "", stderr: "\(message)\n")
                        case .timedOut:
                            rollbackSettings()
                            // 超时后补发回滚通知：若 Helper 稍后才处理到原请求，会按回滚值恢复，避免两边不一致。
                            dependencies.postDistributedNotification(
                                notificationName,
                                formatTextPrefNotificationObject(key: key, value: rollbackCanonical)
                            )
                            return HelperCLIResult(
                                exitCode: 1,
                                stdout: "",
                                stderr: "唤起快捷键切换未确认生效：运行中的 A2Orca Helper 没有在限定时间内上报「\(canonical)」为 active 状态，已回滚为 \(rollbackShortcut.displayText)。请稍后重试。\n"
                            )
                        }
                    }
                }

                return HelperCLIResult(
                    exitCode: 0,
                    stdout: "{\"ok\":true,\"key\":\"triggerShortcut\",\"value\":\"\(canonical)\"}\n",
                    stderr: ""
                )
            }

            guard let valueRaw, let boolValue = parseStrictBool(valueRaw) else {
                return HelperCLIResult(
                    exitCode: 2,
                    stdout: "",
                    stderr: "非法布尔值：\(valueRaw ?? "(空)")；仅支持 true 或 false\n"
                )
            }

            switch key {
            case .defaultNewChat:
                Settings.defaultNewChat = boolValue
                Settings.storage.synchronize()
            case .autoAppShot:
                Settings.autoAppShot = boolValue
                Settings.storage.synchronize()
            case .showInDock:
                Settings.showInDock = boolValue
                Settings.storage.synchronize()
            case .launchAtLogin:
                do {
                    try launchAgentManager.setEnabled(boolValue)
                } catch {
                    return HelperCLIResult(
                        exitCode: 1,
                        stdout: "",
                        stderr: "更新开机自启失败：\(error.localizedDescription)\n"
                    )
                }
            case .visionWindowText:
                Settings.useVisionWindowText = boolValue
                Settings.storage.synchronize()
            case .triggerShortcut:
                break
            }

            // 测试隔离模式下默认不向生产通知名广播，避免惊动真机运行中的 /Applications/A2Orca.app；
            // 如显式传入 --notify-name，则发往指定测试通知名；通知 object 携带 key=value 消除跨进程 UserDefaults 缓存延迟。
            let payloadObject = formatPrefNotificationObject(key: key, value: boolValue)
            if let customName = options.notifyNameOverride {
                dependencies.postDistributedNotification(customName, payloadObject)
            } else if !options.isIsolated {
                dependencies.postDistributedNotification(A2OrcaNotification.prefsChanged, payloadObject)
            }

            return HelperCLIResult(
                exitCode: 0,
                stdout: "{\"ok\":true,\"key\":\"\(key.rawValue)\",\"value\":\(boolValue ? "true" : "false")}\n",
                stderr: ""
            )

        case .openPrivacy(let kindRaw):
            guard let kindRaw, let kind = HelperPrivacyKind(rawValue: kindRaw) else {
                return HelperCLIResult(
                    exitCode: 2,
                    stdout: "",
                    stderr: "非法隐私页参数：\(kindRaw ?? "(空)")；仅支持 accessibility 或 screen\n"
                )
            }
            dependencies.openPrivacyPane(kind == .accessibility)
            return HelperCLIResult(exitCode: 0, stdout: "", stderr: "")

        case .trigger(let kindRaw):
            guard let kindRaw, let kind = HelperTriggerKind(rawValue: kindRaw) else {
                return HelperCLIResult(
                    exitCode: 2,
                    stdout: "",
                    stderr: "非法触发动作：\(kindRaw ?? "(空)")；仅支持 compose、shot 或 recordShortcut\n"
                )
            }
            let pids = dependencies.runningPidsProvider(bundleID)
            guard !pids.isEmpty else {
                return HelperCLIResult(
                    exitCode: 1,
                    stdout: "",
                    stderr: "A2Orca 后台 Helper 未运行，请先启动 A2Orca 后再触发。\n"
                )
            }
            let defaultNotificationName: String
            switch kind {
            case .compose: defaultNotificationName = A2OrcaNotification.triggerCompose
            case .shot: defaultNotificationName = A2OrcaNotification.triggerShot
            case .recordShortcut: defaultNotificationName = A2OrcaNotification.recordShortcut
            }
            let notificationName = options.notifyNameOverride ?? defaultNotificationName
            dependencies.postDistributedNotification(notificationName, nil)
            return HelperCLIResult(exitCode: 0, stdout: "", stderr: "")
        }
    }

    /// 供 `main.swift` 在 `NSApplication` 启动前直接调用：命中纯 CLI 子命令时输出结果并立即 `exit`。
    static func handleAndExitIfMatched(
        arguments: [String] = CommandLine.arguments,
        env: [String: String] = ProcessInfo.processInfo.environment
    ) {
        guard let parsed = parse(arguments: arguments, env: env) else { return }
        let result = execute(command: parsed.command, options: parsed.options, env: env)
        if !result.stdout.isEmpty {
            FileHandle.standardOutput.write(Data(result.stdout.utf8))
        }
        if !result.stderr.isEmpty {
            FileHandle.standardError.write(Data(result.stderr.utf8))
        }
        exit(result.exitCode)
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }
}
