import Foundation

// A1 + 发件人环境隔离回归测试：
// 1. GUI（launchd）启动的 App 只继承 PATH=/usr/bin:/bin，发送桥 shebang 是 `#!/usr/bin/env node` -> 退出码必须是 0（不是 127）；
// 2. 即使父进程带着 worker 的 ORCA_TERMINAL_HANDLE / ORCA_RUN_ID / ORCA_DISPATCH_ID / ORCA_TASK_ID /
//    ORCA_SESSION_ID / ORCA_AGENT_SESSION_ID / ORCA_CALLER_HANDLE，子进程环境里必须已清除，
//    同时保留 ORCA_CLI_COMMAND / A2ORCA_BIN / HOME / PATH；
// 3. 验证默认 newChat=true 带 `--from app:a2orca` 和 `--new-chat`、复用模式 newChat=false 带 `--from app:a2orca` 且不含 `--new-chat`；
// 4. 验证含换行、双引号、前导 `--`、缩进的指令原样到达桥。

let instruction = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : ""

func verifyCase(label: String, request: SendRequest, expectNewChat: Bool) -> Bool {
    let outcome = Bridge.send(request, timeout: 20)
    print("[\(label)] code=\(outcome.code) timedOut=\(outcome.timedOut)")
    print("[\(label)] stdout=\(outcome.stdout)")
    if !outcome.stderr.isEmpty { print("[\(label)] stderr=\(outcome.stderr)") }

    guard outcome.code == 0 else {
        print("失败[\(label)]：发送桥退出码 \(outcome.code)（127 就是 PATH 里找不到 node）")
        return false
    }
    guard let data = outcome.stdout.data(using: .utf8),
          let payload = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let echoedArgv = payload["argv"] as? [String],
          let echoedEnv = payload["env"] as? [String: Any]
    else {
        print("失败[\(label)]：stub 没有回 {argv, env} JSON")
        return false
    }

    var ok = true
    let expected = Bridge.arguments(for: request)
    if echoedArgv == expected {
        print("[\(label)] argv 原样到达：\(echoedArgv)")
    } else {
        ok = false
        print("失败[\(label)]：argv 不一致\n  期望：\(expected)\n  实得：\(echoedArgv)")
    }

    let hasNewChat = echoedArgv.contains("--new-chat")
    if hasNewChat != expectNewChat {
        ok = false
        print("失败[\(label)]：--new-chat 存在性不符（期望 \(expectNewChat)，实得 \(hasNewChat)）")
    }
    if let fromIdx = echoedArgv.firstIndex(of: "--from"),
       fromIdx + 1 < echoedArgv.count,
       echoedArgv[fromIdx + 1] == "app:a2orca" {
        print("[\(label)] --from app:a2orca 已到位")
    } else {
        ok = false
        print("失败[\(label)]：缺少 --from app:a2orca")
    }

    for (key, value) in echoedEnv where key.hasPrefix("ORCA_") && !Bridge.preservedOrcaEnvKeys.contains(key) {
        if !(value is NSNull) {
            ok = false
            print("失败[\(label)]：子进程仍继承了 \(key)=\(value)")
        }
    }
    if let expectedCli = ProcessInfo.processInfo.environment["ORCA_CLI_COMMAND"],
       (echoedEnv["ORCA_CLI_COMMAND"] as? String) != expectedCli {
        ok = false
        print("失败[\(label)]：ORCA_CLI_COMMAND 未保留")
    }
    if let expectedBin = ProcessInfo.processInfo.environment["ORCA_BIN"],
       (echoedEnv["ORCA_BIN"] as? String) != expectedBin {
        ok = false
        print("失败[\(label)]：ORCA_BIN 未保留")
    }
    return ok
}

print("子进程 PATH=\(Bridge.childEnvironment()["PATH"] ?? "")")
let okNew = verifyCase(
    label: "new-chat",
    request: SendRequest(
        bot: "主",
        text: "第一行选中文字\n第二行",
        files: [],
        instruction: instruction,
        sourceApp: "Safari",
        newChat: true
    ),
    expectNewChat: true
)
let okReuse = verifyCase(
    label: "reuse-entry",
    request: SendRequest(
        bot: "主",
        text: "复用入口内容",
        files: [],
        instruction: "",
        sourceApp: "Notes",
        newChat: false
    ),
    expectNewChat: false
)

let okContext = verifyCase(
    label: "appshot-context",
    request: SendRequest(
        bot: "主",
        text: "",
        images: ["/tmp/appshot-context-test.png"],
        files: [],
        instruction: "看图",
        sourceApp: "Safari",
        newChat: false,
        appshotContextPath: "/tmp/appshot-context-test.json"
    ),
    expectNewChat: false
)
let allOK = okNew && okReuse && okContext
if allOK {
    print("ORCA_* 身份变量已清理且 --from app:a2orca / --new-chat 均通过")
}
print(allOK ? "PASS" : "FAIL")
exit(allOK ? 0 : 1)
