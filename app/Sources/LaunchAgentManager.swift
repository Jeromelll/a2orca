import Foundation

/// 管理用户级开机自动启动配置文件（`~/Library/LaunchAgents/com.onorca.entry.plist`）。
/// 仅通过标准属性列表读写增删文件，支持目录依赖注入供离屏单测在临时目录验证，绝不污染真实用户目录。
struct LaunchAgentManager {
    static let label = AppInfo.bundleIdentifier
    static let defaultExecutablePath = "/Applications/A2Orca.app/Contents/MacOS/A2Orca"

    let agentsDirectory: URL
    let executablePath: String

    init(
        agentsDirectory: URL = BotCatalog.homeDirectory().appendingPathComponent("Library/LaunchAgents"),
        executablePath: String = LaunchAgentManager.defaultExecutablePath
    ) {
        self.agentsDirectory = agentsDirectory
        self.executablePath = executablePath
    }

    var plistURL: URL {
        agentsDirectory.appendingPathComponent("\(Self.label).plist")
    }

    var isEnabled: Bool {
        guard let data = try? Data(contentsOf: plistURL),
              let dict = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let runAtLoad = dict["RunAtLoad"] as? Bool,
              runAtLoad
        else { return false }
        return true
    }

    func setEnabled(_ enabled: Bool) throws {
        if enabled {
            try install()
        } else {
            try uninstall()
        }
    }

    func install() throws {
        let fm = FileManager.default
        try fm.createDirectory(at: agentsDirectory, withIntermediateDirectories: true)
        let payload: [String: Any] = [
            "Label": Self.label,
            "ProgramArguments": [executablePath, "--background"],
            "RunAtLoad": true,
            "KeepAlive": false,
        ]
        let data = try PropertyListSerialization.data(fromPropertyList: payload, format: .xml, options: 0)
        let tempURL = agentsDirectory.appendingPathComponent(
            ".\(Self.label).\(ProcessInfo.processInfo.processIdentifier).\(UUID().uuidString).tmp"
        )
        do {
            try data.write(to: tempURL, options: .atomic)
            if fm.fileExists(atPath: plistURL.path) {
                _ = try fm.replaceItemAt(plistURL, withItemAt: tempURL)
            } else {
                try fm.moveItem(at: tempURL, to: plistURL)
            }
        } catch {
            try? fm.removeItem(at: tempURL)
            throw error
        }
    }

    func uninstall() throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: plistURL.path) {
            try fm.removeItem(at: plistURL)
        }
    }
}
