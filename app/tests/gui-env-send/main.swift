import Foundation

// A1 回归测试：GUI（launchd）启动的 App 只继承 PATH=/usr/bin:/bin:/usr/sbin:/sbin，
// 而发送桥的 shebang 是 `#!/usr/bin/env node` —— 不补 PATH，每次发送都是 exit 127。
//
// 这个 harness 用真的 `Bridge.send` 在同样极简的环境里跑一次发送，断言：
//   1. 退出码 0（不是 127）；
//   2. 指令原样到达桥（含换行、双引号、前导 `--`、缩进），没被 trim 或截断。
//
// verify.sh 的 app 段这么跑（stub 的 shebang 故意也是 `#!/usr/bin/env node`）：
//   env -i HOME="$HOME" PATH="/usr/bin:/bin" A2ORCA_BIN="<stub>" ./gui-env-send "<instruction>"
// 退出码 0 = 通过，1 = 失败。

let instruction = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : ""
let request = SendRequest(
    bot: "主",
    text: "第一行选中文字\n第二行",
    files: [],
    instruction: instruction,
    sourceApp: "Safari"
)

let outcome = Bridge.send(request, timeout: 20)
print("code=\(outcome.code) timedOut=\(outcome.timedOut)")
print("stdout=\(outcome.stdout)")
print("stderr=\(outcome.stderr)")
print("子进程 PATH=\(Bridge.childEnvironment()["PATH"] ?? "")")

var ok = outcome.code == 0
if !ok {
    print("失败：发送桥退出码 \(outcome.code)（127 就是 PATH 里找不到 node）")
} else if let data = outcome.stdout.data(using: .utf8),
          let echoed = try? JSONSerialization.jsonObject(with: data) as? [String] {
    let expected = Bridge.arguments(for: request)
    if echoed == expected {
        print("argv 原样到达：\(echoed)")
    } else {
        ok = false
        print("失败：argv 不一致\n  期望：\(expected)\n  实得：\(echoed)")
    }
} else {
    ok = false
    print("失败：stub 没有回 argv JSON")
}

print(ok ? "PASS" : "FAIL")
exit(ok ? 0 : 1)
