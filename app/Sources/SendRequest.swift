import Foundation

/// 一次发送的输入。argv 拼装是纯函数，`--self-check` 直接断言它。
struct SendRequest: Equatable {
    var bot: String
    var text: String
    var files: [String]
    var instruction: String
    var sourceApp: String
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
            // 桥对退出码 2 已经说了「已入队，可重发」，原样显示，别叠第二层前缀。
            return detail.isEmpty ? "没送出去，已入队（可用 a2orca retry 重发）。" : detail
        }
        if code == -1 { return detail }
        let why = detail.isEmpty ? "（没有输出）" : "：\(detail)"
        return "发送桥退出码 \(code)\(why)"
    }
}

enum Bridge {
    static func environment() -> [String: String] { ProcessInfo.processInfo.environment }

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
        for file in request.files where !file.isEmpty {
            argv.append("--file")
            argv.append(file)
        }
        let instruction = request.instruction.trimmingCharacters(in: .whitespacesAndNewlines)
        if !instruction.isEmpty {
            argv.append("--instruction")
            argv.append(instruction)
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
