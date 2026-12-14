import Foundation

/// 一次发送的输入。argv 拼装是纯函数，`--self-check` 直接断言它。
struct SendRequest: Equatable {
    var bot: String
    var text: String
    var files: [String]
    var instruction: String
    var sourceApp: String
    /// 默认 true（Enter / 主发送按钮新建独立会话，发完立刻顶到目标 Bot 会话列表顶部）；
    /// false 表示复用目标 Bot 的固定入口会话（⌘Enter）。
    var newChat: Bool = true
    /// 明确的外部发件人句柄，避免在 Orca 内被误归属成拉起 App 的 worker。
    var from: String = Bridge.defaultFrom
}

struct SendOutcome {
    let code: Int32
    let stderr: String
    let stdout: String
    let timedOut: Bool

    /// 面板状态行用的可读文本。
    var message: String {
        if timedOut { return "发送桥 45 秒没有返回，已中断；内容还在，可再按 Enter 重试。" }
        let detail = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        if code == 0 { return "已送出。" }
        if code == 2 {
            // exit 2 = 桥已经写进 outbox。再按 Enter 会多出一条重复条目，
            // 所以这里明确指向 `a2orca retry`，而且调用方会禁掉发送按钮。
            let hint = "已入队 outbox（不会自动重发）。要重发运行 a2orca retry；别再按 Enter，会多一条重复。"
            return detail.isEmpty ? hint : "\(detail)\n\(hint)"
        }
        if code == -1 { return detail }
        let why = detail.isEmpty ? "（没有输出）" : "：\(detail)"
        return "发送桥退出码 \(code)\(why)"
    }
}

enum Bridge {
    static func environment() -> [String: String] { ProcessInfo.processInfo.environment }

    /// 发送桥默认发件人句柄（与 CLI 的 `a2orca`、Chrome 扩展的 `ext:orca-select` 区分）。
    static let defaultFrom = "app:a2orca"

    /// 从子进程环境里剔除的 Orca 会话/调度身份变量：
    /// 若 App 由 Orca 终端或 worker 拉起，进程会继承这些变量，导致发送消息被 Orca 记成
    /// `From: STRUCTWORKER_...` 或因冒充调用方而被拒。这里显式清理，同时保留 ORCA_CLI_COMMAND / ORCA_BIN 等配置变量。
    static let strippedOrcaEnvKeys: Set<String> = [
        "ORCA_TERMINAL_HANDLE",
        "ORCA_RUN_ID",
        "ORCA_DISPATCH_ID",
        "ORCA_TASK_ID",
        "ORCA_SESSION_ID",
        "ORCA_AGENT_SESSION_ID",
        "ORCA_CALLER_HANDLE",
    ]

    /// GUI 启动（Finder / Launchpad / 登录项）的进程只拿到
    /// `PATH=/usr/bin:/bin:/usr/sbin:/sbin`，而发送桥的 shebang 是 `#!/usr/bin/env node`。
    /// 不补 PATH 时每次发送都是 exit 127（`env: node: No such file or directory`）。
    /// 顺序照 native/host.sh、workflows/gen.mjs 的做法：homebrew → ~/.local/bin → /usr/local/bin。
    static let pathPrefixes = ["/opt/homebrew/bin", "~/.local/bin", "/usr/local/bin"]

    /// 给子进程用的环境：剔除 Orca 调度/会话身份变量，并在继承值的基础上把 node 所在目录补到 PATH 前面。
    static func childEnvironment(base: [String: String] = environment()) -> [String: String] {
        var env = base
        for key in strippedOrcaEnvKeys {
            env.removeValue(forKey: key)
        }
        let home = BotCatalog.homeDirectory(env: base).path
        var path: [String] = []
        for prefix in pathPrefixes {
            let directory = prefix.hasPrefix("~/") ? home + String(prefix.dropFirst(1)) : prefix
            if !path.contains(directory) { path.append(directory) }
        }
        let inherited = (base["PATH"] ?? "").split(separator: ":").map(String.init)
        let fallback = ["/usr/bin", "/bin", "/usr/sbin", "/sbin"]
        for directory in (inherited.isEmpty ? fallback : inherited) where !path.contains(directory) {
            path.append(directory)
        }
        env["PATH"] = path.joined(separator: ":")
        if (env["HOME"] ?? "").isEmpty { env["HOME"] = home }
        return env
    }

