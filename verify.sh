#!/bin/bash
# 一条命令验收 v1：测试套件能自己退出、工作流能生成并通过 plutil、发送桥真的落到固定入口会话、
# 扩展里没有硬编码的默认新建会话。任何一条失败都以非 0 退出。
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CLI="$ROOT/bridge/a2orca"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/a2orca-verify.XXXXXX")"
cleanup() { rm -rf "$TMP"; }
trap cleanup EXIT

TOTAL=0
FAILED=0
ok() { TOTAL=$((TOTAL + 1)); printf '  ✓ %s\n' "$1"; }
bad() { TOTAL=$((TOTAL + 1)); FAILED=$((FAILED + 1)); printf '  ✗ %s\n' "$1"; }
step() { printf '\n== %s ==\n' "$1"; }

expect_eq() { # 说明 实际 期望
  if [ "$2" = "$3" ]; then ok "$1"; else bad "$1（实际：$2 / 期望：$3）"; fi
}
expect_contains() { # 说明 文本 片段
  case "$2" in
    *"$3"*) ok "$1" ;;
    *) bad "$1（没有找到：$3）" ;;
  esac
}
expect_absent() { # 说明 正则 文件...
  local desc="$1" pattern="$2"
  shift 2
  if grep -Eq -- "$pattern" "$@"; then bad "$desc"; else ok "$desc"; fi
}

# 本机没有 timeout 命令，自己看门狗：超时就杀掉并返回 124。
run_guarded() {
  local secs="$1"
  shift
  "$@" &
  local pid=$!
  local waited=0
  while kill -0 "$pid" 2>/dev/null; do
    sleep 1
    waited=$((waited + 1))
    if [ "$waited" -ge "$secs" ]; then
      kill -9 "$pid" 2>/dev/null || true
      wait "$pid" 2>/dev/null || true
      return 124
    fi
  done
  wait "$pid"
}

step "1/5 node --test --test-force-exit（必须跑完自己退出）"
TEST_LOG="$TMP/test.log"
run_guarded 240 node --test --test-force-exit </dev/null >"$TEST_LOG" 2>&1
TEST_STATUS=$?
if [ "$TEST_STATUS" -eq 124 ]; then
  bad "测试套件 240 秒没有退出（--test-force-exit 没生效？）"
elif [ "$TEST_STATUS" -ne 0 ]; then
  bad "测试套件失败（exit ${TEST_STATUS}）"
  tail -40 "$TEST_LOG"
else
  PASSED="$(grep -E '^# pass ' "$TEST_LOG" | tail -1 | awk '{print $3}')"
  ok "测试套件退出码 0，通过 $PASSED 项"
fi

step "2/5 Automator 工作流：生成 + plutil -lint + 关键键"
WF_DIR="$TMP/workflows"
if node "$ROOT/workflows/gen.mjs" --out "$WF_DIR" >"$TMP/gen.log" 2>&1; then
  ok "gen.mjs 生成成功"
else
  bad "gen.mjs 生成失败"
  cat "$TMP/gen.log"
fi

ASK="$WF_DIR/Orca - 提问.workflow"
SEND="$WF_DIR/Orca - 送文件.workflow"
for wf in "$ASK" "$SEND"; do
  name="$(basename "$wf" .workflow)"
  if [ -d "$wf" ]; then ok "存在 $name.workflow"; else bad "缺 $name.workflow"; fi
  for plist in "Contents/Info.plist" "Contents/document.wflow"; do
    if plutil -lint "$wf/$plist" >/dev/null 2>&1; then
      ok "$name/$plist 通过 plutil -lint"
    else
      bad "$name/$plist 不是合法 plist"
    fi
  done
done

extract() { plutil -extract "$2" raw -o - "$1" 2>/dev/null; }

expect_eq "提问服务接收纯文本" "$(extract "$ASK/Contents/Info.plist" NSServices.0.NSSendTypes.0)" "public.utf8-plain-text"
expect_eq "提问服务走 runWorkflowAsService" "$(extract "$ASK/Contents/Info.plist" NSServices.0.NSMessage)" "runWorkflowAsService"
expect_eq "提问服务菜单名" "$(extract "$ASK/Contents/Info.plist" NSServices.0.NSMenuItem.default)" "向 Orca 提问"
expect_eq "提问服务从 stdin 读（inputMethod=0）" "$(extract "$ASK/Contents/document.wflow" actions.0.action.ActionParameters.inputMethod)" "0"
expect_eq "送文件服务接收 public.item" "$(extract "$SEND/Contents/Info.plist" NSServices.0.NSSendFileTypes.0)" "public.item"
expect_eq "送文件服务菜单名" "$(extract "$SEND/Contents/Info.plist" NSServices.0.NSMenuItem.default)" "发送到 Orca"
expect_eq "送文件服务按参数读（inputMethod=1）" "$(extract "$SEND/Contents/document.wflow" actions.0.action.ActionParameters.inputMethod)" "1"
expect_eq "提问服务类型" "$(extract "$ASK/Contents/document.wflow" workflowMetaData.workflowTypeIdentifier)" "com.apple.Automator.servicesMenu"
expect_contains "提问脚本调用 a2orca send" "$(extract "$ASK/Contents/document.wflow" actions.0.action.ActionParameters.COMMAND_STRING)" "a2orca"
expect_contains "提问脚本用 send 子命令" "$(extract "$ASK/Contents/document.wflow" actions.0.action.ActionParameters.COMMAND_STRING)" "send"
ASK_CMD="$(extract "$ASK/Contents/document.wflow" actions.0.action.ActionParameters.COMMAND_STRING)"
printf '%s' "$ASK_CMD" > "$TMP/ask-command.txt"
expect_contains "提问脚本用 lsappinfo 取前台 App" "$ASK_CMD" "lsappinfo"
expect_contains "提问脚本用 --source-app 传调用方" "$ASK_CMD" "--source-app"
expect_absent "提问脚本不申请新权限" 'tccutil|System Events|screencapture|requestAccess|AXIsProcessTrusted' "$TMP/ask-command.txt"
expect_contains "送文件脚本逐个 --file" "$(extract "$SEND/Contents/document.wflow" actions.0.action.ActionParameters.COMMAND_STRING)" '--file "$f"'

