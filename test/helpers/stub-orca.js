"use strict";

// 测试用的假 orca：记录 argv、按环境变量决定成功或失败，绝不碰真实 Orca。
const fs = require("node:fs");
const path = require("node:path");

const STUB_SOURCE = `#!/usr/bin/env node
"use strict";
const fs = require("fs");
const args = process.argv.slice(2);
const log = process.env.A2ORCA_ARGV_LOG;
if (log) fs.appendFileSync(log, JSON.stringify(args) + "\\n");
const joined = args.join(" ");
const failMsg = process.env.A2ORCA_STUB_FAIL_MSG || null;
function failNow(reason) {
  const failJson = process.env.A2ORCA_STUB_FAIL_JSON || "";
  if (failJson) {
    const text = String(failJson).trim();
    process.stdout.write((text.endsWith("\\n") ? text : text + "\\n"));
    process.exit(1);
  }
  process.stderr.write((failMsg || reason) + "\\n");
  process.exit(1);
}
const fail = process.env.A2ORCA_STUB_FAIL || "";
if (fail && joined.includes(fail)) failNow("stub failure: " + fail);
// A2ORCA_STUB_FAIL_ONCE：只失败前 N 次（默认 1 次），用来模拟瞬时错误。
const failOnce = process.env.A2ORCA_STUB_FAIL_ONCE || "";
if (failOnce && joined.includes(failOnce)) {
  const counterFile = process.env.A2ORCA_STUB_COUNTER;
  const limit = Number(process.env.A2ORCA_STUB_FAIL_ONCE_TIMES || 1);
  let used = 0;
  if (counterFile) {
    try {
      used = Number(fs.readFileSync(counterFile, "utf8")) || 0;
    } catch (e) {
      used = 0;
    }
  }
  if (used < limit) {
    if (counterFile) fs.writeFileSync(counterFile, String(used + 1));
    failNow("stub transient: " + failOnce);
  }
}
// A2ORCA_STUB_FAIL_SCRIPT：按调用顺序返回的失败 JSON 数组（每项 null 表示本次正常放行）。
const failScriptRaw = process.env.A2ORCA_STUB_FAIL_SCRIPT || "";
if (failScriptRaw) {
  let steps = [];
  try {
    steps = JSON.parse(failScriptRaw);
  } catch (e) {
    steps = [];
  }
  const counterFile = process.env.A2ORCA_STUB_SCRIPT_COUNTER;
  let used = 0;
  if (counterFile) {
    try {
      used = Number(fs.readFileSync(counterFile, "utf8")) || 0;
    } catch (e) {
      used = 0;
    }
  }
  if (used < steps.length) {
    const step = steps[used];
    if (counterFile) fs.writeFileSync(counterFile, String(used + 1));
    if (step) {
      const text = typeof step === "string" ? step.trim() : JSON.stringify(step);
      process.stdout.write((text.endsWith("\\n") ? text : text + "\\n"));
      process.exit(1);
    }
  }
}
function out(o) {
  process.stdout.write(JSON.stringify(o) + "\\n");
}
const sleepMs = Number(process.env.A2ORCA_STUB_SLEEP_MS || 0);
if (sleepMs > 0) {
  Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, sleepMs);
}
if (args[0] === "agent" && args[1] === "launch") {
  const sessionId = process.env.A2ORCA_STUB_CHAT_ID || "chat-new-1";
  const kind = process.env.A2ORCA_STUB_LAUNCH_KIND || "structured";
  if (kind === "structured") {
    out({
      ok: true,
      result: {
        outcome: {
          sessionId,
          worktreeId: "wt-" + sessionId,
          kind,
        },
      },
    });
  } else {
    out({
      ok: true,
      result: {
        outcome: {
          kind,
          worktreeId: process.env.A2ORCA_STUB_WORKTREE_ID || "wt-term-1",
          terminalId: "term-1",
          handle: "pane-1",
        },
      },
    });
  }
} else if (args[0] === "agent" && args[1] === "send") {
  const receiptId = process.env.A2ORCA_STUB_RECEIPT_ID;
  out({
    ok: true,
    result: {
      status: "accepted",
      messageId: "msg-" + (process.env.A2ORCA_STUB_MSG_ID || "1"),
      ...(receiptId ? { receipt: { requestId: receiptId } } : {}),
    },
  });
} else if (args[0] === "chat" && args[1] === "rename") {
  const renameSleep = Number(process.env.A2ORCA_STUB_RENAME_SLEEP_MS || 0);
  if (renameSleep > 0) Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, renameSleep);
  if (process.env.A2ORCA_STUB_RENAME_FAIL === "1") {
    process.stderr.write("stub rename failed\\n");
    process.exit(1);
  }
  out({ ok: true, result: { applied: true } });
} else if (args[0] === "orchestration" && args[1] === "send") {
  out({ ok: false, error: "legacy orchestration send 不应再被调用" });
} else if (args[0] === "search") {
  let payload = { ok: true, result: { hits: [] } };
  try {
    if (process.env.A2ORCA_STUB_SEARCH) payload = JSON.parse(process.env.A2ORCA_STUB_SEARCH);
  } catch (e) {
    payload = { ok: true, result: { hits: [] } };
  }
  out(payload);
} else if (args[0] === "bot" && args[1] === "list") {
  out({ ok: true, result: { bots: [{ name: "主" }, { name: "Eggbot" }, { name: "投研｜周会" }] } });
} else if (args[0] === "status") {
  out({ ok: true, result: { runtime: { reachable: true, state: "ready" } } });
} else {
  out({ ok: true, result: {} });
}
`;

function writeFile(file, body) {
  fs.mkdirSync(path.dirname(file), { recursive: true });
  fs.writeFileSync(file, body, { mode: 0o755 });
  fs.chmodSync(file, 0o755);
  return file;
}

function writeStubOrca(dir) {
  return writeFile(path.join(dir, "orca"), STUB_SOURCE);
}

// 通知走 PATH 上的 osascript，测试拿同样方式截获，产品代码不需要为测试开后门。
function writeOsascriptStub(dir) {
  return writeFile(
    path.join(dir, "osascript"),
    '#!/bin/sh\nprintf \'%s\\n\' "$*" >> "$A2ORCA_NOTIFY_LOG"\n'
  );
}

// 在临时 HOME 下造一个假 bot 目录：<home>/.orca/bots/<dir>/bot.json。
function writeFakeBot(home, { name = "主", dir = null, agent = "pi", extra = {} } = {}) {
  const botDir = dir || (name === "主" ? "bot" : `bot-${encodeURIComponent(name)}`);
  const full = path.join(home, ".orca", "bots", botDir);
  fs.mkdirSync(full, { recursive: true });
  fs.writeFileSync(
    path.join(full, "bot.json"),
    JSON.stringify({ id: `id-${botDir}`, name, agent, ...extra }, null, 2)
  );
  return full;
}

module.exports = { writeStubOrca, writeOsascriptStub, writeFakeBot };