    /// 发送桥固定在这个位置；`A2ORCA_BIN` 只给自检和临时测试用。
    static func executableURL(env: [String: String] = environment()) -> URL {
        if let override = env["A2ORCA_BIN"], !override.isEmpty {
            return URL(fileURLWithPath: (override as NSString).expandingTildeInPath)
        }
        return BotCatalog.homeDirectory(env: env).appendingPathComponent(".local/bin/a2orca")
    }

    /// 与 `docs/v2-app.md` 里写的一致：`a2orca send` 的那个 argv。
    static func arguments(for request: SendRequest) -> [String] {
        var argv = ["send", "--bot", request.bot, "--source-app", request.sourceApp, "--text-file", "-"]
        let fromValue = request.from.trimmingCharacters(in: .whitespacesAndNewlines)
        if !fromValue.isEmpty {
            argv.append("--from")
            argv.append(fromValue)
        }
        if request.newChat {
            argv.append("--new-chat")
        }
        for file in request.files where !file.isEmpty {
            argv.append("--file")
            argv.append(file)
        }
        // 指令原样传，不 trim、不裁行：以 `-` 开头、含换行、含引号、带缩进的指令
        // 都要完整到桥（trim 过的版本会吃掉缩进和行尾换行）。只有「全是空白」才算没写。
        if !request.instruction.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            argv.append("--instruction")
            argv.append(request.instruction)
        }
        return argv
    }

    /// 跑一次发送桥。选中文字经 stdin 进去（`--text-file -`）。
    /// 失败一律返回结果，不抛异常：面板要留住草稿并显示原因。
    static func send(_ request: SendRequest, timeout: TimeInterval = 45) -> SendOutcome {
        let url = executableURL()
        guard FileManager.default.isExecutableFile(atPath: url.path) else {
            return SendOutcome(
                code: -1,
                stderr: "找不到发送桥 \(url.path)：先按 v1 文档把 bridge/a2orca 链到 ~/.local/bin",
                stdout: "",
                timedOut: false
            )
        }

        let process = Process()
        process.executableURL = url
        process.arguments = arguments(for: request)
        process.environment = childEnvironment()

        let inputPipe = Pipe()
        let outputPipe = Pipe()
        let errorPipe = Pipe()
        process.standardInput = inputPipe
        process.standardOutput = outputPipe
        process.standardError = errorPipe

        do {
            try process.run()
        } catch {
            return SendOutcome(
                code: -1,
                stderr: "启动发送桥失败：\(error.localizedDescription)",
                stdout: "",
                timedOut: false
            )
        }

        // stdin 和两个输出管道都在后台搬，避免桥输出较多时互相堵死。
        let box = OutputBox()
        DispatchQueue.global(qos: .userInitiated).async {
            inputPipe.fileHandleForWriting.write(Data(request.text.utf8))
            try? inputPipe.fileHandleForWriting.close()
        }
        DispatchQueue.global(qos: .userInitiated).async {
            let data = outputPipe.fileHandleForReading.readDataToEndOfFile()
            box.setStdout(data)
        }
        DispatchQueue.global(qos: .userInitiated).async {
            let data = errorPipe.fileHandleForReading.readDataToEndOfFile()
            box.setStderr(data)
        }

        var timedOut = false
        let deadline = Date().addingTimeInterval(timeout)
        while process.isRunning && Date() < deadline {
            usleep(50_000)
        }
        if process.isRunning {
            timedOut = true
            process.terminate()
            usleep(300_000)
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        }
        process.waitUntilExit()

        let code = timedOut ? -2 : process.terminationStatus
        return SendOutcome(
            code: code,
            stderr: box.stderrText,
            stdout: box.stdoutText,
            timedOut: timedOut
        )
    }
}

/// 两个读线程往这里塞结果，主线程读的时候加锁。
private final class OutputBox {
    private let lock = NSLock()
    private var stdoutData = Data()
    private var stderrData = Data()

    func setStdout(_ data: Data) {
        lock.lock(); stdoutData = data; lock.unlock()
    }

    func setStderr(_ data: Data) {
        lock.lock(); stderrData = data; lock.unlock()
    }

    var stdoutText: String {
        lock.lock(); defer { lock.unlock() }
        return String(decoding: stdoutData, as: UTF8.self)
    }

    var stderrText: String {
        lock.lock(); defer { lock.unlock() }
        return String(decoding: stderrData, as: UTF8.self)
    }
}