step "3/5 假 orca 下：dry-run 与真实发送走 agent launch/send 新通道"
BIN_DIR="$TMP/bin"
mkdir -p "$BIN_DIR"
cat >"$BIN_DIR/orca" <<'STUB'
#!/usr/bin/env node
const fs = require("fs");
const args = process.argv.slice(2);
if (process.env.A2ORCA_ARGV_LOG) {
  fs.appendFileSync(process.env.A2ORCA_ARGV_LOG, JSON.stringify(args) + "\n");
}
function out(o) { process.stdout.write(JSON.stringify(o) + "\n"); }
if (args[0] === "agent" && args[1] === "launch") {
  const sessionId = process.env.A2ORCA_STUB_CHAT_ID || "chat-new";
  out({ ok: true, result: { outcome: { sessionId, worktreeId: "wt-" + sessionId, kind: "structured" } } });
} else if (args[0] === "agent" && args[1] === "send") {
  out({ ok: true, result: { status: "accepted", messageId: "msg-verify-" + (process.env.A2ORCA_STUB_CHAT_ID || "chat-new") } });
} else if (args[0] === "chat" && args[1] === "rename") {
  out({ ok: true, result: { applied: true } });
} else if (args[0] === "orchestration" && args[1] === "send") {
  out({ ok: false, error: "legacy orchestration send 不应再被调用" });
} else if (args[0] === "status") {
  out({ ok: true, result: { runtime: { reachable: true } } });
} else if (args[0] === "bot" && args[1] === "list") {
  out({ ok: true, result: { bots: [{ name: "主" }, { name: "Eggbot" }] } });
} else {
  out({ ok: true, result: {} });
}
STUB
cat >"$BIN_DIR/osascript" <<'STUB'
#!/bin/sh
printf '%s\n' "$*" >> "${A2ORCA_NOTIFY_LOG:-/dev/null}"
STUB
chmod +x "$BIN_DIR/orca" "$BIN_DIR/osascript"

cat >"$TMP/probe.js" <<'JS'
"use strict";
const assert = require("node:assert/strict");
const { spawnSync } = require("node:child_process");
const fs = require("node:fs");
const path = require("node:path");

const cli = process.argv[2];
const home = process.argv[3];
const binDir = process.argv[4];
const userHome = path.join(home, "userhome");
const botDir = path.join(userHome, ".orca", "bots", "bot");
fs.mkdirSync(botDir, { recursive: true });
fs.writeFileSync(path.join(botDir, "bot.json"), JSON.stringify({ id: "bot", name: "主", agent: "pi" }));
const env = {
  ...process.env,
  HOME: userHome,
  A2ORCA_HOME: home,
  ORCA_CLI_COMMAND: path.join(binDir, "orca"),
  A2ORCA_ARGV_LOG: path.join(home, "argv.log"),
  A2ORCA_NOTIFY_LOG: path.join(home, "notify.log"),
  A2ORCA_STUB_CHAT_ID: "chat-fixed-verify",
  PATH: `${binDir}:${process.env.PATH || ""}`,
  // 既有 verify 探针验证旧行为；自动路由由 node --test 的专门用例覆盖。
  A2ORCA_ROUTING: "off",
};
// 测试进程可能就跑在 Orca 会话里；探针默认按「普通终端」跑，--from 归一化在普通/Orca 会话两种环境里各自验。
delete env.ORCA_AGENT_SESSION_ID;
delete env.ORCA_TERMINAL_HANDLE;

let failed = 0;
function check(name, fn) {
  try {
    fn();
    process.stdout.write(`  ✓ ${name}\n`);
  } catch (e) {
    failed += 1;
    process.stdout.write(`  ✗ ${name}：${e.message.split("\n")[0]}\n`);
  }
}
function run(...args) {
  return spawnSync(cli, args, { encoding: "utf8", env, input: undefined, timeout: 30000, stdio: ["ignore", "pipe", "pipe"] });
}
function runWith(extraEnv, ...args) {
  return spawnSync(cli, args, {
    encoding: "utf8",
    env: { ...env, ...extraEnv },
    input: undefined,
    timeout: 30000,
    stdio: ["ignore", "pipe", "pipe"],
  });
}
function argValue(argv, flag) {
  const i = argv.indexOf(flag);
  return i < 0 ? undefined : argv[i + 1];
}
function outboxEntries() {
  const dir = path.join(home, "outbox");
  if (!fs.existsSync(dir)) return [];
  return fs.readdirSync(dir).filter((f) => f.endsWith(".json")).map((f) => JSON.parse(fs.readFileSync(path.join(dir, f), "utf8")));
}
// 默认发送是前台立即 accepted + 后台 worker 收口；探针需要等后台把 outbox 落到终态。
function waitFor(fn, ms = 10000) {
  const buf = new Int32Array(new SharedArrayBuffer(4));
  const deadline = Date.now() + ms;
  for (;;) {
    const value = fn();
    if (value) return value;
    if (Date.now() > deadline) return null;
    Atomics.wait(buf, 0, 0, 20);
  }
}

const dry = run("send", "--dry-run", "--text", "verify 选中", "--title", "verify 标题");
check("dry-run 退出码 0", () => assert.equal(dry.status, 0, dry.stderr));
const dryJson = JSON.parse(dry.stdout);
check("dry-run 首次用 agent launch", () => {
  assert.equal(dryJson.argv[0], "agent");
  assert.equal(dryJson.argv[1], "launch");
  assert.equal(argValue(dryJson.argv, "--environment"), "local");
  assert.equal(argValue(dryJson.argv, "--agent"), "pi");
  assert.equal(argValue(dryJson.argv, "--worktree"), "path:" + botDir);
  assert.equal(argValue(dryJson.argv, "--surface"), "chat");
  assert.equal(dryJson.argv.includes("--from"), false);
  assert.equal(dryJson.argv.includes("--to"), false);
});
check("dry-run subject 带入口前缀", () => assert.equal(dryJson.subject, "[入口] verify 标题"));
check("dry-run 正文引用选中内容", () => assert.ok(dryJson.body.includes("> verify 选中")));
check("dry-run prompt 带 A2Orca 消息头与完整正文，不含回信指令", () => {
  const prompt = argValue(dryJson.argv, "--prompt");
  assert.ok(prompt.startsWith("[来自 A2Orca]\nSubject: [入口] verify 标题\n\n"));
  assert.ok(prompt.includes("> verify 选中"));
  assert.equal(prompt.includes("orchestration reply"), false);
  assert.equal(prompt.includes("botRequest"), false);
  assert.equal(prompt.includes("Reply:"), false);
});
check("dry-run 不落盘", () => {
  assert.equal(outboxEntries().length, 0);
  assert.equal(fs.existsSync(path.join(home, "config.json")), false);
});
const dryLegacyCli = run("send", "--dry-run", "--from", "a2orca", "--text", "verify legacy");
check("dry-run 旧句柄 a2orca 归一化为 app:a2orca 且不拼进 argv", () => {
  assert.equal(dryLegacyCli.status, 0, dryLegacyCli.stderr);
  const out = JSON.parse(dryLegacyCli.stdout);
  assert.equal(out.from, "app:a2orca");
  assert.equal(out.argv.includes("--from"), false);
});

