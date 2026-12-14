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
function out(o) {
  process.stdout.write(JSON.stringify(o) + "\\n");
}
if (args[0] === "orchestration" && args[1] === "send") {
  if (process.stdin.isTTY !== true) {
    try {
      fs.readFileSync(0);
    } catch (e) {}
  }
  out({
    ok: true,
    result: {
      message: {
        id: "msg-" + (process.env.A2ORCA_STUB_MSG_ID || "1"),
        to_handle: "orca_session_id:" + (process.env.A2ORCA_STUB_CHAT_ID || "chat-new-1"),
      },
    },
  });
} else if (args[0] === "chat" && args[1] === "rename") {
  out({ ok: true, result: {} });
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

module.exports = { writeStubOrca, writeOsascriptStub };
