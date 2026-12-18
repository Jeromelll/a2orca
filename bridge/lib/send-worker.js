#!/usr/bin/env node
"use strict";

// detached 后台发送 worker：由 bridge/lib/send.performSend 在已落 pending outbox 后拉起。
// 负责自动路由 + 投递 + outbox 收口；stdio 已由父进程重定向到 A2ORCA_HOME/logs/send.log。

const { runWorkerEntry } = require("./send");

function main(argv = [], env = process.env) {
  const entryId = String((argv && argv[0]) || "").trim();
  if (!entryId) return 2;
  const result = runWorkerEntry(entryId, { env });
  return result && result.ok ? 0 : 1;
}

if (require.main === module) {
  let code = 1;
  try {
    code = main(process.argv.slice(2), process.env);
  } catch (e) {
    process.stderr.write(
      `${JSON.stringify({ ts: new Date().toISOString(), event: "worker_fatal", error: String((e && e.message) || e) })}\n`
    );
    code = 1;
  }
  process.exitCode = code;
}

module.exports = { main };