const drySession = runWith(
  { ORCA_AGENT_SESSION_ID: "74802563-8c24-4339-837e-57806c2f4eb0" },
  "send",
  "--dry-run",
  "--text",
  "verify 选中"
);
check("dry-run Orca 会话里仍用新通道且不带 --from", () => {
  assert.equal(drySession.status, 0, drySession.stderr);
  const out = JSON.parse(drySession.stdout);
  assert.equal(out.from, "app:a2orca");
  assert.equal(out.argv.includes("--from"), false);
  assert.equal(out.argv[0], "agent");
});

const real = run("send", "--text", "verify 选中", "--title", "verify 标题");
check("真实 send 退出码 0", () => assert.equal(real.status, 0, real.stderr));
check("真实 send 成功时静默", () => assert.equal(real.stdout, ""));
check("真实 send 返回时已落 pending outbox", () => {
  const early = outboxEntries();
  assert.equal(early.length, 1);
  assert.ok(["pending", "sent"].includes(early[0].status), `意外状态：${early[0].status}`);
});
const entriesReady = waitFor(() => {
  const es = outboxEntries();
  return es.length === 1 && es[0].status === "sent" ? es : null;
});
check("后台 worker 在 10 秒内把 outbox 收口为 sent", () => assert.ok(entriesReady, "后台未在 10 秒内完成"));
const entries = entriesReady || outboxEntries();
check("outbox 里一条记录", () => assert.equal(entries.length, 1));
check("outbox 状态是 sent", () => assert.equal(entries[0] && entries[0].status, "sent"));
check("outbox 记下固定会话 id", () => assert.equal(entries[0] && entries[0].chatId, "chat-fixed-verify"));
// sent 先落盘，入口会话写入配置与改名是 best-effort 收尾：等它们落盘后再读配置/核对调用日志。
const cfgReady = waitFor(() => {
  try {
    const c = JSON.parse(fs.readFileSync(path.join(home, "config.json"), "utf8"));
    return c.entryChats && c.entryChats["主"] === "chat-fixed-verify" ? c : null;
  } catch {
    return null;
  }
});
const cfg = cfgReady || JSON.parse(fs.readFileSync(path.join(home, "config.json"), "utf8"));
check("配置记住入口会话", () => assert.equal(cfg.entryChats && cfg.entryChats["主"], "chat-fixed-verify"));

const dry2 = run("send", "--dry-run", "--text", "第二条");
check("第二次 dry-run 用 agent send 的固定 id", () => {
  const argv2 = JSON.parse(dry2.stdout).argv;
  assert.equal(argv2[0], "agent");
  assert.equal(argv2[1], "send");
  assert.equal(argValue(argv2, "--id"), "chat-fixed-verify");
});

const real2 = run("send", "--text", "verify 第二条");
check("第二次真实 send 退出码 0", () => assert.equal(real2.status, 0, real2.stderr));
const entries2Ready = waitFor(() => {
  const es = outboxEntries();
  return es.length === 2 && es.every((e) => e.status === "sent") ? es : null;
});
check("两次发送后台都标 sent", () => {
  assert.ok(entries2Ready, "第二条后台发送未在 10 秒内完成");
  assert.deepEqual((entries2Ready || outboxEntries()).map((e) => e.status), ["sent", "sent"]);
});

const callsReady = waitFor(() => {
  const list = readCalls(path.join(home, "argv.log"));
  return list.some((c) => c[0] === "chat" && c[1] === "rename") ? list : null;
});
const calls = callsReady || readCalls(path.join(home, "argv.log"));
const legacyCalls = calls.filter((c) => c[0] === "orchestration");
const launchCalls = calls.filter((c) => c[0] === "agent" && c[1] === "launch");
const agentSendCalls = calls.filter((c) => c[0] === "agent" && c[1] === "send");
check("不再出现 orchestration 调用", () => assert.equal(legacyCalls.length, 0));
check("dry-run 不调 orca：只有一次 launch 与一次 agent send", () => {
  assert.equal(launchCalls.length, 1);
  assert.equal(agentSendCalls.length, 1);
});
check("首次投递 launch 在 bot 主目录", () => {
  assert.equal(argValue(launchCalls[0], "--worktree"), "path:" + botDir);
  assert.equal(argValue(launchCalls[0], "--agent"), "pi");
  assert.equal(argValue(launchCalls[0], "--environment"), "local");
});
check("第二次投递落固定入口会话（agent send --id）", () => {
  assert.equal(argValue(agentSendCalls[0], "--id"), "chat-fixed-verify");
  assert.equal(argValue(agentSendCalls[0], "--environment"), "local");
});
check("只改一次会话名", () => assert.equal(calls.filter((c) => c[0] === "chat" && c[1] === "rename").length, 1));
check("改名用的是入口标题", () => assert.ok(calls.some((c) => c[0] === "chat" && c[1] === "rename" && argValue(c, "--name") === "[入口] 主")));

const { getBotNames } = require(path.join(path.dirname(cli), "lib", "bots.js"));
const botsDir = path.join(home, "orca-bots");
["主", "Eggbot"].forEach((name, i) => {
  const sub = path.join(botsDir, `bot-${i}`);
  fs.mkdirSync(sub, { recursive: true });
  fs.writeFileSync(path.join(sub, "bot.json"), JSON.stringify({ name }));
});
const botsStarted = process.hrtime.bigint();
const found = getBotNames({
  bin: path.join(binDir, "orca"),
  cachePath: path.join(home, "bots-cache-verify.json"),
  env,
  botsDir,
  refresh: false,
});
const botsMs = Number(process.hrtime.bigint() - botsStarted) / 1e6;
check(`bots 下拉从 ~/.orca/bots 即时取名（${botsMs.toFixed(2)}ms）`, () => {
  assert.equal(found.ok, true);
  assert.equal(found.source, "dir");
  assert.deepEqual(found.bots.slice().sort(), ["Eggbot", "主"].sort());
  assert.ok(botsMs < 1000, `应即时返回，实际 ${botsMs.toFixed(2)}ms`);
});
check("bots 目录可用时不调用 orca bot list", () => {
  assert.equal(calls.filter((c) => c[0] === "bot" && c[1] === "list").length, 0);
});

