import AppKit
import Foundation

/// Helper CLI 支持读写的布尔设置键。
enum HelperPrefKey: String, CaseIterable, Equatable {
    case defaultNewChat
    case autoAppShot
    case showInDock
    case launchAtLogin
}

/// `--open-privacy` 支持的系统隐私设置页。
enum HelperPrivacyKind: String, Equatable {
    case accessibility
    case screen
}

/// `--trigger` 支持的远程触发动作。
enum HelperTriggerKind: String, Equatable {
    case compose
    case shot
}

/// CLI 隔离与注入参数（供单测在独立 suite/目录运行，绝不触碰真实偏好与 LaunchAgents）。
struct HelperCLIOptions: Equatable {
    var defaultsSuite: String?
    var configPath: String?
    var launchAgentDir: String?
    var bundleIdOverride: String?
    var notifyNameOverride: String?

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
    let targetBot: String?

    enum CodingKeys: String, CodingKey {
        case defaultNewChat
        case autoAppShot
        case showInDock
        case launchAtLogin
        case targetBot
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(defaultNewChat, forKey: .defaultNewChat)
        try container.encode(autoAppShot, forKey: .autoAppShot)
        try container.encode(showInDock, forKey: .showInDock)
        try container.encode(launchAtLogin, forKey: .launchAtLogin)
        try container.encode(targetBot, forKey: .targetBot)
    }
}

struct HelperStatusPayload: Encodable, Equatable {
    let version: String
    let bundleIdentifier: String
    let helperRunning: Bool
    let helperPids: [Int32]
    let accessibilityTrusted: Bool
    let screenCaptureGranted: Bool
    let settings: HelperSettingsPayload
}

struct HelperCLIResult: Equatable {
    let exitCode: Int32
    let stdout: String
    let stderr: String
}

/// 依赖注入集合：默认连接本机真实 API，离屏单测可全量替身。
struct HelperCLIDependencies {
    var versionProvider: () -> String
    var bundleIdentifierProvider: () -> String
    var runningPidsProvider: (_ bundleIdentifier: String) -> [Int32]
    var accessibilityProvider: () -> Bool
    var screenCaptureProvider: () -> Bool
    var postDistributedNotification: (_ name: String) -> Void
    var openPrivacyPane: (_ accessibility: Bool) -> Void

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
            accessibilityProvider: { Permissions.accessibilityTrusted },
            screenCaptureProvider: { Permissions.screenCaptureGranted },
            postDistributedNotification: { name in
                DistributedNotificationCenter.default().postNotificationName(
                    Notification.Name(name),
                    object: nil,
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
/// 收到后同步 UserDefaults 并回调更新内存设置与 Dock 激活策略，无需重启进程。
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
        ) { [weak self] _ in
            guard let self else { return }
            let defaults = self.defaultsProvider()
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

    /// 执行纯 CLI 子命令（不会初始化 NSApplication，也不会弹任何窗口）。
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
            let payload = HelperStatusPayload(
                version: dependencies.versionProvider(),
                bundleIdentifier: bundleID,
                helperRunning: !pids.isEmpty,
                helperPids: pids,
                accessibilityTrusted: dependencies.accessibilityProvider(),
                screenCaptureGranted: dependencies.screenCaptureProvider(),
                settings: HelperSettingsPayload(
                    defaultNewChat: Settings.defaultNewChat,
                    autoAppShot: Settings.autoAppShot,
                    showInDock: Settings.showInDock,
                    launchAtLogin: launchAgentManager.isEnabled,
                    targetBot: BotCatalog.configuredTargetBot(configURL: configURL, env: env)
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
            guard let boolValue = parseStrictBool(valueRaw) else {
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
            }

            // 测试隔离模式下默认不向生产通知名广播，避免惊动真机运行中的 /Applications/A2Orca.app；
            // 如显式传入 --notify-name，则发往指定测试通知名。
            if let customName = options.notifyNameOverride {
                dependencies.postDistributedNotification(customName)
            } else if !options.isIsolated {
                dependencies.postDistributedNotification(A2OrcaNotification.prefsChanged)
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
                    stderr: "非法触发动作：\(kindRaw ?? "(空)")；仅支持 compose 或 shot\n"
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
            let notificationName = options.notifyNameOverride ?? (
                kind == .compose ? A2OrcaNotification.triggerCompose : A2OrcaNotification.triggerShot
            )
            dependencies.postDistributedNotification(notificationName)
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