// v0.1.2 的 background.js 只发 {subject, body, bot}；宿主必须当 ask 原样转发。
const hostJs = path.join(path.dirname(path.dirname(cli)), "native", "host.js");
const hostHome = path.join(home, "host-legacy");
fs.mkdirSync(hostHome, { recursive: true });
const hostEnv = {
  ...env,
  A2ORCA_HOME: hostHome,
  A2ORCA_ARGV_LOG: path.join(hostHome, "argv.log"),
};
const legacyBody = Buffer.from(
  JSON.stringify({ subject: "[划词] 兼容测试", body: "旧扩展形状 body", bot: "主" })
);
const frame = Buffer.alloc(4);
frame.writeUInt32LE(legacyBody.length, 0);
const hostRun = spawnSync(process.execPath, [hostJs], {
  input: Buffer.concat([frame, legacyBody]),
  env: hostEnv,
  timeout: 30000,
});
check("旧扩展无 type 请求：宿主按 ask 处理并成功", () => {
  assert.equal(hostRun.status, 0, String(hostRun.stderr || ""));
  assert.ok(hostRun.stdout.length >= 4, "宿主没有按帧协议回复");
  const len = hostRun.stdout.readUInt32LE(0);
  const res = JSON.parse(hostRun.stdout.subarray(4, 4 + len).toString("utf8"));
  assert.equal(res.ok, true);
});
function readCalls(file) {
  try {
    return fs
      .readFileSync(file, "utf8")
      .trim()
      .split("\n")
      .filter(Boolean)
      .map((l) => JSON.parse(l));
  } catch {
    return [];
  }
}
const hostOutbox = path.join(hostHome, "outbox");
function readHostEntries() {
  return fs.existsSync(hostOutbox)
    ? fs
        .readdirSync(hostOutbox)
        .filter((f) => f.endsWith(".json"))
        .map((f) => JSON.parse(fs.readFileSync(path.join(hostOutbox, f), "utf8")))
    : [];
}
// native host 立即回复后退出，后台 worker 继续投递；先等 outbox 收口再核对正文与 orca 调用日志。
const hostEntriesReady = waitFor(() => {
  const es = readHostEntries();
  return es.length === 1 && es[0].status === "sent" ? es : null;
});
// 投递成功后 outbox 先落 sent，改名是 best-effort 收尾：等改名调用落日志后再核对。
const hostRenameReady = waitFor(() => {
  const calls = readCalls(path.join(hostHome, "argv.log"));
  return calls.some((c) => c[0] === "chat" && c[1] === "rename") ? calls : null;
});
const hostCalls = hostRenameReady || readCalls(path.join(hostHome, "argv.log"));
const hostLaunch = hostCalls.find((c) => c[0] === "agent" && c[1] === "launch");
check("旧扩展请求走新通道 launch", () => {
  assert.ok(hostLaunch, "宿主没有发起投递");
  assert.equal(hostCalls.filter((c) => c[0] === "orchestration").length, 0);
  assert.equal(argValue(hostLaunch, "--environment"), "local");
  assert.equal(argValue(hostLaunch, "--agent"), "pi");
  assert.equal(argValue(hostLaunch, "--worktree"), "path:" + botDir);
  assert.equal(argValue(hostLaunch, "--surface"), "chat");
  const prompt = argValue(hostLaunch, "--prompt");
  assert.ok(prompt.startsWith("[来自 A2Orca]\nSubject: [划词] 兼容测试\n\n旧扩展形状 body"));
  assert.equal(prompt.includes("orchestration reply"), false);
  assert.equal(prompt.includes("botRequest"), false);
});
const hostRename = hostCalls.find((c) => c[0] === "chat" && c[1] === "rename");
check("旧扩展首次投递记住入口并改名 [入口] 主", () => {
  assert.ok(hostRename, "宿主没有改名");
  assert.equal(argValue(hostRename, "--name"), "[入口] 主");
});
check("旧扩展请求后台 worker 在 10 秒内收口为 sent", () => assert.ok(hostEntriesReady, "host 后台未完成"));
const hostEntries = hostEntriesReady || readHostEntries();
check("旧扩展正文原样转发（不套新模板）", () => {
  assert.equal(hostEntries.length, 1);
  assert.equal(hostEntries[0].subject, "[划词] 兼容测试");
  assert.equal(hostEntries[0].body, "旧扩展形状 body");
});

const emptyHome = path.join(home, "empty-input");
const emptyRun = spawnSync(cli, ["send"], {
  encoding: "utf8",
  env: { ...env, A2ORCA_HOME: emptyHome, A2ORCA_ARGV_LOG: path.join(emptyHome, "argv.log") },
  input: "",
  timeout: 30000,
});
check("空输入退出码 3 且提示没有可发的内容", () => {
  assert.equal(emptyRun.status, 3, emptyRun.stderr);
  assert.match(emptyRun.stderr, /没有可发的内容/);
  assert.equal(emptyRun.stdout, "");
});
check("空输入不写 outbox、不调用 orca", () => {
  const dir = path.join(emptyHome, "outbox");
  const count = fs.existsSync(dir) ? fs.readdirSync(dir).length : 0;
  assert.equal(count, 0);
  assert.equal(fs.existsSync(path.join(emptyHome, "argv.log")), false);
});

process.exit(failed ? 1 : 0);
JS

PROBE_STATUS=0
run_guarded 90 node "$TMP/probe.js" "$CLI" "$TMP/home" "$BIN_DIR" || PROBE_STATUS=$?
if [ "$PROBE_STATUS" -eq 124 ]; then
  bad "发送探针 90 秒没有退出"
elif [ "$PROBE_STATUS" -ne 0 ]; then
  bad "发送探针有断言失败"
else
  ok "发送探针全部断言通过"
fi

step "4/5 扩展里没有硬编码的默认新建会话"
expect_absent "core.js 不出现 --chat" '\-\-chat' "$ROOT/extension/core.js"
expect_absent "content.js 不出现 --chat" '\-\-chat' "$ROOT/extension/content.js"
expect_absent "core.js 不出现 chat new" 'chat[[:space:]]+new' "$ROOT/extension/core.js"
expect_absent "content.js 不出现 chat new" 'chat[[:space:]]+new' "$ROOT/extension/content.js"
expect_eq "manifest 版本 0.2.0" "$(node -p 'require("'"$ROOT"'/extension/manifest.json").version')" "0.2.0"
if node -p 'const m=require("'"$ROOT"'/extension/manifest.json"); process.exit(m.key ? 0 : 1)' >/dev/null 2>&1; then
  ok "manifest 保留 key（扩展 ID 不变）"
else
  bad "manifest 缺 key，扩展 ID 会变"
fi
if node -p 'const m=require("'"$ROOT"'/extension/manifest.json"); process.exit(m.content_scripts[0].js.includes("core.js") ? 0 : 1)' >/dev/null 2>&1; then
  ok "manifest 先加载 core.js"
else
  bad "manifest 没加载 core.js"
fi

step "5/5 app：编译 → --self-check → Info.plist → codesign → 仓库里不留 .app"
APP_BUILD="$ROOT/app/build.sh"
APP_BUNDLE="$ROOT/app/.build/A2Orca.app"
APP_BIN="$APP_BUNDLE/Contents/MacOS/A2Orca"
APP_PLIST="$APP_BUNDLE/Contents/Info.plist"

if [ -x "$APP_BUILD" ]; then
  run_guarded 300 "$APP_BUILD" </dev/null >"$TMP/app-build.log" 2>&1
  BUILD_STATUS=$?
  if [ "$BUILD_STATUS" -eq 124 ]; then
    bad "app/build.sh 300 秒没有结束"
  elif [ "$BUILD_STATUS" -ne 0 ]; then
    bad "app/build.sh 失败（exit ${BUILD_STATUS}）"
    tail -30 "$TMP/app-build.log"
  else
    ok "app/build.sh 编译并签名成功"
  fi
else
  bad "缺 app/build.sh（或没有执行权限）"
fi

if [ -x "$APP_BIN" ]; then
  run_guarded 90 "$APP_BIN" --self-check </dev/null >"$TMP/self-check.log" 2>&1
  SC_STATUS=$?
  if [ "$SC_STATUS" -eq 124 ]; then
    bad "--self-check 90 秒没有退出"
  elif [ "$SC_STATUS" -ne 0 ]; then
    bad "--self-check 退出码 ${SC_STATUS}（应为 0）"
    tail -30 "$TMP/self-check.log"
  else
    ok "--self-check 退出 0（$(grep -c '✓' "$TMP/self-check.log") 项通过）"
  fi
  # 权限两项从 CLI 跑会继承调用方的授权，不能当成 app 本体的结果
  expect_contains "self-check 把权限两项标注为「仅供参考」" \
    "$(cat "$TMP/self-check.log")" "仅供参考"
  expect_contains "self-check 汇总写明权限未计入通过率" \
    "$(cat "$TMP/self-check.log")" "未计入"
  if grep -q '状态项是否在屏幕上' "$TMP/self-check.log"; then
    ok "self-check 覆盖状态项可见性判断"
  else
    bad "self-check 没有状态项可见性检查"
  fi

  # 3.0.0 纯 CLI 子进程端到端隔离核验（独立 suite + 临时目录 + 假 bundle-id，零窗口、零激活、绝不碰真实环境）
  APP_EXPECTED_VERSION="$(tr -d '[:space:]' < "$ROOT/app/VERSION")"
  CLI_SUITE="com.onorca.entry.verify.$$.$(date +%s)"
  CLI_DIR="$TMP/cli-300"
  mkdir -p "$CLI_DIR/LaunchAgents"
  printf '{"targetBot":"主","entryChats":{}}\n' > "$CLI_DIR/config.json"
  CLI_STATUS_OUT="$(run_guarded 30 "$APP_BIN" --status-json --defaults-suite "$CLI_SUITE" --config-path "$CLI_DIR/config.json" --launch-agent-dir "$CLI_DIR/LaunchAgents" --status-file "$CLI_DIR/helper-status.json" --bundle-id "com.onorca.entry.verify.none" </dev/null 2>"$TMP/cli-status.err")"
  CLI_STATUS_RC=$?
  if [ "$CLI_STATUS_RC" -eq 0 ] && node -e '
    const raw = process.argv[1];
    const expectedVersion = process.argv[2];
    if (raw.includes("\n")) process.exit(2);
    const j = JSON.parse(raw);
    if (j.version !== expectedVersion) process.exit(3);
    if (j.helperRunning !== false || !Array.isArray(j.helperPids)) process.exit(4);
    if (j.accessibilityTrusted !== null || j.screenCaptureGranted !== null) process.exit(5);
    if (j.settings.showInDock !== false || j.settings.defaultNewChat !== true || j.settings.autoAppShot !== true || j.settings.launchAtLogin !== false || j.settings.targetBot !== "主") process.exit(6);
    if (j.settings.triggerShortcut !== "double-option" || j.settings.triggerShortcutDisplay !== "双击 ⌥") process.exit(7);
    if (typeof j.settings.triggerShortcutStatus !== "string" || typeof j.settings.triggerShortcutMessage !== "string") process.exit(8);
  ' "$CLI_STATUS_OUT" "$APP_EXPECTED_VERSION"; then
    ok "A2Orca --status-json 输出单行合法 JSON（version=${APP_EXPECTED_VERSION}，未运行权限为 null，showInDock 默认 false）"
  else
    bad "A2Orca --status-json 校验失败（exit ${CLI_STATUS_RC}）：${CLI_STATUS_OUT} $(cat "$TMP/cli-status.err")"
  fi

  if run_guarded 30 "$APP_BIN" --set-pref showInDock true --defaults-suite "$CLI_SUITE" --launch-agent-dir "$CLI_DIR/LaunchAgents" </dev/null >/dev/null 2>&1 \
    && run_guarded 30 "$APP_BIN" --set-pref launchAtLogin true --defaults-suite "$CLI_SUITE" --launch-agent-dir "$CLI_DIR/LaunchAgents" </dev/null >/dev/null 2>&1; then
    CLI_STATUS_AFTER="$(run_guarded 30 "$APP_BIN" --status-json --defaults-suite "$CLI_SUITE" --config-path "$CLI_DIR/config.json" --launch-agent-dir "$CLI_DIR/LaunchAgents" --status-file "$CLI_DIR/helper-status.json" --bundle-id "com.onorca.entry.verify.none" </dev/null 2>/dev/null)"
    if node -e 'const j = JSON.parse(process.argv[1]); process.exit(j.settings.showInDock === true && j.settings.launchAtLogin === true && j.accessibilityTrusted === null && j.screenCaptureGranted === null ? 0 : 1);' "$CLI_STATUS_AFTER"; then
      ok "A2Orca --set-pref 隔离持久化（showInDock / launchAtLogin）与回读通过"
    else
      bad "A2Orca --set-pref 持久化回读不匹配：$CLI_STATUS_AFTER"
    fi
  else
    bad "A2Orca --set-pref 合法参数执行失败"
  fi

  if ! run_guarded 30 "$APP_BIN" --set-pref badKey true --defaults-suite "$CLI_SUITE" </dev/null >/dev/null 2>&1 \
    && ! run_guarded 30 "$APP_BIN" --set-pref showInDock maybe --defaults-suite "$CLI_SUITE" </dev/null >/dev/null 2>&1 \
    && ! run_guarded 30 "$APP_BIN" --open-privacy badKind </dev/null >/dev/null 2>&1 \
    && ! run_guarded 30 "$APP_BIN" --trigger compose --bundle-id "com.onorca.entry.verify.none" </dev/null >/dev/null 2>&1; then
    ok "A2Orca CLI 非法参数与未运行 --trigger 均返回非 0 退出码"
  else
    bad "A2Orca CLI 错误路径未返回非 0 退出码"
  fi
  defaults delete "$CLI_SUITE" >/dev/null 2>&1 || true
else
  bad "没有生成 $APP_BIN"
fi

# A1 + 发件人环境隔离回归：GUI（launchd）启动的 App 只继承 PATH=/usr/bin:/bin，
# 且若由 worker 拉起还可能携带 ORCA_TERMINAL_HANDLE / ORCA_RUN_ID / ORCA_DISPATCH_ID 等变量。
# 用 env -i 复现该环境，拿真的 Bridge.send 跑新建会话与复用入口两条，验证不再 exit 127、
# 指令原样到达、带 --from app:a2orca、--new-chat 准确切换且 ORCA_* 身份变量已被清除。
GUI_HARNESS_SRC="$ROOT/app/tests/gui-env-send/main.swift"
if [ -f "$GUI_HARNESS_SRC" ]; then
  GUI_STUB="$TMP/gui-stub-send"
  cat > "$GUI_STUB" <<'STUB'
#!/usr/bin/env node
const envOut = {};
for (const [k, v] of Object.entries(process.env)) {
  if (k.startsWith("ORCA_") || k === "A2ORCA_BIN") envOut[k] = v;
}
process.stdout.write(JSON.stringify({ argv: process.argv.slice(2), env: envOut }));
STUB
  chmod +x "$GUI_STUB"
  GUI_HARNESS="$TMP/gui-env-send"
  run_guarded 180 swiftc -swift-version 5 \
    "$ROOT/app/Sources/BotCatalog.swift" "$ROOT/app/Sources/SendRequest.swift" \
    "$GUI_HARNESS_SRC" -o "$GUI_HARNESS" </dev/null >"$TMP/gui-harness-build.log" 2>&1
  HARNESS_STATUS=$?
  if [ "$HARNESS_STATUS" -ne 0 ] || [ ! -x "$GUI_HARNESS" ]; then
    bad "A1 回归 harness 编译失败（exit ${HARNESS_STATUS}）"
    tail -20 "$TMP/gui-harness-build.log"
  else
    GUI_INSTRUCTION=$'--总结\n带 "引号" 的指令\n   缩进行'
    run_guarded 90 /usr/bin/env -i HOME="$HOME" PATH="/usr/bin:/bin" \
      ORCA_TERMINAL_HANDLE="structworker_fake" \
      ORCA_RUN_ID="run_fake" \
      ORCA_DISPATCH_ID="ctx_fake" \
      ORCA_TASK_ID="task_fake" \
      ORCA_SESSION_ID="sess_fake" \
      ORCA_AGENT_SESSION_ID="agent_fake" \
      ORCA_CALLER_HANDLE="caller_fake" \
      ORCA_PANE_KEY="pane_fake" \
      ORCA_ENVIRONMENT="remote_fake" \
      ORCA_PAIRING_CODE="pair_fake" \
      ORCA_REMOTE_PAIRING="1" \
      ORCA_USER_DATA_PATH="/tmp/orca-data" \
      ORCA_STRUCTURED_SESSION="1" \
      ORCA_AGENT_SESSION_SPAWN_TOKEN="spawn_tok" \
      ORCA_BOT_TOOLS_TOKEN="bot_tok" \
      ORCA_MCP_TOKEN="mcp_tok" \
      ORCA_FUTURE_TEST_KEY="future_val" \
      ORCA_CLI_COMMAND="/usr/local/bin/orca" \
      ORCA_BIN="/usr/local/bin/orca-bin" \
      A2ORCA_BIN="$GUI_STUB" "$GUI_HARNESS" "$GUI_INSTRUCTION" \
      </dev/null >"$TMP/gui-env-send.log" 2>&1
    GUI_STATUS=$?
    if [ "$GUI_STATUS" -eq 0 ]; then
      ok "A1 回归：env -i（PATH=/usr/bin:/bin）下发送桥不再是 exit 127"
      expect_contains "A1 回归：含换行/引号/前导 - 的指令原样到达桥" \
        "$(cat "$TMP/gui-env-send.log")" "argv 原样到达"
      expect_contains "AppShot sidecar 路径经 --appshot-context 原样到达桥" \
        "$(cat "$TMP/gui-env-send.log")" "appshot-context-test.json"
      expect_contains "发件人隔离回归：全部非白名单 ORCA_*（含 16 已知键与未知键）已清理且 --from app:a2orca / --new-chat 正确" \
        "$(cat "$TMP/gui-env-send.log")" "ORCA_* 身份变量已清理且 --from app:a2orca / --new-chat 均通过"
    else
      bad "A1 / 发件人隔离回归失败（exit ${GUI_STATUS}）"
      tail -20 "$TMP/gui-env-send.log"
    fi
  fi
else
  bad "缺 app/tests/gui-env-send/main.swift（A1 回归测试）"
fi

# 只读校验 app/install.sh 语法、静默后台启动参数与拉起 App 前全量清理非白名单 ORCA_* 变量（绝不执行 install.sh）
if [ -x "$ROOT/app/install.sh" ] && bash -n "$ROOT/app/install.sh" 2>/dev/null; then
  INSTALL_SRC="$(cat "$ROOT/app/install.sh")"
  expect_contains "app/install.sh 启动前动态清理非白名单 ORCA_* 变量" \
    "$INSTALL_SRC" "compgen -v ORCA_"
  expect_contains "app/install.sh 启动前显式清理 ORCA_PANE_KEY 与 ORCA_ENVIRONMENT" \
    "$INSTALL_SRC" "ORCA_PANE_KEY"
  expect_contains "app/install.sh 使用 -g 与 --background 静默拉起（不弹主窗不抢焦点）" \
    "$INSTALL_SRC" "--args --background"
  expect_contains "app/install.sh 安装后文案按配置读取当前唤起快捷键" \
    "$INSTALL_SRC" "trigger_shortcut_raw"
  expect_contains "app/install.sh 用 defaults export + plutil 取原生字符串（避开 defaults read 的 \\uXXXX 转义）" \
    "$INSTALL_SRC" "plutil -extract triggerShortcut raw"
  expect_contains "app/install.sh 主操作文案使用配置变量而非写死双击 ⌥" \
    "$INSTALL_SRC" '${TRIGGER_SHORTCUT_DISPLAY}'
  # 真实 plist 回归：macOS 的 defaults read 会把 ⌥P 输出成 \u2325P，必须走 plist 读取得到原字符。
  REAL_PREF_PLIST="$TMP/trigger-pref-option-p.plist"
  plutil -create xml1 "$REAL_PREF_PLIST"
  plutil -insert triggerShortcut -string '⌥P' "$REAL_PREF_PLIST"
  expect_eq "install.sh 从真实 plist 读到 ⌥P（不是 \\u2325P）" \
    "$(bash "$ROOT/app/install.sh" --print-trigger-from-pref "$REAL_PREF_PLIST" 2>&1)" "⌥P（可在 Orca 面板或控制台修改）"
  REAL_DOUBLE_PLIST="$TMP/trigger-pref-double-command.plist"
  plutil -create xml1 "$REAL_DOUBLE_PLIST"
  plutil -insert triggerShortcut -string 'double-command' "$REAL_DOUBLE_PLIST"
  expect_eq "install.sh 从真实 plist 读到 double-command" \
    "$(bash "$ROOT/app/install.sh" --print-trigger-from-pref "$REAL_DOUBLE_PLIST" 2>&1)" "双击 ⌘（连按两下 Command）"
  REAL_EMPTY_PLIST="$TMP/trigger-pref-empty.plist"
  plutil -create xml1 "$REAL_EMPTY_PLIST"
  expect_eq "install.sh 真实 plist 缺键回退双击 ⌥" \
    "$(bash "$ROOT/app/install.sh" --print-trigger-from-pref "$REAL_EMPTY_PLIST" 2>&1)" "双击 ⌥（连按两下 Option）"
  expect_eq "install.sh 偏好文件缺失回退双击 ⌥" \
    "$(bash "$ROOT/app/install.sh" --print-trigger-from-pref "$TMP/no-such-pref.plist" 2>&1)" "双击 ⌥（连按两下 Option）"
  # 组合键分支回归：bash 3.2 会把紧贴 $VAR 的非 ASCII 字节并入变量名，set -u 下报 unbound variable。
  # 自测入口只输出文案，不编译、不安装。
  expect_eq "install.sh 空配置回退双击 ⌥" \
    "$(bash "$ROOT/app/install.sh" --print-trigger-display "" 2>&1)" "双击 ⌥（连按两下 Option）"
  expect_eq "install.sh double-option 文案" \
    "$(bash "$ROOT/app/install.sh" --print-trigger-display double-option 2>&1)" "双击 ⌥（连按两下 Option）"
  expect_eq "install.sh double-command 文案" \
    "$(bash "$ROOT/app/install.sh" --print-trigger-display double-command 2>&1)" "双击 ⌘（连按两下 Command）"
  expect_eq "install.sh double-control 文案" \
    "$(bash "$ROOT/app/install.sh" --print-trigger-display double-control 2>&1)" "双击 ⌃（连按两下 Control）"
  expect_eq "install.sh double-shift 文案" \
    "$(bash "$ROOT/app/install.sh" --print-trigger-display double-shift 2>&1)" "双击 ⇧（连按两下 Shift）"
  expect_eq "install.sh 组合键分支在 set -u 下不报 unbound variable" \
    "$(bash "$ROOT/app/install.sh" --print-trigger-display "option-p" 2>&1)" "option-p（可在 Orca 面板或控制台修改）"
else
  bad "app/install.sh 缺失或语法错误"
fi

# 离屏 AppKit / 逻辑回归测试：NSApp.setActivationPolicy(.prohibited)，零可见窗口、零焦点抢占、
# 独立 test defaults、私有剪贴板；覆盖 Esc 闭环 / IME 组字保护 / 发送中保护 / 空选区拦截 / reading 防卡死 / 多屏裁剪。
OFFSCREEN_HARNESS_SRC="$ROOT/app/tests/offscreen-ui/main.swift"
if [ -f "$OFFSCREEN_HARNESS_SRC" ]; then
  OFFSCREEN_HARNESS="$TMP/offscreen-ui"
  run_guarded 180 swiftc -swift-version 5 \
    "$ROOT/app/Sources/BotCatalog.swift" \
    "$ROOT/app/Sources/SendRequest.swift" \
    "$ROOT/app/Sources/Settings.swift" \
    "$ROOT/app/Sources/ScreenGeometry.swift" \
    "$ROOT/app/Sources/Permissions.swift" \
    "$ROOT/app/Sources/SelectionReader.swift" \
    "$ROOT/app/Sources/Capture.swift" \
    "$ROOT/app/Sources/AXWindowText.swift" \
    "$ROOT/app/Sources/WindowEnrichment.swift" \
    "$ROOT/app/Sources/AppShotCapture.swift" \
    "$ROOT/app/Sources/HotKey.swift" \
    "$ROOT/app/Sources/TriggerShortcut.swift" \
    "$ROOT/app/Sources/AppMainMenu.swift" \
    "$ROOT/app/Sources/ComposePanel.swift" \
    "$ROOT/app/Sources/DoubleTapOptionDetector.swift" \
    "$ROOT/app/Sources/TriggerController.swift" \
    "$ROOT/app/Sources/HistoryStore.swift" \
    "$ROOT/app/Sources/LaunchAgentManager.swift" \
    "$ROOT/app/Sources/DashboardWindowController.swift" \
    "$ROOT/app/Sources/HelperCLI.swift" \
    "$ROOT/app/Sources/StatusIcon.swift" \
    "$ROOT/app/Sources/AppDelegate.swift" \
    "$OFFSCREEN_HARNESS_SRC" -o "$OFFSCREEN_HARNESS" </dev/null >"$TMP/offscreen-build.log" 2>&1
  OFFSCREEN_BUILD_STATUS=$?
  if [ "$OFFSCREEN_BUILD_STATUS" -ne 0 ] || [ ! -x "$OFFSCREEN_HARNESS" ]; then
    bad "离屏 UI 回归 harness 编译失败（exit ${OFFSCREEN_BUILD_STATUS}）"
    tail -20 "$TMP/offscreen-build.log"
  else
    run_guarded 90 "$OFFSCREEN_HARNESS" </dev/null >"$TMP/offscreen-ui.log" 2>&1
    OFFSCREEN_STATUS=$?
    if [ "$OFFSCREEN_STATUS" -eq 0 ]; then
      ok "离屏 UI 回归通过（$(grep -c '✓' "$TMP/offscreen-ui.log") 项通过，零弹窗）"
    else
      bad "离屏 UI 回归失败（exit ${OFFSCREEN_STATUS}）"
      tail -30 "$TMP/offscreen-ui.log"
    fi
  fi
else
  bad "缺 app/tests/offscreen-ui/main.swift（离屏 UI 回归测试）"
fi

# 固定签名身份脚本：语法 + 幂等检查（--check 不写任何东西）
SIGN_SCRIPT="$ROOT/app/make-signing-identity.sh"
if [ -x "$SIGN_SCRIPT" ] && bash -n "$SIGN_SCRIPT" 2>/dev/null; then
  ok "app/make-signing-identity.sh 存在、可执行、语法通过"
  run_guarded 60 "$SIGN_SCRIPT" --check </dev/null >"$TMP/sign-check.log" 2>&1
  SIGN_STATUS=$?
  if [ "$SIGN_STATUS" -eq 0 ]; then
    ok "签名身份已存在（--check 只读零弹窗，退出 0）"
  elif [ "$SIGN_STATUS" -eq 1 ]; then
    ok "签名身份还没建（--check 只读零弹窗，退出 1，构建会退回 ad-hoc 并警告）"
  else
    bad "make-signing-identity.sh --check 异常退出 $SIGN_STATUS"
    tail -10 "$TMP/sign-check.log"
  fi
else
  bad "缺 app/make-signing-identity.sh（或语法错误）"
fi

if [ -f "$APP_PLIST" ]; then
  expect_eq "CFBundleIdentifier=com.onorca.entry" \
    "$(plutil -extract CFBundleIdentifier raw -o - "$APP_PLIST" 2>/dev/null)" "com.onorca.entry"
  expect_eq "LSUIElement=1（静默启动不抢焦点，运行时由设置控制 Dock 显示）" \
    "$(plutil -extract LSUIElement raw -o - "$APP_PLIST" 2>/dev/null)" "true"
  expect_eq "NSHighResolutionCapable=1" \
    "$(plutil -extract NSHighResolutionCapable raw -o - "$APP_PLIST" 2>/dev/null)" "true"
  expect_eq "CFBundleShortVersionString 等于 app/VERSION" \
    "$(plutil -extract CFBundleShortVersionString raw -o - "$APP_PLIST" 2>/dev/null)" \
    "$(tr -d '[:space:]' < "$ROOT/app/VERSION")"
  expect_eq "CFBundleExecutable=A2Orca" \
    "$(plutil -extract CFBundleExecutable raw -o - "$APP_PLIST" 2>/dev/null)" "A2Orca"
else
  bad "缺 $APP_PLIST"
fi

if [ -d "$APP_BUNDLE" ]; then
  if codesign --verify --deep --strict "$APP_BUNDLE" >"$TMP/codesign.log" 2>&1; then
    ok "codesign --verify --deep --strict 通过"
  else
    bad "codesign 校验失败"
    cat "$TMP/codesign.log"
  fi
  expect_contains "签名标识符是 com.onorca.entry" \
    "$(codesign -dv "$APP_BUNDLE" 2>&1)" "Identifier=com.onorca.entry"
  SIGN_AUTHORITY="$(codesign -dv --verbose=4 "$APP_BUNDLE" 2>&1 | sed -n 's/^Authority=//p' | head -1)"
  ok "签名方式：${SIGN_AUTHORITY:-ad-hoc}（固定身份时升级不用重新授权）"
else
  bad "缺 $APP_BUNDLE"
fi

if [ -x "$APP_BIN" ]; then
  if strings -a "$APP_BIN" | grep -Eq 'tccutil'; then
    bad "二进制里出现 tccutil"
  else
    ok "二进制不含 tccutil"
  fi
  if strings -a "$APP_BIN" | grep -Eq 'launchctl'; then
    bad "二进制里出现 launchctl"
  else
    ok "二进制不含 launchctl"
  fi
else
  bad "没有二进制可查字符串"
fi

# 构建副本在点开头的 app/.build/ 里，LaunchServices 不索引；
# 仓库（以及主仓库）根下不能再出现 dist/A2Orca.app，否则 Launchpad 会多出一个「应用」。
if [ -e "$ROOT/dist/A2Orca.app" ]; then
  bad "仓库根还有 dist/A2Orca.app（Launchpad 会把它当成第二个应用）"
else
  ok "仓库根没有 dist/A2Orca.app"
fi
if [ -d "$HOME/Projects/a2orca" ] && [ -e "$HOME/Projects/a2orca/dist/A2Orca.app" ]; then
  bad "主仓库 $HOME/Projects/a2orca 还有 dist/A2Orca.app"
else
  ok "主仓库根没有 dist/A2Orca.app"
fi
STRAY_APPS="$(find "$ROOT" -maxdepth 5 -name '*.app' -not -path "$ROOT/app/.build/*" -not -path "$ROOT/node_modules/*" 2>/dev/null | head -5)"
if [ -z "$STRAY_APPS" ]; then
  ok "仓库里除 app/.build 外没有任何 .app"
else
  bad "仓库里出现了不该有的 .app：$(printf '%s ' $STRAY_APPS)"
fi

APP_ICNS="$APP_BUNDLE/Contents/Resources/A2Orca.icns"
if [ -s "$APP_ICNS" ]; then
  ok "包内有图标 A2Orca.icns（$(stat -f%z "$APP_ICNS") 字节）"
else
  bad "包内缺 A2Orca.icns"
fi
if [ -f "$APP_PLIST" ]; then
  expect_eq "CFBundleIconFile=A2Orca" \
    "$(plutil -extract CFBundleIconFile raw -o - "$APP_PLIST" 2>/dev/null)" "A2Orca"
fi

printf '\n== 汇总 ==\n%d/%d 项通过' "$((TOTAL - FAILED))" "$TOTAL"
if [ "$FAILED" -ne 0 ]; then
  printf '，%d 项失败\n' "$FAILED"
  exit 1
fi
printf '\n'
exit 0
